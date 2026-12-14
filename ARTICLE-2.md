# Nachts um 3 Uhr: Wenn SRE-Agenten mit kagent den Pager übernehmen

3:07 Uhr. Dein Handy vibriert. `KubePodOOMKilled` im Namespace `api-prod`. Dein Reflex: Pod löschen, neu starten, weiterschlafen. Nur – ob du den Löschstempel ziehst oder nicht, das Kubelet holt jeden OOM-getöteten Container ohnehin automatisch zurück. Um 4:40 klingelt der Pager wieder. Der Neustart hat nichts gebracht, also machst du den Laptop auf: Logs des toten Containers, Events, eine Prometheus-Query über die letzten Tage. Um 5:20 steht fest: Der Working Set wächst seit Tagen sauber gegen das Memory-Limit, der Kill war eine Frage der Zeit, nicht des Zufalls. Du patchst das Limit hoch und gehst wieder ins Bett – mit dem dumpfen Gefühl, dass dich dasselbe Spiel in ein paar Wochen wieder erwarten könnte.

Wenn du schon mal On-Call warst, kennst du diese Nacht. Und je öfter du sie erlebst, desto drängender wird die Frage: Muss das ein Mensch sein?

In diesem Artikel schauen wir uns an, wie KI-Agenten Operations- und SRE-Arbeit auf Kubernetes aufnehmen können: Einzelne Teilschritte oder manchmal den ganzen Vorgang. Das Werkzeug dafür ist [kagent](https://github.com/kagent-dev/kagent). Es geht um Autonomie in eng gefassten Korridoren, so gebaut, dass du nachts ruhig schlafen kannst.

## SRE heute: Wenn Alerts Menschen rufen

Der alertgetriebene Betrieb auf Kubernetes folgt einem vertrauten Muster. Prometheus-Regeln bewerten Metriken, der Alertmanager gruppiert und dedupliziert, und dann geht der Pager an den Menschen: Über PagerDuty, Opsgenie oder was immer dein Team nutzt. Was folgt, ist fast immer derselbe Dreiklang:

1. **Erfassen:** Was feuert da? Wo? Seit wann? Wie schlimm?
2. **Analysieren:** Logs lesen, Events sichten, Metriken korrelieren, die Ursache eingrenzen.
3. **Abhilfe schaffen:** Pod neu starten, Deployment skalieren, Patch schreiben, oder eine Nacht damit verbringen.

Weil sich Vorfälle wiederholen, entstehen daneben die Runbooks: Beim dritten Mal schreibst du auf, wie du es gelöst hast. Beim zehnten Mal wirst du das Skript los. Irgendwann wird die Lösung automatisiert, wenn sie sich sauber fassen lässt. Das ist im Kern gesunde SRE-Praxis und gleichzeitig eine enorme Menge Toil, denn bis eine Störung automatisierbar ist, hast du sie oft ein Dutzend Mal selbst bearbeitet.

Der Mensch im Loop ist der langsamste und teuerste Sensor im System. Für den Coding-Loop hat Johannes Barop diesen Effekt beschrieben: Der Takt eines Agenten-Systems liegt beim Verifizieren, und der Flaschenhals ist der langsamste Sensor ([Der Flaschenhals im KI Coding Loop](https://www.codecentric.de/wissens-hub/blog/der-flaschenhals-im-ki-coding-loop)). Für den On-Call-Betrieb gilt das genauso, nur mit umgekehrten Vorzeichen: Hier ist der Mensch nicht der Sensor, der den Agenten bremst, sondern der Sensor, den es um 3:07 Uhr aus dem Bett holt.

## Was sich ändert – und welche Fragen das aufwirft

LLM-Agenten können Diagnose und Aktion übernehmen. Sie lesen Logs, interpretieren Events, befragen Prometheus und grenzen eine Ursache ein. Und sie können handeln: Einen Pod neu starten, ein Deployment skalieren, einen Korrektur-Patch entwerfen. Von „Agent als Copilot beim Lesen" bis „Agent behebt den Vorfall, während du schläfst" ist es eine Frage des Rahmens, nicht der Technologie.

Drei Begriffe begleiten alles Weitere. **Harness Engineering** meint das Gerüst um den Agenten: Playbooks, Entscheidungsraster, Freigaben, Verifikation. **Sandboxing** beantwortet, *wo* ein Agent arbeitet und was seine Ausführungsumgebung ist. Und **Berechtigungen** klären, was er *technisch* darf, nicht nur, was ihm der Prompt erlaubt.

Beim Harness Engineering hat Birgitta Boeckeler die Vorlage geliefert ([martinfowler.com](https://martinfowler.com/articles/harness-engineering.html)): Der Harness besteht aus Guides, die vor der Generierung Richtung geben, und Sensors, die danach melden, ob das Ergebnis taugt. Übertragen auf SRE sind Guides die Playbooks und Entscheidungsraster, die dem Agenten sagen, wie er einen Vorfall einordnen und behandeln soll, und Sensors sind die Verifikation per Prometheus, die Approval-Flows und die Metriken der Infrastruktur, die den Agenten kontrollieren. codecentric hat dazu eine eigene [Serie](https://www.codecentric.de/wissens-hub/blog/loop-harness-context-engineering-erklaert).

Für alle, die über Investitionen entscheiden: Das Modell ist austauschbar, der Harness ist die Investition. Ein mittelmäßiges Modell in einem gut gebauten Harness ist im Betrieb wertvoller als ein Frontier-Modell ohne Leitplanken, weil der Harness das Verhalten deterministisch macht, wo das Modell nur probabilistisch ist.

## kagent in fünf Minuten

kagent ist ein CNCF-Sandbox-Projekt, das eine agentische Runtime direkt in Kubernetes bringt. Das Schöne daran: Agenten sind schlicht Custom Resources – mit kagent 1.0 gespreizt in `Harness`, `AgentTemplate` und `Agent` (API `v1alpha3`) – und damit erstklassige Kubernetes-Objekte, die man deklarativ beschreibt, versioniert und mit OpenTofu/Helm ausrollt wie alles andere auch. Tools bindet kagent über MCP (Model Context Protocol) ein, angesprochen werden Agenten über A2A (Agent-to-Agent), und Freigaben laufen über einen eingebauten Human-in-the-Loop-Flow mit eigener UI.

### Die 1.0-Architektur: vom Manifest zum Actor

Das Ressourcenmodell ist dreigeteilt, und die Aufteilung ist keine Formsache:

- **`AgentTemplate`** definiert, *was* ein Agent tut: Modell, System-Prompt, Tool-Bindings, Skills.
- **`Harness`** definiert, *wie* er laufen darf: die Runtime (wählbar zwischen `kagent` – kagents eigene deklarative Engine – `codex`, `claude` oder `byo` für ein eigenes Image mit A2A-Contract), das digest-gepinnte Workload-Image (ein nackter Tag wird abgelehnt, eine Revision muss reproduzierbar sein), den `WorkerPool` und die Snapshot-Storage. Ein Harness läuft selbst nicht – er registriert lediglich Runtime und Policy.
- **`Agent`** paart beide – ausschließlich per Referenz. Wer den Agent schreibt, entscheidet also, welches Template auf welcher Runtime läuft.

```
Kubernetes-Ebene (RBAC — deklarativ, GitOps)
  AgentTemplate (WAS: Modell, Prompt, Tools, Skills)
  Harness (WIE: Runtime kagent|codex|claude|byo,
           digest-gepinntes Image, WorkerPool, Snapshot-Storage)
            └─────────► Agent (paart beide; nur Referenzen) ◄─────────┘
                          │  Ready: ResolvedRefs → Compatible → Ready
                          ▼
              kagent-controller kompiliert (pro Änderung eine neue
              Revision, SHA-256-Digest, immutable)
                          ▼
                ActorTemplate (Substrate-Resource, keine K8s-CRD)
                          │ eine je
                          ▼
  kagent-Controlplane:  Session (gRPC-API, contextId = A2A-Gesprächsfaden)
                          │ läuft auf
                          ▼
        Actor (eigene gVisor-Sandbox, eigene kryptografische Identität)
        auf Worker ◄── WorkerPool (vorgewärmt, viele Actors je Worker)
        idle oder INPUT_REQUIRED ──► ActorSnapshot, Worker-Slot frei
```

Der Controller kompiliert jeden Agent in ein **ActorTemplate** – eine Agent-Substrate-Resource, keine Kubernetes-CRD. Jede Änderung an Template oder Harness erzeugt eine neue, unveränderliche Revision, identifiziert über den SHA-256-Digest des kompilierten Inhalts. Laufende Sessions bleiben auf der Revision, die sie beim Start gepinnt haben – eine Session, die mitten in einer Diagnose läuft, wird von einem parallel stattfindenden Agent-Edit nicht berührt.

Gespräche selbst sind keine Custom Resources: Eine **Session** entsteht über kagents gRPC-API und lebt in Postgres, nicht in etcd. Das ist Absicht: Kubernetes-RBAC regelt, wer die Ressourcen anlegen darf; kagents eigene Authn/Authz regelt, wer eine Session führen darf. Zwei Autorisierungsebenen, getrennt nach Operation, nicht nach Person.

Jede Session läuft auf einem **Actor** – dem sandgeboxten Prozess, den das Agent Substrate bereitstellt: Eigene gVisor-Sandbox (per WorkerPool alternativ Micro-VM), eigenes Dateisystem, eigene kryptografische Identität, deren Ausgangsverkehr ein Egress-Gateway gegen eine Allowlist prüft. Actors laufen auf vorgewärmten Workern eines WorkerPools, und ein idle Actor wird in einen Snapshot ausgelagert, sobald er wartet – auch der Task, der um 3:07 auf deine Freigabe in `INPUT_REQUIRED` wartet, belegt keine Compute mehr. Der nächste Request (oder deine Freigabe) resumpt den Snapshot auf einem freien Worker. Ein WorkerPool bedient so deutlich mehr Sessions als er Worker hat, und idle Wartezeit kostet nichts.

Welches Modell dahintersitzt, ist kagent egal: Über die `modelConfig` zeigst du auf Anthropic, OpenAI & Co. oder auf einen selbst gehosteten Server. Im [vorherigen Artikel](https://www.codecentric.de/wissens-hub/blog/selfhosting-von-ki-modellen-in-deinen-kubernetes-clustern) habe ich gezeigt, wie ich llama-server auf GPU-Nodes betreibe und ein Qwen-Modell im eigenen Cluster serve – ein bewusster Trade-off zwischen Datensouveränität und Modellqualität, den du nicht mitmachen musst. Interessant ist die Größenordnung: Ein Run des reaktiven Agenten braucht im Spitzenfall 25.000–40.000 Tokens Kontext und dauert drei bis sechs Minuten. Das leistet auch ein lokal gehostetes 27B-Open-Weight-Modell auf einer einzigen 24-GB-GPU.

Den notwendigen Code findest du [hier](https://github.com/Andreas-Maier/selfhosting-ai-llama-kagent).

## Architektur: Zwei Schleifen

Die Referenz-Implementierung besteht aus zwei Agenten in zwei Schleifen:

```
Loop A (reaktiv)    Prometheus ► Alertmanager ► am-kagent-bridge ──A2A──► sre-reactive-agent
Loop B (proaktiv)   CronJob ─────────────────────────────A2A──► sre-optimizer-agent

                     beide Agenten ──MCP──► kagent-tool-server  (Kubernetes-API + Prometheus-Queries)

                     A2A endet am kagent-controller; jede Anfrage läuft als Session
                     in eigener gVisor-Sandbox (Actor) auf Agent Substrate.
                     Gegatete Writes pausieren den Task in INPUT_REQUIRED — die
                     Freigabe erteilt ein Mensch (A2A-Client, hier: kagent-UI).
```

Loop A ist der reaktive Pfad: Der Alertmanager, konfiguriert mit den üblichen Regeln zum Gruppieren, Warten und Deduplizieren, schickt jeden feuernden Alert an einen Webhook. Dahinter sitzt die `am-kagent-bridge`, ein kleines stateless Go-Programm, das die Alertmanager-Payloads in A2A-JSON-RPC-Aufrufe an den `sre-reactive-agent` übersetzt.

Die Bridge ist Harness Engineering im Kleinen, und ihre Design-Entscheidungen lohnen sich, weil sie exemplarisch sind: Sie antwortet dem Alertmanager sofort mit `202 Accepted` und schickt jeden Alert asynchron mit eigenem Timeout los, sonst würde der Alertmanager bei jedem langsamen Agenten-Run in eine Retry-Schleife gehen. Sie leitet nur Alerts mit `status: firing` weiter, weil ein Agent für `resolved` nichts tun kann. Und der Alertmanager selbst ist so konfiguriert, dass er pro Dispatch maximal zehn Alerts an die Bridge schickt – ein Flooding-Schutz, der verhindert, dass ein Metrik-Ausfall den Agenten mit hundert parallelen Aufgaben überrennt. Die Bridge exportiert außerdem eigene Prometheus-Metriken: ankommende Alerts, gesendete A2A-Calls, Fehler, Latenzen. Auch der Harness braucht Sensors.

Und sie muss ein A2A-1.0-Detail richtig machen, das uns zuerst selbst auf die Füße gefallen ist: Freigaben sind in kagent 1.0 eine A2A-Extension. Erst wenn der Aufrufer jeden Request mit dem Header `A2A-Extensions: https://kagent.dev/extensions/hitl/v1` anfordert, hängt kagent an einen pausierten Task ein beantwortbares `tool_approval_request`-Payload mit Correlation-ID. Ohne den Header pausiert der Task trotzdem – aber nur mit einem Klartext-Hinweis, den kein Client beantworten kann. In der UI sah das anfangs so aus, als läge eine Freigabe vor; angeklickt, passierte nichts. Der Task hing unbeantwortbar in `INPUT_REQUIRED`. Genau deshalb sendet die Bridge den Extensions-Header auf jedem Call – und der CronJob des Optimizers übrigens genauso.

Loop B ist der proaktive Pfad: Ein CronJob schickt per A2A eine Aufgabenbeschreibung an den `sre-optimizer-agent`. Der Agent läuft also nicht, weil etwas kaputt ist, sondern weil der Kalender es sagt. In der Referenz-Implementierung triggert das alle 30 Minuten als Demo-Cadence; produktiv ist ein täglicher Lauf sinnvoller, sonst wiederholt der Agent alle paar Stunden dieselbe 24-Stunden-Analyse.

kagent 1.0 kann so etwas übrigens auch ohne CronJob: Scheduled Runs schicken einem Agenten einen festen Prompt nach einem Cron-Zeitrausdruck, jede Ausführung startet eine neue Session, und die UI zeigt Ausführungshistorie, States und erlaubt manuelle Trigger. Der CronJob lohnt sich trotzdem: Scheduled Runs leben in der kagent-Datenbank, nicht als Kubernetes-Ressource – für GitOps und `kubectl` unsichtbar, per CLI nicht verwaltbar, und ihre Creator-Ownership verlangt im Default-Auth-Modus Aufmerksamkeit. Der CronJob dagegen ist eine ganz gewöhnliche Kubernetes-Ressource: deklarativ, versioniert, sichtbar, mit vertrauter K8s-Semantik bei Missed-Jobs und Timeouts. Die Referenz entscheidet sich bewusst für die Kubernetes-Seite – nativ wäre der nächste Schritt, wenn die Ausführungshistorie wichtiger wird als die GitOps-Eigenschaft. Ein Detail haben die Scheduled Runs dabei der Doku nach besser: Ein Timeout killt einen Task, der auf eine menschliche Freigabe wartet, ausdrücklich nicht.

Beide Agenten greifen über denselben MCP-Toolserver zu, den kagent-eigenen für die Kubernetes-API. Mit kagent 1.0 ist der frühere grafana-mcp weggefallen; die Agenten setzen ihre Prometheus-Queries direkt über den Prometheus-Provider des Toolservers ab – read-only, mehr braucht es nicht.

## Loop A: Der Erste-Hilfe-Agent

Der reaktive Agent, der Ersthelfer in diesem Setup, ist der interessantere der beiden, weil er handeln kann. Seine Arbeitsgrundlage: Playbooks, die direkt an der Prometheus-Regel leben. Die Alert-Definition bekommt eine `kagent_action`-Annotation, und genau dieser Text wird dem Agenten als Arbeitsauftrag übergeben – hier die OOM-Regel aus der Referenz-Implementierung, die den ersten Kill meldet, bevor der CrashLooping-Alert überhaupt feuert:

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

Kein `for`, keine Warmlaufzeit: Der Alert feuert, sobald ein Kill passiert ist – für den Wake-up in unserer Nacht genau das richtige Timing. Und das Playbook spiegelt die beiden Pfade, die auch die menschliche Diagnose in dieser Nacht genommen hätte: Einmaliger Burst oder Ausreißer? Dann hat der Neustart, den Kubernetes ohnehin schon gemacht hat, gereicht. Chronischer Trend gegen das Limit? Dann ist der Neustart ein Noop und das Limit selbst das Problem.

Damit lebt das Runbook nicht in einem Wiki, das niemand um 3:07 Uhr öffnet, sondern direkt bei der Regel, die den Alert feuert. Wer die Regel schreibt, definiert zugleich, wie der Agent sie behandeln soll. Eine Feinheit vorweg: Das Playbook nennt den Pod-Delete autonom, die Agent-Definition hängt ihn trotzdem hinter eine Freigabe. Warum, steht gleich unten.

Der Agent selbst folgt einem festen Entscheidungsraster, den Guides seines Harness:

1. **Diagnose zuerst, immer.** Logs, `describe`, Events, bevor irgendeine Aktion passiert. Ein Agent, der ohne Diagnose handelt, ist ein teurer Zufallsgenerator.
2. **Ursache klassifizieren.** *Transient* heißt: Der Pod erholt sich durch einen Neustart, kein Manifest muss sich ändern (einmaliger OOM durch einen Last-Burst, Race im Init-Container, kurzer Ausfall einer Abhängigkeit). *Strukturell* heißt: Am Manifest muss man etwas ändern (chronisch wachsender Speicherverbrauch gegen das Limit, falscher Image-Tag, fehlendes Secret, falscher Env-Var).
3. **Transient → handeln.** Horizontal skalieren darf der Agent autonom, aber nur +1 Replica, nur bei Deployments, gedeckelt bei 10 Replicas. Einen Pod nach einem transienten OOM zu löschen ist die kanonischste aller SRE-Lösungen – „Have you tried turning it off and on again?" – und das Playbook der OOM-Regel sieht den Pod-Delete dann auch als autonome Aktion vor. Die Agent-Definition hängt den Pod-Delete trotzdem hinter eine Freigabe, obwohl das Playbook ihn erlauben würde: Defense in Depth, denn das Delete-Tool hat keine Whitelist für Resource-Kind oder Namespace. Beide Regeln zusammen bedeuten konkret: Der Agent schlägt den Neustart vor, ein Mensch klickt, der Pod startet sauber neu. Der Grund ist ehrlich: Pod-Neustarts sind billig, aber die Entscheidung, ob die Ursache wirklich transient ist, ist es nicht.
4. **Strukturell → vorschlagen.** Der Agent lädt das aktuelle YAML, entwirft den Korrektur-Patch und reicht ihn über ein gegatetes Tool ein. Dann stoppt seine Ausführung. Es passiert nichts, ohne dass ein Mensch klickt. Der Agent umgeht das Gate nicht; sein Prompt verbietet es ihm ausdrücklich, es zu versuchen.
5. **Verifizieren.** Nach jeder Aktion prüft der Agent per Prometheus-Query, ob sie gewirkt hat, etwa ob der Working Set unter dem neuen Limit bleibt und kein weiterer OOMKill eintritt. Beim transienten Pfad schließt erst der positive Sensor den Run ab, beim strukturellen endet er mit der offenen Freigabe.

In unserer OOM-Nacht läuft das Raster so ab: Der Agent zieht die Previous-Logs des getöteten Containers, sieht, was das Programm beim Sterben tat, fragt die Memory-Serie der letzten 24 Stunden ab – und erkennt den sauberen Trend gegen das Limit. Klassifikation: strukturell. Er entwirft den Patch, `limits.memory` plus 50 Prozent, und reicht ihn über das Gate ein. Um 3:07 klingelt dein Pager nicht mit einem nackten „OOMKilled", sondern mit einer fertigen Diagnose und einem Ein-Zeilen-Diff zur Freigabe.

Wie das Gate auf technischer Ebene aussieht, ist die Tool-Bindung in der Agent-Definition (gekürzt; kagent 1.0 gruppiert Tools in Bindings an denselben MCP-Server, das Gating gilt pro Binding):

```yaml
tools:
  # Read-only: Diagnose läuft sofort, ohne Freigabe
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [k8s_get_pod_logs, k8s_get_events, k8s_describe_resource, k8s_get_resource_yaml, ...]
  # Autonomer Write: nur Scale
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [k8s_scale]
  # Writes: jeder Aufruf pausiert für die Freigabe
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [k8s_delete_resource, k8s_apply_manifest, k8s_patch_resource,
              k8s_rollout, k8s_annotate_resource, k8s_label_resource, k8s_execute_command]
      requireApproval: true
  # Prometheus-Queries: read-only
  - mcp:
      server: { kind: RemoteMCPServer, name: kagent-tool-server }
      tools: [prometheus_query_tool, prometheus_query_range_tool, ...]
```

Dazu kommt eine harte Grenze: eine Namespace-Blacklist mit `kube-system`, `kagent`, dem llama-server, cert-manager, dem Cluster-Autoscaler und weiteren. Für jeden Alert aus diesen Namespaces gilt keine Aktion ausführen, nur Eskalation an den Menschen. Die Regel steht als „absolute rule" ganz oben im System-Prompt und überlagert jedes Playbook.

Am Ende eines jeden Runs steht eine strukturierte Antwort in vier Abschnitten: **Diagnosis**, **Action Taken** (oder **Action Proposed for Approval**), **Verification**, **Outcome**. Dieses Format macht einen Agenten-Run nachvollziehbar. In der Referenz ist es noch eine Prompt-Vereinbarung – kagent 1.0 kann die finale Antwort eines Agenten über ein JSON-Schema (`outputSchema` am AgentTemplate) technisch erzwingen, sodass maschinenlesbare Reports das Format garantieren, statt es zu erbitten. Das ist der offensichtliche nächste Schritt für den Audit-Trail.

Ein HPA kann Scale und Neustart schneller und deterministischer. Warum also einen Agenten? Weil Scale und Neustart hier bewusst als *Beispiele* gewählt sind, als kleinste Aktionen, an denen sich der Korridor-Mechanismus zeigen lässt: Diagnose, Klassifikation, begrenzte Aktion, Verifikation. Es geht um das Muster. Ein HPA skaliert blind auf eine Metrik; ein Agent kann Ursachen klassifizieren, Playbooks folgen und Grenzfälle erkennen, für die noch keine Regel existiert. Genau dort, wo die Standard-Automatisierung endet, beginnt seine Arbeit.

## Loop B: Der Optimierer

Während Loop A auf Störungen reagiert, arbeitet Loop B daran, dass es seltener Störungen gibt. Der Optimizer läuft regelmäßig und wälzt die Prometheus-Daten der letzten 24 Stunden gegen den Ist-Zustand des Clusters. Vier Analysen, in dieser Reihenfolge:

- **Right-Sizing:** Für jeden Container werden p95-Werte für CPU und Memory gegen Requests und Limits gehalten. Liegt der p95 unter 30 % des Requests, ist der Container überprovisioniert; liegt er nahe am Limit (über 90 % des CPU-Limits, über 80 % des Memory-Limits), unterprovisioniert. Der Vorschlag: Request mit 25 %, Limit mit 50 % Headroom über dem p95.
- **HPA-Tuning:** Läuft ein Autoscaler >60 % des Tages am MaxReplicas-Limit, schlägt der Agent ein Plus von 20 % vor. Dümpelt er zu 90 % am Minimum mit CPU unter 10 %, ein Minus von 20 %.
- **Alert-Tuning:** Hat eine Regel in 24 Stunden mehr als 20-mal gefeuert, ist sie wahrscheinlich lärmend, der Agent schlägt ein engeres Threshold vor.
- **Neue Alerts:** Bis zu drei Vorschläge für Lücken im Monitoring, jeweils als PrometheusRule-Entwurf mit Metrik, Threshold und Alert-Name.

Jede einzelne Änderung läuft über ein gegatetes Tool. Der Optimizer liefert einen Markdown-Report mit allen Vorschlägen und eine Übersicht aller offenen Freigaben inklusive Ressource und Diff, dann wartet er auf einen Menschen. Die Analyse kostet Cents, eine falsche Grenzwert-Änderung in Produktion kostet Nachtschichten.

## In the loop, on the loop

Nimm beide Loops zusammen und du bekommst eine Abstufung von Autonomie:

- **Human in the loop** gilt überall dort, wo das Ergebnis strukturell ist: Manifest-Patches, Rollouts, neue Alerts. Nichts passiert ohne Freigabe: Der Agent ist ein schneller, gut lesender Junior, dessen Pull Requests du reviewst.
- **Human on the loop** gilt für die engen Korridore: Scale um +1, Playbook-Aktionen, die der Agent nach festem Raster ausführt. Du beobachtest, der Agent handelt. Der Widerstand, gegen den er arbeiten muss, ist hier die Verifikations-Query, die den Erfolg bestätigt, sonst greift im nächsten Run wieder ein Mensch.

Dein Pager wird dadurch leiser, aber nicht stumm. Und das ist gut so: Wenn um 3:07 Uhr etwas Strukturelles brennt, klingelt er weiterhin, nur mit einer fertigen Diagnose und einem Lösungsvorschlag statt mit einem nackten Alert, zu dem du erstmal Logs lesen musst. Du wirst vom Erst-Erfasser zum Reviewer. Ein anderer Job, ein zivilisierterer.

## Der Weg zum vertrauenswürdigen Betrieb

Soweit die Demo. Was fehlt für den Betrieb? Die folgenden vier Bausteine.

### Sandboxing: Riskante Arbeit gehört in den Sandkasten

Bislang laufen unsere Agenten mit Tools, die auf den produktiven Cluster zeigen. Für die definierten Korridore ist das vertretbar: Scale, Patch-Entwurf, Read-Diagnose sind alles gut gefasste Operationen. Was aber, wenn der Agent explorieren soll? Ein komplexer Vorfall, bei dem die Ursache unklar ist und die Analyse eigentlich ein Experiment wäre: Logs reproduzieren, Traffic nachstellen, ein Upgrade gegen einen Testpfad fahren.

Was kagent 1.0 hier mitbringt, ist mehrschichtig. Die Basis haben wir oben schon gesehen: Jede Session läuft ohnehin in ihrer eigenen gVisor-Sandbox auf Agent Substrate – Prozess-, Netzwerk- und Dateisystem-Isolation sind der Default, nicht eine Option, und der WorkerPool kann statt gVisor eine Micro-VM-Klasse stellen, wenn eine Hypervisor-Grenze zwischen Workload und Host-Kernel soll. Für das Explorative darüber hinaus hat 1.0 die Sandbox-Runtime: Aus einem `SandboxTemplate` provisioniert der Agent sich – über die Sandbox-Tools des kagent-MCP-Servers – selbst eine isolierte Scratch-Umgebung ([Give an agent a sandbox](https://kagent.dev/docs/kagent/latest/sandboxes/agent-sandbox-tools/)), in der er Kommandos ausführt und Dateien bewegt, ohne den produktiven Cluster anzufassen. Zwei Grenzen sind dabei ehrlich: Eine Sandbox öffnet per Default *keine* ausgehenden Verbindungen – Paketinstallationen, Repository-Clones, API-Calls brauchen eine `EgressPolicy`, die das Ziel explizit erlaubt. Und sie hat eine begrenzte Lebensdauer, Ergebnisse müssen also rauskopiert werden, bevor sie abläuft. Die eigentliche Konsequenz für SRE aber bleibt: Der reaktive Agent müsste für die Analyse eines unklaren Vorfalls nicht mehr selbst im Cluster herumfragen, sondern könnte das Experiment in die Sandbox verlagern. Und seine Tool-Approvals laufen durch denselben Human-in-the-Loop-Flow wie überall sonst – die Freigabe dessen, was am Ende steht, bleibt beim Menschen.

### Berechtigungen: Die Blacklist gehört in die Plattform

Wir haben eine Blacklist gesehen, die als „absolute rule" im System-Prompt lebt. Das funktioniert erstaunlich gut, aber es ist ein weiches Enforcement: Ein Prompt ist eine Bitte an ein statistisches Modell, kein Sicherheitsgrenzfall. Auch das `requireApproval`-Gating ist ein Framework-Feature, das den Aufruf anhält; die dahinterliegende Berechtigung des Toolservers ist jedoch breiter, als es der einzelne Agent eigentlich bräuchte.

Der nächste Reifegrad zieht die Grenzen deshalb dorthin, wo Kubernetes sie technisch erzwingt:

- **Ein eigener ServiceAccount pro Agent.** Der reaktive Agent und der Optimizer brauchen beide Lese-Rechte, aber nicht dieselben Schreibrechte. Auch das ist Defense in Depth, denn der Optimizer braucht z. B. kein Scale.
- **Rollen hart scopen.** Die Role des reaktiven Agenten erlaubt Writes nur in Anwendungs-Namespaces. `kube-system` und Konsorten sind dann nicht mehr verboten, sie sind unerreichbar. Der Unterschied zwischen „darf nicht" und „kann nicht" ist der Unterschied zwischen Policy und Prompt.
- **Admission Control als letzte Schicht.** Eine ValidatingAdmissionPolicy als Backstop, die endgültig garantiert, dass keine Agenten-Identität jemals System-Ressourcen anfasst.

Damit wird die Verteidigung mehrschichtig: Die Prompt-Regel gibt die Absicht vor, das Approval-Gate hält den einzelnen Aufruf auf, das RBAC begrenzt die Identität, die Admission Policy schließt die Kette. Was der Agent technisch nicht kann, kann er auch nicht falsch machen. Für die Alert-Annotations selbst, die ungeprüft in den Prompt wandern können, gilt ohnehin: Prompts, die aus Alerts entstehen, behandelt man wie Benutzereingaben. Ein Argument mehr, sie klein, versioniert und reviewbar zu halten, genau wie Runbooks.

Ein Gate ist allerdings nur so gut wie der Mensch dahinter. Um 3:07 Uhr klickt ein müder Reviewer auch eine plausibel formulierte Fehldiagnose durch, und dann war die Freigabe Theater. Dagegen hilft kein Prompt, sondern Handwerk. Kleine Patches statt großer Rewrites, der vollständige Diff im Freigabedialog, und RBAC als Netz unter dem Netz, damit ein Fehlklick begrenzt bleibt.

### Nachvollziehbarkeit: vom Vorfall zu wiederverwendbarem Wissen

Was passiert mit all den Agenten-Runs? Vorher landete jedes Lösungswissen implizit im Kopf des Menschen, der um 3:07 Uhr wach wurde, oder in Kommentaren in einem Ticket, das niemand wieder findet. Agenten-Runs sind strukturiert genug, um daraus einen echten Wissenskreislauf zu bauen:

- **Audit-Trail:** Jeder Run erzeugt die vier Abschnitte Diagnosis, Action, Verification, Outcome, zusammen mit der Approval-Historie des kagent-Controllers. Jeder Eingriff ist damit im Nachhinein nachvollziehbar, inklusive seines „Warum". Das ist mehr Disziplin, als die meisten menschlichen On-Call-Protokolle aufweisen.
- **Postmortems als Nebenprodukt:** Die vier Abschnitte sind im Grunde die halbe Inzident-Doku. Der naheliegende nächste Schritt: Der Agent entwirft nach jedem Vorfall das Postmortem selbst. Timeline aus StartsAt und Run-Daten, Ursache aus der Diagnosis, Maßnahme aus der Action, Nachweis aus der Verification. Der Mensch reviewt und ergänzt das „Was lernen wir daraus?", statt von null zu schreiben.
- **Playbook-Evolution:** Ein vom Menschen freigegebener und verifizierter Lösungsweg fließt zurück in die `kagent_action`-Annotation der Alert-Regel. Der nächste identische Alert trifft dann nicht auf ein frisches Modell ohne Erinnerung, sondern auf ein erprobtes Playbook, und die Organisation lernt, ohne dass jemand ein Wiki aktualisieren muss. Der Optimizer kann zusätzlich Lücken im Monitoring als neue PrometheusRule-Vorschläge einreichen, die denselben Review-Weg gehen.

Aus jedem Vorfall bleibt geprüftes, wiederverwendbares Wissen, und der Agent, der beim ersten Mal ratlos Logs wälzte, behandelt den zehnten Fall als Routine.

### Skills: Methodik als Paket

Solche Verfahren muss man nicht bei null erfinden. Skills sind paketierte Arbeitsanweisungen im SKILL.md-Format, die dem Agenten sagen, wann er welches Verfahren anwendet und in welchen Schritten. Ein Postmortem-Skill definiert Struktur und Qualitätskriterien der Inzident-Doku; ein Diagnose-Skill legt die Reihenfolge fest, in der ein Agent einen Vorfall systematisch eingrenzt: Hypothese bilden, Feedback-Loop bauen, verifizieren. Bekanntestes Beispiel ist Matt Pococks Sammlung [mattpocock/skills](https://github.com/mattpocock/skills), entstanden für Coding-Agenten, aber das Format ist dasselbe, das ein SRE-Agent braucht: verpackte Erfahrung, wiederverwendbar über Projekt- und Agentengrenzen hinweg.

kagent lädt solche Skills über `spec.skills` direkt in die AgentTemplate ([Skills in der kagent-Doku](https://kagent.dev/docs/kagent/latest/skills-and-mcp/skills/)): Jeder Eintrag benennt den Skill und eine unveränderliche Quelle – ein OCI-Image, ein Git-Repo oder ein S3-Bucket. Unveränderlich heißt beim OCI-Image: digest-gepinnt (`@sha256:…`), ein nackter Tag wird abgelehnt, weil eine Revision reproduzierbar sein muss. Beim Start einer Session liest der Agent die Frontmatter aller gebundenen Skills und bietet sie dem Modell als Werkzeuge an; die SKILL.md-Beschreibung entscheidet dann, welches Verfahren das Modell wann wählt. Damit wandert die Analyse-Disziplin aus dem System-Prompt in versionierbare, über Agenten hinweg teilbare Pakete. Review bleibt, was sie sein soll: Menschenarbeit.

## Was das kostet und was es bringt

Für eine Investitionsentscheidung reichen die Architekturbilder nicht. Auf der Kostenseite stehen drei Posten. Die Inferenz selbst ist der kleinste. Ein Agenten-Run bewegt sich im Bereich eines Kaffeepreises, egal ob über eine API oder auf eigener GPU – und kagent 1.0 senkt den operativen Overhead zusätzlich, weil idle Sessions und wartende Freigaben ausgelagert und resume-fähig gesnapshottet werden, statt Compute zu belegen. Teurer ist der Stack, der darunter liegen muss, wenn du selbst hostest, und am teuersten ist die Engineering-Zeit für den Harness. Bridge, Agent-Definitionen, Playbooks und RBAC entstehen nicht an einem Nachmittag, und Playbooks brauchen Pflege, so wie Runbooks sie gebraucht haben.

Auf der Nutzenseite lohnt es sich, vor dem ersten Agenten zu messen, was du heute hast: Wie viele Alerts pro Woche wecken einen Menschen? Wie lange dauert die Erfassung, bis die eigentliche Analyse beginnt? Wie viele Vorfälle wiederholen sich? Genau diese drei Zahlen verändert ein SRE-Agent zuerst, und ohne Vorher-Wert kannst du den Effekt später nicht belegen. Die Größenordnung hängt stark davon ab, wie viel deiner Alert-Last aus wiederkehrenden, gut beschreibbaren Mustern besteht.

Dazu kommen organisatorische Voraussetzungen, die man leicht übersieht. Wer gibt um 3:07 Uhr die Freigabe, und sieht diese Person genug Kontext, um sie verantwortet zu erteilen? Wer pflegt die Playbooks, wenn sich das Deployment ändert? Wer liest die Postmortems, die der Agent entwirft? Ohne klare Antworten verlagert ein Agent den Toil nur, statt ihn zu senken.

## Fazit: Der Pager wird leiser, nicht abgeschaltet

Wohin führt die Reise? Ich denke in Stufen:

1. **Beobachten:** Der Agent liest und analysiert, liefert Diagnose und Vorschlag. Null Autonomie, sofortiger Wert, allein weil niemand mehr um 3:07 Uhr Logs wälzt.
2. **Vorschlagen:** Alle Eingriffe laufen über Approval-Gates. Der Agent ist der fleißigste Kollege im Team, aber kein selbstständiger.
3. **Eng gefasste Korridore:** Definierte, gut verifizierbare Aktionen – Scale um +1, Playbook-Schritte mit abschließender Positiv-Verifikation – laufen autonom, mit Prometheus als Sensor und dem Menschen on the loop. Der Pod-Neustart gehört in der Referenz noch zur Stufe darüber: Das Playbook erlaubt ihn als autonome Aktion, die Agent-Definition hat ihn trotzdem hinter das Gate gehängt.

Die hier gezeigte Referenz-Implementierung mit kagent deckt alle drei Stufen ab, und die Grenzen sind ehrlich sichtbar: Prompt-Enforcement ist weich, das Toolserver-RBAC ist breit, die Sandbox-Welt ist noch jung. Der produktive Weg führt über RBAC pro Agent, Admission Control als Backstop und Sandboxes für das Explorative.

Und er führt über Skills. Entscheidungsraster und Antwortformate wohnen heute im System-Prompt, monolithisch und pro Agent gepflegt; als Pakete wären sie versionierbar und über Agenten hinweg wiederverwendbar.

Und die Rolle von SRE und Platform-Engineering verschiebt sich zum Harness Engineering: Playbooks, die deterministisch laufen, statt Runbooks, die im Worst Case niemand liest. Du baust Gates. Du reviewst Diffs statt Alerts zu erfassen.

Der Alert um 3:07 Uhr wird vermutlich auch in Zukunft manchmal kommen. Aber wenn er kommt, liegt in der Nachricht schon die Diagnose, der Lösungsvorschlag, der Patch – und du entscheidest mit einem klaren Kopf, ob er richtig ist. In den anderen Nächten schläfst du durch.


