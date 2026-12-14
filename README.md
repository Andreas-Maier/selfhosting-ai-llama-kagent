# kagent on EKS — Infrastructure

EKS cluster in `us-east-1` running kagent on CPU nodes and llama-server on GPU nodes.
Managed with OpenTofu. A single `tofu apply` provisions everything: VPC, EKS
cluster, node groups, NVIDIA device plugin, EBS storage, Cluster Autoscaler,
Node Termination Handler, AWS Load Balancer Controller, llama-server, and kagent.

## Prerequisites

| Tool | Version | Install |
|---|---|---|
| OpenTofu | ~> 1.8 | `brew install opentofu` |
| AWS CLI | >= 2.x | `brew install awscli` |
| kubectl | >= 1.33 | `brew install kubectl` |

AWS credentials must have permissions to create IAM roles, EKS clusters, VPCs,
EC2 instances, ELBs, DynamoDB tables, and S3 buckets.

---

## Setup

### 1. Bootstrap remote state (one-time)

```bash
BUCKET=my-kagent-tfstate   # must be globally unique
TABLE=my-kagent-tflock
REGION=us-east-1

aws s3api create-bucket --bucket $BUCKET --region $REGION

aws s3api put-bucket-versioning \
  --bucket $BUCKET \
  --versioning-configuration Status=Enabled

aws s3api put-bucket-encryption \
  --bucket $BUCKET \
  --server-side-encryption-configuration \
    '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'

aws dynamodb create-table \
  --table-name $TABLE \
  --attribute-definitions AttributeName=LockID,AttributeType=S \
  --key-schema AttributeName=LockID,KeyType=HASH \
  --billing-mode PAY_PER_REQUEST \
  --region $REGION
```

### 2. Create your backend config (gitignored)

```bash
cp infra/backend.hcl.example infra/backend.hcl
# Edit infra/backend.hcl — set bucket and dynamodb_table to the values above.
```

### 3. Initialise and generate the provider lock file

```bash
cd infra
tofu init -backend-config=backend.hcl

# Generate the lock file and commit it (one-time, or after provider upgrades).
tofu providers lock \
  -platform=linux_amd64 \
  -platform=linux_arm64 \
  -platform=darwin_arm64 \
  -platform=darwin_amd64
git add .terraform.lock.hcl && git commit -m "chore: add provider lock file"
```

### 4. API endpoint access — automatic via deploy.sh

`deploy.sh` detects your public egress IP at startup and restricts the EKS
public API endpoint to it (`/32`) via `-var="allowed_public_access_cidrs=..."`
on every phase. This matters: ISP IP rotation otherwise locks the Kubernetes
providers and kubectl out of the API mid-deploy. If detection fails (no
internet / all check services unreachable), the script hard-aborts before
touching anything.

For a bare `tofu apply` outside `deploy.sh`, set the IP manually:

```bash
# Find your egress IP
curl -s https://checkip.amazonaws.com

# infra/terraform.tfvars
allowed_public_access_cidrs = ["94.135.169.210/32"]
```

### 5. Review the plan

```bash
tofu plan -var-file=terraform.tfvars
```

### 6. Apply

```bash
./deploy.sh   # three-phase: infra -> CNPG + kagent/substrate -> sre-agents
```

Phase separation exists because `kubernetes_manifest` resources (CNPG
Cluster, Harness/AgentTemplate/Agent) validate against CRD schemas at plan
time, and their CRDs (postgresql.cnpg.io, api.kagent.dev) are installed by
earlier phases' Helm charts. The script targets each phase's modules only.

The apply takes 30–45 minutes end-to-end:

| Phase | Duration |
|---|---|
| VPC + subnets | ~2 min |
| EKS control plane (Kubernetes 1.37 — required by kagent 1.0) | ~12 min |
| Node groups | ~5 min |
| Helm releases (NVIDIA, CA, NTH, LBC, llama-server, monitoring) | ~5 min |
| CNPG Postgres cluster + kagent/Agent Substrate releases | ~6 min |
| llama-server model pull (Qwen3.8-27B, fresh volume) | ~10 min |

### 7. Configure kubectl and verify

```bash
$(tofu output -raw kubeconfig_command)

# All nodes ready — GPU nodes show nvidia.com/gpu=true
kubectl get nodes -L nvidia.com/gpu,workload-type,role

# llama-server on a GPU node
kubectl get pods -n llama-server -o wide

# kagent components on system nodes
kubectl get pods -n kagent -o wide

# Agent Substrate control plane + node agents
kubectl get pods -n ate-system -o wide

# WorkerPool serving agent sandboxes (READY must match DESIRED)
kubectl get workerpools -n kagent

# ALB hostname (~60 s after apply for AWS to provision)
tofu output kagent_ui_hostname
```

