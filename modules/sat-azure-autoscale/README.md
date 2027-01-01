# `sat-azure-autoscale`

HailBytes SAT (Security Awareness Training / phishing simulation) deployed on Azure — **Auto-scaling (ASG / VMSS with read replicas and full observability)** tier.

This module is a thin wrapper around [`modules/unlimited-scale/azure`](../unlimited-scale/azure) with `product = "sat"` hardcoded. All other variables, defaults, outputs, security posture, and marketplace lookup logic come from the inner tier module — see its README for the architecture diagram, cost estimate, prerequisites, and detailed inputs.

## Usage

> No release tag exists yet ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so the snippets on this page pin a commit SHA. Move the pin forward deliberately; an unpinned or `?ref=main` source changes under you on the next `terraform init -upgrade`.

```hcl
module "hailbytes_sat" {
  source = "github.com/hailbytes/hailbytes-terraform-modules//modules/sat-azure-autoscale?ref=33b5fc155facecec15257c825c3ea4c566ce671c"

  # Unused by the images, and Azure refuses it to tenants that never had one.
  # Leave this out only if an existing deployment already has a cache to keep.
  enable_managed_redis = false

  # ... see modules/unlimited-scale/azure/README.md for required and optional variables
}
```

## Phishing frontend and the two allow-lists

SAT fronts two surfaces with opposite audiences: the admin console on **443**
(governed by `allowed_cidrs`, for your operators) and the phishing landing pages
plus their click/open tracking on **80** (governed by `phish_allowed_cidrs`, for
your simulation targets). `phish_allowed_cidrs` defaults to `null`, which
inherits `allowed_cidrs` — and for a real simulation that is almost always
wrong, because a console locked to an office range locks every target out of the
landing pages while the campaign still sends:

```hcl
allowed_cidrs       = ["203.0.113.0/24"]  # operators only
phish_allowed_cidrs = ["0.0.0.0/0"]       # targets, i.e. the internet
```

Point your phishing domain at `load_balancer_public_ip`. When
`enable_application_gateway = true` the gateway fronts the admin console only —
a WAF in front of a simulated credential-harvest page blocks the interactions
the product records.

See [`modules/unlimited-scale/azure/README.md`](../unlimited-scale/azure/README.md#network-exposure-two-surfaces-two-allow-lists) for the health-check
reasoning and the full ports table.

## Marketplace subscription

Before applying, subscribe to the **HailBytes SAT (Security Awareness Training / phishing simulation)** listing on Azure Marketplace. See the [top-level README](../../README.md#marketplace-subscriptions) for the subscription links.

## Inputs and outputs

See [`variables.tf`](variables.tf) and [`outputs.tf`](outputs.tf) in this directory. They mirror the inner module's surface, minus the hardcoded `product` variable.
