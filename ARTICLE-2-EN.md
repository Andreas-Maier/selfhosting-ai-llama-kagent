# When You're No Longer the One Woken at 3 AM: SRE Agents with kagent

3:07 AM. Your phone buzzes. `KubePodOOMKilled` in namespace `api-prod`. Your reflex: delete the pod, restart, go back to sleep. Except — whether you hit delete or not, the kubelet brings every OOM-killed container back automatically anyway. At 4:40 AM the pager goes off again. The restart didn't help, so you open the laptop: logs of the dead container, events, a Prometheus query across the past few days. By 5:20 AM the picture is clear: the working set has been climbing cleanly toward its memory limit for days. The kill was a question of time, not chance. You patch the limit and go back to bed — with the nagging feeling that the same game will be waiting for you again in a few weeks.

If you've ever been on call, you know this night. And the more often you live through it, the more pressing the question becomes: does this really have to be a human?

In this article we look at how AI agents can take on operations and SRE work on Kubernetes: individual steps, or sometimes the entire procedure. The tool for that is [kagent](https://github.com/kagent-dev/kagent). It is about autonomy in tightly scoped corridors, built so that you can sleep soundly at night.

## SRE today: when alerts page humans

Alert-driven operations on Kubernetes follows a familiar pattern. Prometheus rules evaluate metrics, Alertmanager groups and deduplicates, and then the pager goes to a human: via PagerDuty, Opsgenie, or whatever your team uses. What follows is almost always the same three beats:

1. **Capture:** What is firing? Where? Since when? How badly?
2. **Analyze:** Read logs, sift events, correlate metrics, narrow down the cause.
3. **Remediate:** Restart a pod, scale a deployment, write a patch — or spend a night on it.

Because incidents repeat, runbooks emerge alongside: the third time, you write down how you fixed it. The tenth time, you turn it into a script. At some point the solution gets automated, if it can be captured cleanly. At its core this is healthy SRE practice — and at the same time an enormous amount of toil, because by the time a disruption is automatable, you have usually handled it a dozen times yourself.

The human in the loop is the slowest and most expensive sensor in the system. For the coding loop, Johannes Barop described this effect: the cadence of an agent system lies in verification, and the bottleneck is the slowest sensor ([The bottleneck in the AI coding loop](https://www.codecentric.de/wissens-hub/blog/der-flaschenhals-im-ki-coding-loop)). For on-call operations the same holds, only with the signs reversed: here the human is not the sensor that slows the agent down, but the sensor that gets dragged out of bed at 3:07 AM.

## What changes — and the questions that raises

LLM agents can take over diagnosis and action. They read logs, interpret events, query Prometheus, and narrow down a cause. And they can act: restart a pod, scale a deployment, draft a corrective patch. From "agent as copilot for reading" to "agent fixes the incident while you sleep" is a question of framing, not of technology.

Three terms accompany everything that follows. **Harness engineering** means the scaffolding around the agent: playbooks, decision frameworks, approvals, verification. **Sandboxing** answers *where* an agent works and what its execution environment is. And **permissions** determine what it is *technically* allowed to do — not just what the prompt permits.

On harness engineering, Birgitta Boeckeler provided the template ([martinfowler.com](https://martinfowler.com/articles/harness-engineering.html)): the harness consists of guides that steer before generation, and sensors that report afterwards whether the result is any good. Translated to SRE, guides are the playbooks and decision frameworks that tell the agent how to classify and treat an incident, and sensors are the verification via Prometheus, the approval flows, and the infrastructure metrics that keep the agent in check. codecentric has its own [series](https://www.codecentric.de/wissens-hub/blog/loop-harness-context-engineering-erklaert) on this.

For anyone making investment decisions: the model is replaceable, the harness is the investment. A mediocre model in a well-built harness is more valuable in operations than a frontier model without guardrails, because the harness makes behavior deterministic where the model is only probabilistic.

## kagent in five minutes

kagent is a CNCF sandbox project that brings an agentic runtime directly into Kubernetes. The nice part: agents are plain custom resources — with kagent 1.0 split into `Harness`, `AgentTemplate`, and `Agent` (API `v1alpha3`) — and therefore first-class Kubernetes objects that you describe declaratively, version, and roll out with OpenTofu/Helm like everything else. Tools are bound via MCP (Model Context Protocol), agents are addressed via A2A (Agent-to-Agent), and approvals run through a built-in human-in-the-loop flow with its own UI.

### The 1.0 architecture: from manifest to Actor

The resource model has three parts, and the split is not a formality:

- **`AgentTemplate`** defines *what* an agent does: model, system prompt, tool bindings, skills.
- **`Harness`** defines *how* it is allowed to run: the runtime (choose one of `kagent` — kagent's own declarative engine — `codex`, `claude`, or `byo` for your own image with an A2A contract), the digest-pinned workload image (a bare tag is rejected; a revision must be reproducible), the `WorkerPool`, and the snapshot storage. A Harness runs nothing itself — it registers a runtime and a policy.
- **`Agent`** pairs the two — by reference only. Whoever writes the Agent decides which template runs on which runtime.

```
Kubernetes plane (RBAC — declarative, GitOps)
  AgentTemplate (WHAT: model, prompt, tools, skills)
  Harness (HOW: runtime kagent|codex|claude|byo,
           digest-pinned image, WorkerPool, snapshot storage)
            └─────────► Agent (pairs both; references only) ◄─────────┘
                          │  Ready: ResolvedRefs → Compatible → Ready
                          ▼
              kagent-controller compiles (each change produces a new
              revision, SHA-256 digest, immutable)
                          ▼
                ActorTemplate (Substrate resource, not a K8s CRD)
                          │ one per session
                          ▼
  kagent control plane:  Session (gRPC API, contextId = A2A conversation thread)
                          │ runs on
                          ▼
        Actor (own gVisor sandbox, own cryptographic identity)
        on Worker ◄── WorkerPool (pre-warmed, many Actors per Worker)
        idle or INPUT_REQUIRED ──► ActorSnapshot, Worker slot freed
```

The controller compiles every Agent into an **ActorTemplate** — an Agent Substrate resource, not a Kubernetes CRD. Every change to the template or the harness produces a new, immutable revision, identified by the SHA-256 digest of the compiled content. Running sessions stay on the revision they pinned at start — a session that is in the middle of a diagnosis is not touched by a parallel agent edit.

Conversations themselves are not custom resources: a **Session** is created via kagent's gRPC API and lives in Postgres, not in etcd. That is deliberate: Kubernetes RBAC governs who may create the resources; kagent's own authn/authz governs who may hold a session. Two authorization planes, separated by operation, not by person.

Every session runs on an **Actor** — the sandboxed process that Agent Substrate provides: its own gVisor sandbox (a WorkerPool can alternatively provide a micro-VM class), its own filesystem, its own cryptographic identity whose outbound traffic an egress gateway checks against an allowlist. Actors run on pre-warmed Workers of a WorkerPool, and an idle Actor is swapped out into a snapshot the moment it waits — even the task waiting for your approval in `INPUT_REQUIRED` at 3:07 AM holds no compute. The next request (or your approval) resumes the snapshot on a free Worker. A WorkerPool therefore serves far more sessions than it has Workers, and idle wait time costs nothing.

Which model sits behind it doesn't matter to kagent: via the `modelConfig` you point at Anthropic, OpenAI & Co., or at a self-hosted server. In the [previous article](https://www.codecentric.de/wissens-hub/blog/selfhosting-von-ki-modellen-in-deinen-kubernetes-clustern) I showed how I run llama-server on GPU nodes and serve a Qwen model in my own cluster — a deliberate trade-off between data sovereignty and model quality that you don't have to follow. The order of magnitude is interesting: a run of the reactive agent needs up to 25,000–40,000 tokens of context and takes three to six minutes. A locally hosted 27B open-weight model on a single 24-GB GPU can deliver that.

You can find the necessary code [here](https://github.com/Andreas-Maier/selfhosting-ai-llama-kagent).

## Architecture: two loops

The reference implementation consists of two agents in two loops:

```
Loop A (reactive)   Prometheus ► Alertmanager ► am-kagent-bridge ──A2A──► sre-reactive-agent
Loop B (proactive)  CronJob ─────────────────────────────A2A──► sre-optimizer-agent

                    both agents ──MCP──► kagent-tool-server  (Kubernetes API + Prometheus queries)

                    A2A terminates at the kagent-controller; every request runs as a Session
                    in its own gVisor sandbox (Actor) on Agent Substrate.
                    Gated writes pause the task in INPUT_REQUIRED — a human
                    grants the approval (A2A client, here: the kagent UI).
```

Loop A is the reactive path: Alertmanager, configured with the usual rules for grouping, holding, and deduplication, sends every firing alert to a webhook. Behind it sits the `am-kagent-bridge`, a small stateless Go program that translates the Alertmanager payloads into A2A JSON-RPC calls against the `sre-reactive-agent`.

The bridge is harness engineering in miniature, and its design decisions are worth reading because they are exemplary: it answers Alertmanager immediately with `202 Accepted` and dispatches every alert asynchronously with its own timeout — otherwise Alertmanager would go into a retry loop on every slow agent run. It forwards only alerts with `status: firing`, because an agent can't do anything with `resolved`. And Alertmanager itself is configured to send at most ten alerts per dispatch to the bridge — a flooding guard that prevents a metric outage from overrunning the agent with a hundred parallel tasks. The bridge also exports its own Prometheus metrics: incoming alerts, A2A calls sent, errors, latencies. The harness needs sensors too.

And it has to get one A2A 1.0 detail right — a detail that tripped us up at first: approvals are an A2A extension in kagent 1.0. Only when the caller requests it on every call via the header `A2A-Extensions: https://kagent.dev/extensions/hitl/v1` does kagent attach an answerable `tool_approval_request` payload with a correlation ID to a paused task. Without the header, the task still pauses — but only with a plain-text hint that no client can answer. In the UI this initially looked like an approval was pending; clicking it did nothing. The task hung, unanswerable, in `INPUT_REQUIRED`. That is exactly why the bridge sends the extensions header on every call — and so does the optimizer's CronJob, for that matter.

Loop B is the proactive path: a CronJob sends a task description via A2A to the `sre-optimizer-agent`. The agent runs not because something is broken, but because the calendar says so. In the reference implementation that trigger fires every 30 minutes as a demo cadence; in production a daily run makes more sense, otherwise the agent repeats the same 24-hour analysis every couple of hours.

kagent 1.0 can do this without a CronJob, by the way: Scheduled Runs send an agent a fixed prompt on a cron schedule, every execution starts a new Session, and the UI shows execution history, states, and manual triggers. The CronJob still earns its keep: Scheduled Runs live in the kagent database, not as a Kubernetes resource — invisible to GitOps and `kubectl`, not manageable via the CLI, and their creator ownership demands attention in the default auth mode. The CronJob, by contrast, is a perfectly ordinary Kubernetes resource: declarative, versioned, visible, with familiar K8s semantics for missed jobs and timeouts. The reference deliberately chooses the Kubernetes side — going native would be the next step once execution history matters more than the GitOps property. One detail the Scheduled Runs handle better, according to the docs: a timeout explicitly does not kill a task that is waiting for a human approval.

Both agents reach through the same MCP tool server, kagent's own for the Kubernetes API. With kagent 1.0 the former grafana-mcp is gone; the agents issue their Prometheus queries directly through the tool server's Prometheus provider — read-only, which is all they need.

## Loop A: the first-response agent

The reactive agent, the first responder in this setup, is the more interesting of the two because it can act. Its working basis: playbooks that live on the Prometheus rule itself. The alert definition gets a `kagent_action` annotation, and exactly that text is handed to the agent as its work order — here the OOM rule from the reference implementation, which reports the first kill before the crash-looping alert even fires:

```yaml
- alert: KubePodOOMKilled
  expr: increase(kube_pod_container_status_last_terminated_reason{reason="OOMKilled"}[10m]) > 0
  # No `for`: this is an event-style alert — the container was
  # OOM-killed at least once in the window, not a sustained state.
  labels:
    severity: warning
    autonomous: "true"
  annotations:
    summary: "Container {{ $labels.container }} in pod {{ $labels.namespace }}/{{ $labels.pod }} was OOMKilled."
    kagent_action: |
      1) Get the pod's logs and previous-container logs to see what it was doing when killed.
      2) Query Prometheus (prometheus_query_tool) for the container's memory usage over the last hour.
      3) If usage spiked transiently (burst, cache warm-up), delete the pod for a clean restart — this action is autonomous.
      4) If usage chronically exceeds ~80% of the limit, draft a memory-limits patch increasing the limit by 25-50% and call the HITL-gated patch tool for operator approval.
      5) Never restart or patch pods in system or infrastructure namespaces (kube-system, kagent, monitoring, llama-server, kube-public, kube-node-lease, cert-manager).
```

No `for`, no ramp-up: the alert fires as soon as a kill has happened — exactly the right timing for the wake-up in our night. And the playbook mirrors the two paths that the human diagnosis in this night would have taken, too: one-off burst or outlier? Then the restart Kubernetes already performed was enough. Chronic trend toward the limit? Then the restart is a no-op and the limit itself is the problem.

This way the runbook doesn't live in a wiki nobody opens at 3:07 AM, but right on the rule that fires the alert. Whoever writes the rule also defines how the agent treats it. One subtlety up front: the playbook calls the pod delete autonomous, but the agent definition still puts it behind an approval. Why, follows below.

The agent itself follows a fixed decision framework — the guides of its harness:

1. **Diagnose first, always.** Logs, `describe`, events, before any action happens. An agent that acts without a diagnosis is an expensive random-number generator.
2. **Classify the cause.** *Transient* means: the pod recovers through a restart, no manifest needs to change (a one-off OOM from a load burst, an init-container race, a brief outage of a dependency). *Structural* means: the manifest needs to change (chronically growing memory usage against the limit, a wrong image tag, a missing Secret, a wrong env var).
3. **Transient → act.** The agent may scale horizontally on its own, but only +1 replica, only for Deployments, capped at 10 replicas. Deleting a pod after a transient OOM is the most canonical of all SRE fixes — "Have you tried turning it off and on again?" — and the OOM rule's playbook does provide the pod delete as an autonomous action. The agent definition still puts the pod delete behind an approval, even though the playbook would allow it: defense in depth, because the delete tool has no whitelist for resource kind or namespace. Both rules together mean, concretely: the agent proposes the restart, a human clicks, the pod comes back up cleanly. The reason is honest: pod restarts are cheap, but the decision whether the cause really is transient is not.
4. **Structural → propose.** The agent loads the current YAML, drafts the corrective patch, and submits it through a gated tool. Its execution then stops. Nothing happens without a human clicking. The agent does not work around the gate; its prompt explicitly forbids trying.
5. **Verify.** After every action the agent checks via a Prometheus query whether it worked — for example, whether the working set stays below the new limit and no further OOM kill occurs. On the transient path only the positive sensor closes the run; on the structural path it ends with the open approval.

In our OOM night the framework plays out like this: the agent pulls the previous logs of the killed container, sees what the program was doing when it died, queries the memory series of the last 24 hours — and recognizes the clean trend toward the limit. Classification: structural. It drafts the patch — `limits.memory` up 50 percent — and submits it through the gate. At 3:07 AM your pager doesn't ring with a bare "OOMKilled", but with a finished diagnosis and a one-line diff to approve.

What the gate looks like technically is the tool binding in the agent definition (abridged; kagent 1.0 groups tools into bindings against the same MCP server, and gating applies per binding):

```yaml
tools:
  # Read-only: diagnosis runs immediately, no approval
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [k8s_get_pod_logs, k8s_get_events, k8s_describe_resource, k8s_get_resource_yaml, ...]
  # Autonomous write: scale only
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [k8s_scale]
  # Writes: every call pauses for approval
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [k8s_delete_resource, k8s_apply_manifest, k8s_patch_resource,
              k8s_rollout, k8s_annotate_resource, k8s_label_resource, k8s_execute_command]
      requireApproval: true
  # Prometheus queries: read-only
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [prometheus_query_tool, prometheus_query_range_tool, ...]
```

Add a hard boundary on top: a namespace blacklist with `kube-system`, `kagent`, the llama-server, cert-manager, the cluster autoscaler, and more. For every alert from these namespaces the rule is: no action, only escalation to a human. The rule sits as an "absolute rule" at the very top of the system prompt and overrides every playbook.

At the end of every run stands a structured answer in four sections: **Diagnosis**, **Action Taken** (or **Action Proposed for Approval**), **Verification**, **Outcome**. This format makes an agent run traceable. In the reference it is still a prompt agreement — kagent 1.0 can enforce an agent's final answer via a JSON schema (`outputSchema` on the AgentTemplate), so machine-readable reports guarantee the format instead of requesting it. The obvious next step for the audit trail.

An HPA can scale and restart faster and more deterministically. So why an agent? Because scale and restart here are deliberately chosen as examples — as the smallest actions that let the corridor mechanism show itself: diagnosis, classification, limited action, verification. It's about the pattern. An HPA scales blind on a metric; an agent can classify causes, follow playbooks, and recognize edge cases for which no rule exists yet. Exactly where standard automation ends, its work begins.

## Loop B: the optimizer

While Loop A reacts to disruptions, Loop B works on there being fewer of them. The optimizer runs regularly and weighs the last 24 hours of Prometheus data against the actual state of the cluster. Four analyses, in this order:

- **Right-sizing:** For every container, p95 values for CPU and memory are held against requests and limits. If the p95 sits below 30% of the request, the container is overprovisioned; if it sits near the limit (above 90% of the CPU limit, above 80% of the memory limit), it is underprovisioned. The proposal: request with 25%, limit with 50% headroom above the p95.
- **HPA tuning:** If an autoscaler runs >60% of the day at its max-replicas limit, the agent proposes +20%. If it idles at the minimum 90% of the time with CPU below 10%, minus 20%.
- **Alert tuning:** If a rule fired more than 20 times in 24 hours, it is probably noisy; the agent proposes a tighter threshold.
- **New alerts:** Up to three proposals for gaps in monitoring, each as a PrometheusRule draft with metric, threshold, and alert name.

Every single change goes through a gated tool. The optimizer delivers a Markdown report with all proposals and an overview of all open approvals including resource and diff, and then it waits for a human. The analysis costs cents; a wrong threshold change in production costs night shifts.

## In the loop, on the loop

Take both loops together and you get a gradation of autonomy:

- **Human in the loop** applies wherever the outcome is structural: manifest patches, rollouts, new alerts. Nothing happens without approval: the agent is a fast, well-read junior whose pull requests you review.
- **Human on the loop** applies to the narrow corridors: scale by +1, playbook actions that the agent executes per a fixed framework. You watch, the agent acts. The resistance it works against is the verification query that confirms success — otherwise a human steps in again on the next run.

Your pager gets quieter because of this, but not silent. And that is a good thing: when something structural burns at 3:07 AM, it still rings — just with a finished diagnosis and a proposed fix instead of a bare alert you first have to read logs for. You go from first responder to reviewer. A different job, a more civilized one.

## The road to trustworthy operations

So much for the demo. What's missing for production? Four building blocks.

### Sandboxing: risky work belongs in the sandbox

So far our agents run with tools that point at the production cluster. For the defined corridors that is defensible: scale, patch drafting, read-only diagnosis are all well-scoped operations. But what if the agent should explore? A complex incident where the cause is unclear and the analysis would really be an experiment: reproduce logs, replay traffic, drive an upgrade against a test path.

What kagent 1.0 brings here is multi-layered. The base we saw above: every session already runs in its own gVisor sandbox on Agent Substrate — process, network, and filesystem isolation are the default, not an option, and the WorkerPool can provide a micro-VM class instead of gVisor if you want a hypervisor boundary between the workload and the host kernel. For exploration beyond that, 1.0 has the sandbox runtime: from a `SandboxTemplate` the agent provisions — via the sandbox tools of the kagent MCP server — its own isolated scratch environment ([Give an agent a sandbox](https://kagent.dev/docs/kagent/latest/sandboxes/agent-sandbox-tools/)) where it executes commands and moves files without touching the production cluster. Two limits are honest here: a sandbox opens *no* outbound connections by default — package installs, repository clones, API calls need an `EgressPolicy` that explicitly allows the destination. And it has a limited lifetime, so results have to be copied out before it expires. The real consequence for SRE remains: for the analysis of an unclear incident, the reactive agent would no longer have to poke around the cluster itself, but could move the experiment into the sandbox. And its tool approvals run through the same human-in-the-loop flow as everywhere else — the approval of whatever comes out of it stays with the human.

### Permissions: the blacklist belongs in the platform

We saw a blacklist that lives as an "absolute rule" in the system prompt. That works remarkably well, but it is soft enforcement: a prompt is a request to a statistical model, not a security boundary. The `requireApproval` gating is a framework feature that pauses the individual call; the tool server's underlying permissions are broader than the individual agent actually needs.

The next maturity level moves the boundaries to where Kubernetes enforces them technically:

- **A dedicated ServiceAccount per agent.** The reactive agent and the optimizer both need read rights, but not the same write rights. This too is defense in depth — the optimizer, for example, has no need for scale.
- **Scope roles hard.** The reactive agent's Role allows writes only in application namespaces. `kube-system` and friends are then no longer forbidden, they are unreachable. The difference between "may not" and "cannot" is the difference between policy and prompt.
- **Admission control as the last layer.** A ValidatingAdmissionPolicy as a backstop that ultimately guarantees no agent identity ever touches system resources.

The defense becomes layered: the prompt rule sets the intent, the approval gate holds the individual call, RBAC bounds the identity, the admission policy closes the chain. What the agent technically cannot do, it also cannot do wrong. For the alert annotations themselves, which can flow into the prompt unchecked: prompts that originate from alerts are treated like user input. One more argument for keeping them small, versioned, and reviewable — just like runbooks.

One gate, though, is only as good as the person behind it. At 3:07 AM a tired reviewer clicks a plausibly worded misdiagnosis through, and the approval was theater. No prompt helps against that — only craft: small patches instead of big rewrites, the full diff in the approval dialog, and RBAC as a net under the net, so a mis-click stays contained.

### Traceability: from incident to reusable knowledge

What happens to all those agent runs? Before, all solution knowledge landed implicitly in the head of the human who was awake at 3:07 AM, or in comments on a ticket nobody ever finds again. Agent runs are structured enough to build a real knowledge cycle from them:

- **Audit trail:** Every run produces the four sections Diagnosis, Action, Verification, Outcome, together with the approval history of the kagent controller. Every intervention is traceable after the fact, including its "why". That is more discipline than most human on-call logs show.
- **Postmortems as a by-product:** The four sections are essentially half the incident documentation. The obvious next step: after every incident the agent drafts the postmortem itself — timeline from StartsAt and run data, cause from the Diagnosis, measure from the Action, evidence from the Verification. The human reviews and adds the "what do we learn from this?" instead of writing from scratch.
- **Playbook evolution:** A solution path approved and verified by a human flows back into the `kagent_action` annotation of the alert rule. The next identical alert then doesn't hit a fresh model without memory, but a proven playbook — and the organization learns without anyone updating a wiki. The optimizer can additionally submit monitoring gaps as new PrometheusRule proposals that go through the same review path.

From every incident, validated, reusable knowledge remains — and the agent that cluelessly paged through logs the first time treats the tenth case as routine.

### Skills: methodology as a package

You don't have to invent such procedures from scratch. Skills are packaged working instructions that tell the agent when to apply which procedure, and in which steps. A postmortem skill defines the structure and quality criteria of incident documentation; a diagnosis skill fixes the order in which an agent systematically narrows down an incident: form a hypothesis, build a feedback loop, verify. The best-known example is Matt Pocock's collection [mattpocock/skills](https://github.com/mattpocock/skills), created for coding agents — but the format is the same one an SRE agent needs: packaged experience, reusable across project and agent boundaries.

kagent loads such skills via `spec.skills` directly into the AgentTemplate ([Skills in the kagent docs](https://kagent.dev/docs/kagent/latest/skills-and-mcp/skills/)): every entry names the skill and an immutable source — an OCI image, a Git repo, or an S3 bucket. Immutable for an OCI image means digest-pinned (`@sha256:…`); a bare tag is rejected, because a revision must be reproducible. At the start of a session the agent reads the front matter of all bound skills and offers them to the model as tools; the SKILL.md description then decides which procedure the model picks, and when. Analysis discipline thus moves out of the system prompt into versionable packages that can be shared across agents. Review stays what it should be: human work.

## What it costs and what it delivers

For an investment decision the architecture diagrams aren't enough. On the cost side there are three items. Inference itself is the smallest: an agent run is in the range of a coffee, whether via an API or on your own GPU — and kagent 1.0 lowers the operational overhead further, because idle sessions and waiting approvals are swapped out into resumable snapshots instead of occupying compute. More expensive is the stack that has to sit underneath if you self-host, and the most expensive is engineering time for the harness. Bridge, agent definitions, playbooks, and RBAC don't materialize in an afternoon, and playbooks need maintenance just like runbooks always did.

On the benefit side it is worth measuring what you have today before the first agent: How many alerts per week wake a human? How long does capture take before the actual analysis begins? How many incidents repeat? An SRE agent changes exactly these three numbers first, and without a baseline you cannot prove the effect later. The order of magnitude depends heavily on how much of your alert load consists of recurring, cleanly describable patterns.

Then there are organizational prerequisites that are easy to overlook. Who grants approval at 3:07 AM, and does that person see enough context to give it responsibly? Who maintains the playbooks when the deployment changes? Who reads the postmortems the agent drafts? Without clear answers, an agent just shifts the toil instead of reducing it.

## Conclusion: the pager gets quieter, not switched off

Where is this heading? I think in stages:

1. **Observe:** The agent reads and analyzes, delivers diagnosis and proposal. Zero autonomy, immediate value — if only because nobody has to wade through logs at 3:07 AM anymore.
2. **Propose:** All interventions run through approval gates. The agent is the most diligent colleague on the team, but not an independent one.
3. **Tightly scoped corridors:** Defined, well-verifiable actions — scale by +1, playbook steps with a final positive verification — run autonomously, with Prometheus as the sensor and the human on the loop. The pod restart still sits one level up in the reference: the playbook allows it as an autonomous action, but the agent definition put it behind the gate anyway.

The reference implementation shown here with kagent covers all three stages, and the limits are honestly visible: prompt enforcement is soft, the tool server's RBAC is broad, the sandbox world is young. The production path leads over per-agent RBAC, admission control as a backstop, and sandboxes for the exploratory work.

And it leads over skills. Decision frameworks and response formats live in the system prompt today — monolithic, maintained per agent; as packages they would be versionable and reusable across agents.

And the role of SRE and platform engineering shifts toward harness engineering: playbooks that run deterministically, instead of runbooks that in the worst case nobody reads. You build gates. You review diffs instead of triaging alerts.

The 3:07 AM alert will probably still come sometimes in the future. But when it comes, the message already contains the diagnosis, and the patch — and you decide with a clear head whether it is right. On the other nights, you sleep through.