Open `http://<hostname>` in a browser to reach the kagent UI.

Smoke-test the agents:

```bash
# Install the kagent CLI, then:
kagent agent list                       # both sre agents must show READY=True
kagent agent get sre-reactive-agent

export SESSION_ID=$(kagent agent session create --agent sre-reactive-agent -o json | jq -r '.session.id')
kagent agent invoke --session $SESSION_ID --task "Reply with the word ready."
kagent agent session delete $SESSION_ID
```

---

## Configuration

All defaults are in `infra/variables.tf`. Override in `terraform.tfvars`:

```hcl
# infra/terraform.tfvars (gitignored)
cluster_name = "kagent-prod"
environment  = "production"
# allowed_public_access_cidrs: auto-set by deploy.sh (detected egress IP);
# only set manually for bare tofu runs.
allowed_public_access_cidrs = ["203.0.113.42/32"]

gpu_instance_types = ["g5.2xlarge"]
gpu_max_size       = 10
```

| Variable | Default | Description |
|---|---|---|
| `cluster_name` | `kagent` | Prefix for all AWS resources |
| `region` | `us-east-1` | AWS region |
| `environment` | `production` | Tag applied to all resources (`production`, `staging`, `dev`) |
| `kubernetes_version` | `1.33` | EKS version |
| `vpc_cidr` | `10.0.0.0/16` | VPC CIDR |
| `allowed_public_access_cidrs` | `["0.0.0.0/0"]` | IPs allowed to reach the EKS API — auto-set by deploy.sh to the detected egress IP |
| `system_instance_types` | `["m5.large"]` | CPU node instance types |
| `system_min_size` | `2` | Minimum system nodes |
| `system_max_size` | `4` | Maximum system nodes |
| `gpu_instance_types` | `["g5.2xlarge"]` | GPU node instance types (on-demand, min 1 node at all times) |
| `gpu_max_size` | `5` | Maximum GPU nodes (Cluster Autoscaler headroom) |

Model defaults (override in the `llama-server` module): Qwen3.8-27B Q4_K_L
(18.8 GB), 64k context window with q8_0 KV cache, served as `qwen3.8-27b`.
The model is downloaded from HuggingFace on first start and kept on a
Retain-policy EBS volume.

### GPU sizing — A10G (g5.2xlarge, 24 GB)

| Component | VRAM |
|---|---|
| Weights (Q4_K_L, imatrix) | ~18.8 GB |
| KV cache @ 64k tokens, q8_0 | ~2.1 GB |
| CUDA context + compute buffers | ~1.0 GB |
| **Total** | **~21.9 GB / ~23.5 GB usable** |

Qwen3.8-27B uses hybrid attention (16 of 64 layers hold a full-attention KV
entry, the rest are linear-attention with a fixed-size state), which is what
makes a 64k window affordable on a 24 GB card. If the pod OOMs at model load,
drop `context_size` to `49152`. The bundled MTP layers allow speculative
decoding (`speculative_decoding = true`) for ~2x decode speed, but it is
off by default until tool-calling with it has been verified.

### Context budget per SRE agent run

| Component | Reactive agent | Optimizer agent |
|---|---|---|
| System prompt (incl. namespace blacklist) | ~0.8k tok | ~0.9k tok |
| Tool schemas (MCP) | ~8-14k tok | ~6.5-11k tok |
| Trigger (alert + playbook / nightly task) | ~0.3-0.4k tok | ~0.1k tok |
| Reasoning (<=512/turn) + tool results, 8-12 turns | ~15-25k tok | ~8-18k tok |
| **Peak context** | **~25-40k tok** | **~15-30k tok** |

The 64k window gives the reactive agent headroom for its worst case; the
optimizer agent fits comfortably. Expected output per run: ~5-8k tokens
(reasoning + tool calls + final answer), ~3-6 min wall time per agent run.


## Teardown

The kagent Ingress, Cluster Autoscaler, and Node Termination Handler are all
managed in OpenTofu state. `tofu destroy` removes the ALB and all AWS resources
in the correct dependency order — no manual `kubectl delete` steps required.

### 1. Destroy all resources

