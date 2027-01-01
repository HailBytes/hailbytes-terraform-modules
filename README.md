# HailBytes Terraform Modules

> Official Terraform modules for deploying **HailBytes ASM** (Attack Surface Management) and **HailBytes SAT** (Security Awareness Training) on AWS and Azure.

[![License: MPL 2.0](https://img.shields.io/badge/License-MPL_2.0-brightgreen.svg)](https://opensource.org/licenses/MPL-2.0)
[![Terraform](https://img.shields.io/badge/Terraform-%3E%3D1.5-623CE4.svg)](https://www.terraform.io)
[![AWS](https://img.shields.io/badge/AWS-Supported-FF9900.svg)](https://aws.amazon.com)
[![Azure](https://img.shields.io/badge/Azure-Supported-0078D4.svg)](https://azure.microsoft.com)

> ⚠️ **Requires an active HailBytes Marketplace subscription.** The Terraform is free and open source; the VM images it deploys are commercial software billed through AWS Marketplace or Azure Marketplace. Accept the offer for your product *before* `terraform apply`, or AMI/image lookup will fail. [Get started at hailbytes.com/deploy](https://hailbytes.com/deploy).

---

## 🚀 Quickstart

**New here? Paste this into AWS CloudShell or Azure Cloud Shell:**

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HailBytes/hailbytes-terraform-modules/main/quickstart/deploy.sh)
```

[`quickstart/deploy.sh`](quickstart/deploy.sh) detects your cloud, checks your Marketplace subscription is actually active (and links the listing if it isn't), asks how you want to deploy, then shows you a `terraform plan` and applies only after you type `APPLY`. Every choice that materially changes your bill prints a `COST IMPACT` block with real figures first — see [`quickstart/README.md`](quickstart/README.md).

Prefer to read the Terraform yourself? [`quickstart/`](quickstart) has a complete root config for every product, cloud and tier, networking included, that you can copy and edit:

| | Single VM | HA hot-hot | Autoscale |
|---|---|---|---|
| **SAT on Azure** | [`azure-single`](quickstart/azure-single) | [`azure-ha`](quickstart/azure-ha) | [`azure-autoscale`](quickstart/azure-autoscale) |
| **ASM on Azure** | [`azure-asm-single`](quickstart/azure-asm-single) | [`azure-asm-ha`](quickstart/azure-asm-ha) | [`azure-asm-autoscale`](quickstart/azure-asm-autoscale) |
| **SAT on AWS** | [`aws-sat-single`](quickstart/aws-sat-single) | [`aws-sat-ha`](quickstart/aws-sat-ha) | [`aws-sat-autoscale`](quickstart/aws-sat-autoscale) |
| **ASM on AWS** | [`aws-asm-single`](quickstart/aws-asm-single) | [`aws-asm-ha`](quickstart/aws-asm-ha) | [`aws-asm-autoscale`](quickstart/aws-asm-autoscale) |

Composing into an existing landing zone instead? The product modules below take your own network IDs. Runnable `examples/basic` configs live with the tier modules they wrap ([`single-vm`](modules/single-vm), [`ha-hot-hot`](modules/ha-hot-hot), [`unlimited-scale`](modules/unlimited-scale), one per cloud); they set `product` themselves, which the product modules hardcode.

**MSSPs deploying per client:** [`docs/AZURE_MSSP_RUNBOOK.md`](docs/AZURE_MSSP_RUNBOOK.md) and [`docs/AWS_MSSP_RUNBOOK.md`](docs/AWS_MSSP_RUNBOOK.md) walk one client from an empty subscription or account to a live console and back to nothing with `terraform destroy`, for either product and any of the three tiers.

## Overview

These modules implement the HailBytes BYOC (Bring Your Own Cloud) deployment model. Your HailBytes instance runs in your own AWS or Azure account — your data never leaves your infrastructure.

## Marketplace subscriptions

| Product | Overview | AWS Marketplace | Azure Marketplace | Demo |
|---|---|---|---|---|
| **HailBytes ASM** — Attack Surface Management | [hailbytes.com/asm](https://hailbytes.com/asm/) | [Subscribe](https://aws.amazon.com/marketplace/pp/prodview-66d5bswmbtfhs) | [Subscribe](https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.hardened_ubuntu_with_rengine) | [Watch](https://youtu.be/suYUuOP7JUk) |
| **HailBytes SAT** — Security Awareness Training (phishing simulation, training campaigns) | [hailbytes.com/sat](https://hailbytes.com/sat/) | [Subscribe](https://aws.amazon.com/marketplace/pp/prodview-yyk6iton3ghu4) | [Subscribe](https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.gophish-phishing-simulator?tab=overview) | [Watch](https://youtu.be/kfNEhpFHPLA) |

---

## Available modules

Pick the module that matches your **product** × **cloud** × **tier**. Each module has one job and sensible defaults; you don't set a `product` variable.

### HailBytes ASM

| Module | Cloud | Tier | Use case |
|---|---|---|---|
| [`modules/asm-aws-single`](modules/asm-aws-single) | AWS | Single VM | Dev, PoC, SMB, single operator |
| [`modules/asm-aws-ha`](modules/asm-aws-ha) | AWS | HA hot-hot | Production SOC, Multi-AZ durability |
| [`modules/asm-aws-autoscale`](modules/asm-aws-autoscale) | AWS | Auto-scaling | MSSP, large enterprise, elastic scan workloads |
| [`modules/asm-azure-single`](modules/asm-azure-single) | Azure | Single VM | Dev, PoC, SMB |
| [`modules/asm-azure-ha`](modules/asm-azure-ha) | Azure | HA hot-hot | Production SOC, Zone-Redundant |
| [`modules/asm-azure-autoscale`](modules/asm-azure-autoscale) | Azure | Auto-scaling | MSSP, large enterprise |

### HailBytes SAT

| Module | Cloud | Tier | Use case |
|---|---|---|---|
| [`modules/sat-aws-single`](modules/sat-aws-single) | AWS | Single VM | Dev, PoC, small/mid-market |
| [`modules/sat-aws-ha`](modules/sat-aws-ha) | AWS | HA hot-hot | Production, multi-AZ |
| [`modules/sat-aws-autoscale`](modules/sat-aws-autoscale) | AWS | Auto-scaling | Large-population training (100k+ users), bursty campaigns, report generation |
| [`modules/sat-azure-single`](modules/sat-azure-single) | Azure | Single VM | Dev, PoC, small/mid-market |
| [`modules/sat-azure-ha`](modules/sat-azure-ha) | Azure | HA hot-hot | Production, Zone-Redundant |
| [`modules/sat-azure-autoscale`](modules/sat-azure-autoscale) | Azure | Auto-scaling | Large-population training, bursty campaigns |

### Supporting modules

| Module | Description |
|---|---|
| [`modules/network/aws`](modules/network/aws) | Optional VPC + 3-tier subnets + NAT gateways + Flow Logs. Use if you don't already have a landing zone. |
| [`modules/network/azure`](modules/network/azure) | Optional vnet + workload/LB/delegated-Postgres subnets + private DNS zone. |

---

## Which tier do I need?

```
                       Start here
                            │
             ┌── Will you run this in production? ──┐
             │                                       │
            No                                       Yes
             │                                       │
          *-single                ┌── Bursty workloads, MSSP, large-population
          (dev / PoC /            │   training, or high-volume scans?
          single operator)        │
                                 Yes                       No
                                  │                         │
                            *-autoscale                  *-ha
                            (ASG / VMSS,                 (2× active/active
                            read replicas,               behind LB, Multi-AZ
                            CloudWatch / Azure           managed Postgres)
                            Monitor)
```

| Tier | Approx. AWS infra cost (us-east-1, 2 vCPU per instance) |
|---|---|
| `*-single` | **~$84/mo** — 1× `m6i.large`, EBS gp3 |
| `*-ha` | **~$515/mo** — 2× `m6i.large` + ALB + Multi-AZ RDS |
| `*-autoscale` | **~$1,200+/mo** — ASG min 3, `db.r6g.large` Multi-AZ + read replica, ALB, CloudWatch |

> **The AWS modules default to `m6i.2xlarge`, 8 vCPU per instance**, which is four times this compute and, at $0.24/vCPU-hour, about $1,400/month of software per instance. Set `instance_type` to choose. Worked figures: [COST_SHAPES.md](COST_SHAPES.md).
>
> Infra costs **exclude HailBytes marketplace software fees**, which are billed separately by AWS/Azure on top of the VM hours. See per-module READMEs for sizing and Azure equivalents.

---

## Quick start

> No release tag exists yet ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so the snippets on this page pin a commit SHA. Move the pin forward deliberately; an unpinned or `?ref=main` source changes under you on the next `terraform init -upgrade`.
>
> **Moving an existing deployment's pin forward?** Read the migration notes in [CHANGELOG.md](CHANGELOG.md) first and check the plan: some releases roll or replace instances.

### ASM on AWS (single VM)

```hcl
module "hailbytes_asm" {
  source = "github.com/hailbytes/hailbytes-terraform-modules//modules/asm-aws-single?ref=33b5fc155facecec15257c825c3ea4c566ce671c"

  environment   = "prod"
  vpc_id        = "vpc-xxxxxxxx"
  subnet_id     = "subnet-xxxxxxxx"
  allowed_cidrs = ["10.0.0.0/8"]
}
```

### SAT on Azure (auto-scaling, large-population training)

```hcl
module "hailbytes_sat" {
  source = "github.com/hailbytes/hailbytes-terraform-modules//modules/sat-azure-autoscale?ref=33b5fc155facecec15257c825c3ea4c566ce671c"

  environment            = "prod"
  resource_group_name    = "rg-hailbytes-prod"
  location               = "eastus"
  vm_subnet_id           = azurerm_subnet.workload.id
  db_delegated_subnet_id = azurerm_subnet.db.id
  private_dns_zone_id    = azurerm_private_dns_zone.pg.id
  allowed_cidrs          = ["10.0.0.0/8"]
  admin_username         = "hbadmin"
  ssh_public_key         = file("~/.ssh/id_ed25519.pub")
  alert_email            = "soc-oncall@example.com"

  vmss_min_count   = 3
  vmss_max_count   = 30
  db_replica_count = 2

  enable_managed_redis = false # unused by the images; see CHANGELOG
}
```

For runnable configurations use the [`quickstart/`](quickstart) roots, or the `examples/basic` directory under each tier module (`modules/single-vm/<cloud>`, `modules/ha-hot-hot/<cloud>`, `modules/unlimited-scale/<cloud>`). The product modules themselves ship no `examples/` directory.

---

## How the modules are structured

Each product-prefixed module (e.g. `asm-aws-ha`) is a thin wrapper around an internal tier module (`modules/single-vm/aws`, `modules/ha-hot-hot/aws`, `modules/unlimited-scale/aws` and their Azure counterparts) with `product` hardcoded. The wrappers are the **public interface** — what you import. The tier modules underneath are the **implementation** — one source of truth for each tier × cloud combination.

This means a security fix or feature change to the HA tier on AWS lands in `modules/ha-hot-hot/aws/` once and is automatically picked up by both `asm-aws-ha` and `sat-aws-ha`.

You can import the tier modules directly if you want to set `product` yourself, but the product-prefixed names are the supported public API.

---

## Billing cohesion — why we ship Terraform but not the software

HailBytes ships **infrastructure-as-code (free, MPL-2.0)** that orchestrates **commercial VM images (paid, billed by the cloud marketplace)**. The Terraform is the deployment recipe; the AMI/VHD is the product.

Every module deploys *exclusively* from a published HailBytes Marketplace image. There are no Dockerfiles, no source bundles, no raw installers, no `user_data` that downloads a payload from S3. This keeps customer payment, license entitlement, and HailBytes revenue all flowing through one cloud-native billing rail.

See [BILLING.md](BILLING.md) for the full model.

---

## Support matrix

| Module | Terraform | AWS provider | Azure provider | Tested clouds |
|---|---|---|---|---|
| All | `>= 1.5.0` | `>= 5.0` | `>= 4.0, < 5.0` | AWS commercial regions, Azure commercial regions |

GovCloud (AWS) and Azure Government are out of scope for v1.

---

## Patching and migration safety

Every module ships a procurement-grade safety net for HailBytes patches
and schema migrations: customer-initiated pre-patch backups (immutable
S3 / Azure Storage), rolling-replace with auto-rollback, post-patch
schema-version verification, and a DB-on-VM toggle for compliance-led
deployments. None of this requires manual portal clicks after
`terraform apply`.

See **[docs/PATCHING_AND_MIGRATION.md](docs/PATCHING_AND_MIGRATION.md)**
for the customer-facing runbook, the audit pointers for procurement /
security reviewers, and the variable reference.

The companion HailBytes SAT change (export / import API endpoints, plus
on-VM `ha-pre-patch-backup.sh` / `ha-post-patch-verify.sh` scripts) lands
in
[`hailbytes-sat@c804cac`](https://github.com/HailBytes/hailbytes-sat)
with the runbook in
[`hailbytes-sat/docs/AWS_HA_DEPLOYMENT.md`](https://github.com/HailBytes/hailbytes-sat/blob/main/docs/AWS_HA_DEPLOYMENT.md).

---

## Documentation

- [ARCHITECTURE.md](ARCHITECTURE.md) — per-tier diagrams and rationale, shared responsibility model
- [BILLING.md](BILLING.md) — marketplace billing model, why no containers
- [COST_SHAPES.md](COST_SHAPES.md) — three AWS deployment shapes side-by-side (single / HA / unlimited-scale) with per-vCore meter and procurement-grade pricing
- [SECURITY.md](SECURITY.md) — responsible disclosure
- [SECURITY-DEFAULTS.md](SECURITY-DEFAULTS.md) — encryption / IMDSv2 / IAM / NSG defaults baked into modules
- [docs/PATCHING_AND_MIGRATION.md](docs/PATCHING_AND_MIGRATION.md) — pre-patch backups, rolling-replace, auto-rollback, DB mode toggle
- [docs/AZURE_PROGRAMMATIC_DEPLOYMENT.md](docs/AZURE_PROGRAMMATIC_DEPLOYMENT.md) — accepting the Marketplace image terms ("programmatic deployment") once per subscription, and why Terraform should not own them
- [docs/videos/](docs/videos) — deploy videos per cloud: chapter scripts and the sources that render them
- [docs/AZURE_STATE_RECOVERY.md](docs/AZURE_STATE_RECOVERY.md) — recovering a deployment whose Terraform state was lost, and the remote backend that prevents it
- [CHANGELOG.md](CHANGELOG.md) — release history

---

## Support

- 📧 [support@hailbytes.com](mailto:support@hailbytes.com)
- 📖 [hailbytes.com/deploy](https://hailbytes.com/deploy)
- 🔒 Security issues: see [SECURITY.md](SECURITY.md)

---

## Contributing

PRs welcome. Every PR must pass `terraform validate`, `tflint`, `checkov`, and `trivy` (see [`.github/workflows`](.github/workflows)).

**Contributions that bypass marketplace billing will be closed without merge.** This includes:

- Dockerfiles or container manifests for HailBytes products
- `user_data` / cloud-init that downloads HailBytes binaries from a non-marketplace source
- Modules that deploy from custom-built AMIs/VHDs rather than the Marketplace listing
- Any path that lets a customer run HailBytes software without a marketplace subscription

---

## License

Mozilla Public License 2.0 — see [LICENSE](LICENSE) for details.
HailBytes software itself is commercial and requires an active marketplace subscription.
