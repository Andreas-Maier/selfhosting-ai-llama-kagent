# am-kagent-bridge

Stateless HTTP bridge: translates Alertmanager v2 webhook payloads into kagent
A2A 1.0 (`SendMessage`) JSON-RPC calls against `sre-reactive-agent`.

## Endpoints

| Path | Method | Description |
|---|---|---|
| `/alert` | POST | Alertmanager webhook receiver |
| `/healthz` | GET | Liveness + readiness probe |
| `/metrics` | GET | Prometheus text-format metrics |

## Build and push to ECR

```bash
# Authenticate
AWS_ACCOUNT=$(aws sts get-caller-identity --query Account --output text)
AWS_REGION=us-east-1
ECR_REPO="${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com/am-kagent-bridge"

aws ecr get-login-password --region ${AWS_REGION} \
  | docker login --username AWS --password-stdin ${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com

# Build multi-arch and push
docker buildx build \
  --platform linux/amd64 \
  --tag ${ECR_REPO}:0.1.1 \
  --push \
  .
```

## Environment variables

| Variable | Default | Description |
|---|---|---|
| `KAGENT_A2A_ENDPOINT` | `http://kagent-controller.kagent.svc.cluster.local:8083/agents/kagent/sre-reactive-agent` | A2A 1.0 endpoint for the reactive agent |
| `PORT` | `8080` | Listening port |

## Design notes

- Responds `202 Accepted` to Alertmanager before the A2A call completes, preventing AM retry storms.
- Each firing alert dispatched in its own goroutine with a 30 s context timeout.
- Only `status == "firing"` alerts are forwarded; resolved alerts are silently dropped.
- `kagent_action` annotation from the alert is embedded verbatim in the LLM prompt as the playbook.
- Sends `A2A-Version: 1.0` and `A2A-Extensions: https://kagent.dev/extensions/hitl/v1` on every call. The extensions header activates the HITL extension, so a `requireApproval` pause attaches an answerable `tool_approval_request` payload. Without the header the paused task carries plain text only and no client can approve it (kagent docs: "a pause that no one can answer").
- No external dependencies. stdlib only.
