# `asm-aws-autoscale`

HailBytes ASM (Attack Surface Management) deployed on AWS — **Auto-scaling (ASG / VMSS with read replicas and full observability)** tier.

This module is a thin wrapper around [`modules/unlimited-scale/aws`](../unlimited-scale/aws) with `product = "asm"` hardcoded. All other variables, defaults, outputs, security posture, and marketplace lookup logic come from the inner tier module — see its README for the architecture diagram, cost estimate, prerequisites, and detailed inputs.

## Usage

> No release tag exists yet ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so the snippets on this page pin a commit SHA. Move the pin forward deliberately; an unpinned or `?ref=main` source changes under you on the next `terraform init -upgrade`.

```hcl
module "hailbytes_asm" {
  source = "github.com/hailbytes/hailbytes-terraform-modules//modules/asm-aws-autoscale?ref=1294d40c09b88ac48365d85d4baacedba58391ed"

  # ... see modules/unlimited-scale/aws/README.md for required and optional variables
}
```

## Marketplace subscription

Before applying, subscribe to the **HailBytes ASM (Attack Surface Management)** listing on AWS Marketplace. See the [top-level README](../../README.md#marketplace-subscriptions) for the subscription links.

## VPC Flow Log retention

When `enable_flow_logs` is true (the default), the CloudWatch log group `/aws/vpc-flow-logs/<name_prefix>` keeps events for `flow_log_retention_days` days (default `30`). The value must be one CloudWatch Logs accepts (`0` = never expire, 1, 3, 5, 7, 14, 30, 60, 90, 120, 150, 180, 365, 400, 545, 731, 1096, 1827, 2192, 2557, 2922, 3288, 3653); anything else fails at plan time. Changing it updates the log group in place.

## Inputs and outputs

See [`variables.tf`](variables.tf) and [`outputs.tf`](outputs.tf) in this directory. They mirror the inner module's surface, minus the hardcoded `product` variable.
