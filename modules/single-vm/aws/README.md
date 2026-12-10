# `single-vm/aws`

Deploys **one HailBytes Marketplace EC2 instance** with an encrypted data volume, IMDSv2 required, SSM Session Manager access, and optional daily snapshots.

> [!IMPORTANT]
> **Marketplace subscription required.** Subscribe to [HailBytes ASM](https://aws.amazon.com/marketplace/pp/prodview-66d5bswmbtfhs) or [HailBytes SAT](https://aws.amazon.com/marketplace/pp/prodview-yyk6iton3ghu4) on AWS Marketplace **before** running `terraform apply`. Without subscription, the AMI lookup fails.

## Architecture

```mermaid
flowchart TB
    User([Operator]) -->|HTTPS 443| ENI[Private ENI / optional EIP]
    ENI --> VM[(EC2 Instance<br/>HailBytes Marketplace AMI<br/>IMDSv2 required)]
    VM --> Root[(Encrypted gp3 root)]
    VM --> Data[(Encrypted gp3 data volume<br/>/dev/sdh)]
    Data -.daily snapshot.-> Snap[(EBS Snapshots<br/>7-day retention)]
    VM -.SSM agent.-> SSM[SSM Session Manager]
    KMS[KMS key<br/>customer-managed, optional] -.encrypts.-> Root
    KMS -.encrypts.-> Data
```

## Cost estimate (us-east-1, on-demand)

| Component | Default | ~Monthly |
|---|---|---|
| EC2 `t3.large` (starter) | 1 × 24/7 | $60 |
| EC2 `m6i.large` (procurement-grade) | 1 × 24/7 | $70 |
| EBS gp3 root | 50 GB | $4 |
| EBS gp3 data | 200 GB | $16 |
| EBS snapshots | ~50 GB stored after dedup | $3 |
| KMS key (if enabled) | 1 | $1 + usage |
| **Total infrastructure (starter / procurement-grade)** | | **~$84 / ~$94 per month** |
| **HailBytes marketplace software fee** ($0.24/vCPU-hr) | 2 vCPU × 730h | **~$350/mo** |
| **All-in (procurement-grade)** | | **~$435/mo** |

See [`COST_SHAPES.md`](../../../COST_SHAPES.md) for the three-shape
comparison (single / HA / unlimited-scale) and the canonical
procurement-grade pricing source.

## Prerequisites

- AWS account with the chosen HailBytes Marketplace listing subscribed
- VPC + at least one subnet (private subnet recommended)
- Terraform `>= 1.5`, AWS provider `>= 5.0`
- Credentials with permissions to create EC2, EBS, IAM, KMS, DLM resources

## Usage

> No release tag exists yet ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so the snippets on this page pin a commit SHA. Move the pin forward deliberately; an unpinned or `?ref=main` source changes under you on the next `terraform init -upgrade`.

```hcl
module "hailbytes_asm" {
  source = "github.com/hailbytes/hailbytes-terraform-modules//modules/single-vm/aws?ref=1294d40c09b88ac48365d85d4baacedba58391ed"

  product       = "asm"
  environment   = "prod"
  vpc_id        = "vpc-0a1b2c3d"
  subnet_id     = "subnet-0a1b2c3d"
  allowed_cidrs = ["10.0.0.0/8"]

  # Optional
  instance_type               = "t3.large"
  data_volume_size_gb         = 200
  enable_customer_managed_key = false
  enable_management_access    = true
  enable_snapshots            = true
}
```

See [`examples/basic`](examples/basic) for a runnable configuration.

## Deployment

```bash
cd examples/basic
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars
terraform init
terraform plan
terraform apply
```

## Post-deploy verification

```bash
# 1. Confirm AMI was resolved (means marketplace subscription is active)
terraform output ami_id

# 2. Connect via SSM Session Manager (no SSH key needed)
aws ssm start-session --target $(terraform output -raw instance_id)

# 3. Confirm HailBytes service is up inside the VM
curl -k https://$(terraform output -raw private_ip)/health
```

Expected: HTTP 200 with `{"status":"ok"}` within 3-5 minutes of `terraform apply` completing.

## VPC Flow Log retention

When `enable_flow_logs` is true (the default), the CloudWatch log group `/aws/vpc-flow-logs/<name_prefix>` keeps events for `flow_log_retention_days` days (default `30`). The value must be one CloudWatch Logs accepts (`0` = never expire, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653); anything else fails at plan time. Changing it updates the log group in place.

## Inputs

See [`variables.tf`](variables.tf). Required: `product`, `vpc_id`, `subnet_id`, `allowed_cidrs`. All others have defaults.

## Outputs

See [`outputs.tf`](outputs.tf). Notable: `instance_id`, `private_ip`, `data_volume_id`, `console_url`.
