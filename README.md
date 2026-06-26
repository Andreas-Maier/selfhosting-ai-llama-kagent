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

### 4. Restrict API endpoint access (recommended)

The EKS public API endpoint defaults to `0.0.0.0/0`. Set it to your egress IP
before sharing the cluster:

```bash
# Find your egress IP
curl -s https://checkip.amazonaws.com

# infra/terraform.tfvars
allowed_public_access_cidrs = ["203.0.113.42/32"]
```

### 5. Review the plan

```bash
tofu plan -var-file=terraform.tfvars
```

### 6. Apply

```bash
tofu apply -var-file=terraform.tfvars
```

The apply takes 25–35 minutes end-to-end:

| Phase | Duration |
|---|---|
| VPC + subnets | ~2 min |
| EKS control plane | ~12 min |
| Node groups | ~5 min |
| Helm releases (NVIDIA, CA, NTH, LBC, llama-server, kagent) | ~5 min |
| llama-server model pull (llama3.2 default, fresh volume) | ~2 min |

### 7. Configure kubectl and verify

```bash
$(tofu output -raw kubeconfig_command)

# All nodes ready — GPU nodes show nvidia.com/gpu=true
kubectl get nodes -L nvidia.com/gpu,workload-type,role

# llama-server on a GPU node
kubectl get pods -n llama-server -o wide

# kagent components on system nodes
kubectl get pods -n kagent -o wide

# ALB hostname (~60 s after apply for AWS to provision)
tofu output kagent_ui_hostname
```

Open `http://<hostname>` in a browser to reach the kagent UI.

---

## Configuration

All defaults are in `infra/variables.tf`. Override in `terraform.tfvars`:

```hcl
# infra/terraform.tfvars (gitignored)
cluster_name                = "kagent-prod"
environment                 = "production"
allowed_public_access_cidrs = ["203.0.113.42/32"]

gpu_spot_instance_types     = ["g5.2xlarge", "g5.4xlarge", "g5.xlarge"]
gpu_ondemand_instance_types = ["g5.2xlarge"]
gpu_desired_size            = 2
gpu_max_size                = 10

ollama_models   = ["llama3.2", "qwen2.5:14b"]
ollama_pvc_size = "200Gi"
```

| Variable | Default | Description |
|---|---|---|
| `cluster_name` | `kagent` | Prefix for all AWS resources |
| `region` | `us-east-1` | AWS region |
| `environment` | `production` | Tag applied to all resources (`production`, `staging`, `dev`) |
| `kubernetes_version` | `1.33` | EKS version |
| `vpc_cidr` | `10.0.0.0/16` | VPC CIDR |
| `allowed_public_access_cidrs` | `["0.0.0.0/0"]` | IPs allowed to reach the EKS API |
| `system_instance_types` | `["m5.large"]` | CPU node instance types |
| `system_min_size` | `2` | Minimum system nodes |
| `system_max_size` | `4` | Maximum system nodes |
| `gpu_spot_instance_types` | `["g5.2xlarge", ...]` | GPU Spot instance types (diverse for capacity) |
| `gpu_ondemand_instance_types` | `["g5.2xlarge"]` | GPU on-demand fallback type (narrow for cost control) |
| `gpu_min_size` | `0` | Minimum GPU nodes (0 = scale to zero when idle) |
| `gpu_max_size` | `5` | Maximum GPU nodes per group |
| `gpu_desired_size` | `1` | Initial GPU node count |
| `ollama_models` | `["llama3.2"]` | Models pulled at Ollama startup |
| `ollama_pvc_size` | `100Gi` | EBS volume size for model weights |
| `ollama_num_ctx` | `64000` | Context window size (tokens) passed to Ollama |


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
>   --filters "Name=tag:kubernetes.io/created-for/pvc/namespace,Values=ollama" \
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
kagent Engine ──HTTP──► llama-server.llama-server.svc.cluster.local
                                    │
                                    ▼
                         llama-server pod (GPU node, g5.2xlarge)
                           nvidia.com/gpu: 1 (A10G, 24 GB VRAM)
                           EBS gp3-retain PVC (model weights, 100 Gi default)
```

| Layer | Component                                                | Module                           |
|---|----------------------------------------------------------|----------------------------------|
| IaC | OpenTofu + `terraform-aws-modules/eks` v21               | —                                |
| Network | VPC, 3 AZs, /20 private + /24 public subnets, single NAT | `modules/vpc`                    |
| Cluster | EKS 1.33, audit logs, private + public endpoint          | `modules/eks`                    |
| System nodes | `m5.large` x2, ON_DEMAND, no taints                      | `modules/eks`                    |
| GPU Spot nodes | `g5.2xlarge` (diverse list), Spot, CA-managed            | `modules/eks`                    |
| GPU on-demand fallback | `g5.2xlarge`, ON_DEMAND, CA-managed                      | `modules/eks`                    |
| GPU device plugin | NVIDIA Device Plugin + GFD                               | `modules/gpu-addons`             |
| Spot handling | AWS Node Termination Handler                             | `modules/node-termination-handler` |
| Autoscaling | Cluster Autoscaler with IRSA                             | `modules/cluster-autoscaler`     |
| Storage (default) | EBS CSI, `ebs-gp3` (Delete policy)                       | `modules/storage`                |
| Storage (models) | EBS CSI, `ebs-gp3-retain` (Retain policy)                | `modules/storage`                |
| Ingress controller | AWS LBC v2.13.2                                          | `modules/ingress`                |
| LLM server | llama-server (GPU node, ebs-gp3-retain PVC)              | `modules/llama-server`           |
| Agent framework | kagent v0.9.9 (CPU nodes)                                | `modules/kagent`                 |
| kagent UI access | ALB Ingress, HTTP                                        | `modules/kagent`                 |