```bash
cd infra
tofu destroy -var-file=terraform.tfvars
```

Destroys in reverse dependency order (~15 min):
1. kagent Ingress → ALB deleted by AWS LBC
2. kagent and llama-server Helm releases
3. Cluster Autoscaler, Node Termination Handler, LBC, NVIDIA device plugin
4. EBS CSI addon and StorageClasses
5. EKS node groups and cluster
6. VPC, subnets, NAT gateway, IAM roles

> **Note on llama model data:** The llama PVC uses the `ebs-gp3-retain`
> StorageClass (`reclaim_policy = Retain`). Destroying the stack leaves the
> EBS volume intact — you will need to delete it manually in the AWS console
> or via the CLI if you want a full teardown:
> ```bash
> # Find the volume
> aws ec2 describe-volumes \
>   --filters "Name=tag:kubernetes.io/created-for/pvc/namespace,Values=llama-server" \
>   --query "Volumes[*].[VolumeId,State]" --output table
>
> aws ec2 delete-volume --volume-id vol-xxxxxxxxxxxxxxxxx
> ```

> **Note on ALB timing:** If the ALB takes more than a few minutes to delete,
> VPC teardown will fail (AWS blocks VPC deletion while load balancers exist).
> Wait for the ALB to disappear in the console and re-run `tofu destroy`.

### 2. Remove remote state resources (optional)

```bash
aws s3 rm s3://$BUCKET --recursive
aws s3api delete-objects \
  --bucket $BUCKET \
  --delete "$(aws s3api list-object-versions --bucket $BUCKET \
    --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}')"
aws s3api delete-bucket --bucket $BUCKET --region $REGION
aws dynamodb delete-table --table-name $TABLE --region $REGION
```

---

## Architecture

```
Internet
    │ HTTP:80
    ▼
AWS ALB  (provisioned by AWS LBC from Ingress managed in OpenTofu)
    │
    ▼
kagent UI  (CPU system node, namespace: kagent, port 8080)
    │
kagent controller ──A2A 1.0──► Agent Actors (gVisor sandboxes on the
    │                          kagent-default WorkerPool, suspend/resume
    │                          per turn, snapshots in bundled rustfs)
    ├──OpenAI API──► llama-server.llama-server.svc.cluster.local
    │                        │
    │                        ▼
    │             llama-server pod (GPU node, g5.2xlarge)
    │               nvidia.com/gpu: 1 (A10G, 24 GB VRAM)
    │               EBS gp3-retain PVC (model weights, 100 Gi default)
    │
    └──PostgreSQL──► CNPG cluster kagent-db (schemas: kagent, substrate)
```

| Layer | Component                                                | Module                           |
|---|---|----------------------------------------------------------|----------------------------------|
| IaC | OpenTofu + `terraform-aws-modules/eks` v21               | —                                |
| Network | VPC, 3 AZs, /20 private + /24 public subnets, single NAT | `modules/vpc`                    |
| Cluster | EKS 1.37, audit logs, private + public endpoint          | `modules/eks`                    |
| System nodes | `m5.large` x2, ON_DEMAND, no taints                      | `modules/eks`                    |
| GPU nodes | `g5.2xlarge`, ON_DEMAND, min 1 at all times, CA-managed  | `modules/eks`                    |
| GPU device plugin | NVIDIA Device Plugin + GFD                               | `modules/gpu-addons`             |
| Node lifecycle handling | AWS Node Termination Handler                      | `modules/node-termination-handler` |
| Autoscaling | Cluster Autoscaler with IRSA                             | `modules/cluster-autoscaler`     |
| Storage (default) | EBS CSI, `ebs-gp3` (Delete policy)                       | `modules/storage`                |
| Storage (models) | EBS CSI, `ebs-gp3-retain` (Retain policy)                | `modules/storage`                |
| Ingress controller | AWS LBC v2.13.2                                          | `modules/ingress`                |
| LLM server | llama-server (GPU node, ebs-gp3-retain PVC)              | `modules/llama-server`           |
| Database | CNPG PostgreSQL 17 (kagent + Agent Substrate schemas)    | `modules/kagent-db`              |
| Agent runtime | Agent Substrate v1.0.0 (atelet, control plane, rustfs)    | `modules/kagent`                 |
| Agent framework | kagent v1.0.0 (controller, UI, tool server, WorkerPool)  | `modules/kagent`                 |
| kagent UI access | ALB Ingress, HTTP                                        | `modules/kagent`                 |
