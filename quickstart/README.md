# Quickstart

Two ways in, depending on how much you want to decide yourself.

## Guided (recommended for a first deployment)

Run this in **AWS CloudShell** or **Azure Cloud Shell**. Both already have `git`
and their own CLI. Azure Cloud Shell also has `terraform`; AWS CloudShell does
not, so there the script offers to install it into `~/bin`:

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/HailBytes/hailbytes-terraform-modules/main/quickstart/deploy.sh)
```

[`deploy.sh`](deploy.sh) detects which cloud it is running in, then walks you
through:

1. **Prerequisites** — confirms the tools and that you are signed in, and shows
   which subscription or account you are about to deploy into.
2. **Marketplace subscription** — checks whether the product image is actually
   visible to your account in your region, and links the listing if it isn't.
   An unsubscribed offer is the single most common reason a first `apply` fails.
3. **Deployment shape** — product, tier, region, database backend, frontend.
4. **Plan, then apply** — writes a `main.tf` you own and can keep in version
   control, runs `terraform plan`, shows it to you, and applies only after you
   type `APPLY` in full.

**Nothing is created until you confirm a plan.** If you answer no at the end,
the generated configuration stays in `~/hailbytes-deploy` and you can run
Terraform there yourself.

**Interrupted, or the apply failed? Run the same command again.** It finds the
configuration it wrote, offers to carry on with it, and Terraform creates only
what is missing. What was already built keeps billing until you finish or
`terraform destroy` it.

### It warns you before anything expensive

Every question that materially changes the bill prints a `COST IMPACT` block
with real figures and waits for you to acknowledge it. The six that matter
most:

| Choice | Why it's flagged |
|---|---|
| HA tier | ~2.8× the all-in cost of a single VM — not 2×, because the zone-redundant database bills 2× compute *and* 2× storage for the standby |
| Autoscale tier | Every scaled-out instance meters at $0.24/vCPU-hour, and the ceiling is whatever you set `max` to |
| Read replicas | Each is a full database server — ~$3,858/year each, and a 3-instance deployment rarely needs any |
| `db_mode` = self-managed VM | *Cheaper infrastructure and cheaper overall* — the DB VM boots plain Canonical Ubuntu with apt-installed PostgreSQL, **not** the HailBytes Marketplace image, so it does **not** carry the meter. What you give up is managed backups, point-in-time restore and automatic failover |
| `db_mode` = external | Removes the database from your cloud bill entirely, but availability, backups and PITR become yours |
| Application Gateway | ~$187/mo (or ~$336 with WAF) — 10–18× the load balancer it sits in front of, which stays in the topology |

It also tells you the things that look like savings and aren't: `SameZone` HA
costs the same as `ZoneRedundant`, and Flexible Server storage can grow but
never shrink, so day-one over-provisioning is permanent.

### It warns you about two things that aren't costs

**The Key Vault 30-day trap.** Azure Key Vault names are globally unique, and
the vault is created with purge protection and a 30-day soft-delete window that
cannot be waived (a disk encryption set requires purge protection). Destroy a
deployment and re-create it under the same name inside 30 days and the apply
fails, with no force-purge available. The wizard asks whether this is a
throwaway PoC and generates a unique vault name if so — which is free, and the
alternative is waiting out a month.

**Azure Cache for Redis is being retired.** Basic/Standard/Premium on
2028-09-30, Enterprise on 2027-03-31. The wizard says so before it provisions
one, and specifically steers away from buying the Premium tier for zone
redundancy: the successor, Azure Managed Redis, is zone-redundant by default and
costs about a quarter as much.

### Database options

The wizard asks how you want the database provisioned, because this is the
largest cost line in every HA and autoscale deployment and the answer depends
on what the customer already runs:

| Option | What you get | What you own |
|---|---|---|
| **Managed** (`flexible_server` / `rds`) — default | Zone-redundant, automated backups, point-in-time restore, automatic failover | Nothing; the cloud runs it |
| **Self-managed VM** (`vm` / `ec2`) | A dedicated instance running PostgreSQL 16. HA tier only | Backups, patching, availability. Does not carry the per-vCPU meter |
| **External** | Nothing — we connect to your server | Everything about the database. TLS is enforced; the pre-patch routine will not snapshot a server we don't own. |

## Manual

If you would rather read the Terraform first, there is a complete root config
for every product, cloud and tier — networking included — that you can copy,
edit and apply:

| | Single VM | HA hot-hot | Autoscale |
|---|---|---|---|
| SAT on Azure | [`azure-single`](azure-single) | [`azure-ha`](azure-ha) | [`azure-autoscale`](azure-autoscale) |
| ASM on Azure | [`azure-asm-single`](azure-asm-single) | [`azure-asm-ha`](azure-asm-ha) | [`azure-asm-autoscale`](azure-asm-autoscale) |
| SAT on AWS | [`aws-sat-single`](aws-sat-single) | [`aws-sat-ha`](aws-sat-ha) | [`aws-sat-autoscale`](aws-sat-autoscale) |
| ASM on AWS | [`aws-asm-single`](aws-asm-single) | [`aws-asm-ha`](aws-asm-ha) | [`aws-asm-autoscale`](aws-asm-autoscale) |

The wizard writes the same wiring, network and first certificate included. Choose
these instead when you want every setting in front of you, or one deployment per
client. Per-tier module documentation lives under [`../modules/`](../modules).

## One deployment per client (MSSPs)

[`../docs/AZURE_MSSP_RUNBOOK.md`](../docs/AZURE_MSSP_RUNBOOK.md) and
[`../docs/AWS_MSSP_RUNBOOK.md`](../docs/AWS_MSSP_RUNBOOK.md) are the
step-by-step, from an empty subscription or account to a live console and back
to nothing with `terraform destroy`. On AWS the same `customer` input names and
tags everything; there are no Marketplace terms in Terraform to worry about,
and [`bootstrap-state-aws.sh`](bootstrap-state-aws.sh) and
[`empty-bucket-aws.sh`](empty-bucket-aws.sh) cover state and teardown.

On Azure, set `customer` in each client's `terraform.tfvars` (or `HB_CUSTOMER`
for the Cloud Shell scripts). That gives
the client its own resource names, a `customer=<name>` tag on everything, and
leaves the subscription-wide Marketplace terms to `preflight-azure.sh
--accept-terms`. Otherwise the second client's apply fails on terms the first
already accepted, and destroying either one cancels them for both.

## Cleaning up after test deploys

Repeated test deploys leave resource groups behind, and the leftovers are not
inert: a half-built load balancer, an orphaned diagnostic setting or a
pre-existing key vault makes the **next** apply stop partway through with
`already exists - to be managed via Terraform this resource needs to be
imported`, after other resources have already been created.

## Terraform state

`terraform init` with no backend keeps state in the working directory. In Azure
Cloud Shell that directory only survives if the session has a storage account
mounted, so an ephemeral session takes the state with it and leaves a running
deployment nothing describes.

[`bootstrap-state-azure.sh`](bootstrap-state-azure.sh) creates the blob storage
Terraform keeps state in and writes the matching `backend.tf`. Run it **before**
the first apply:

```bash
./quickstart/bootstrap-state-azure.sh --out ~/hailbytes-deploy
```

`deploy.sh` offers to run it for you, and `azure-ha/cloudshell.sh` runs it
unless `HB_SKIP_REMOTE_STATE` is set. Already lost a state file?
[`docs/AZURE_STATE_RECOVERY.md`](../docs/AZURE_STATE_RECOVERY.md) is the
recovery, and `sweep-azure.sh imports` prints the commands it needs.

[`sweep-azure.sh`](sweep-azure.sh) finds that debris:

```bash
./quickstart/sweep-azure.sh list --prefix myprefix   # inventory
./quickstart/sweep-azure.sh show <rg>                # what is inside, incl. child resources
./quickstart/sweep-azure.sh imports <rg>             # PRINT terraform import commands
./quickstart/sweep-azure.sh delete <rg>              # delete it, with guards
```

`list`, `show` and `imports` change nothing.

`show` reports child resources that **`az resource list` does not show** — a
diagnostic setting on a load balancer is the one that most often blocks an
apply.

For test debris, deleting is almost always the right answer and importing
almost never is: `terraform import` writes ownership into state, so a resource
whose settings don't exactly match the configuration gets mutated by the next
apply and deleted by the next destroy. `imports` therefore **prints** commands
for you to read and choose from and never runs one. When it does emit them it
includes the load balancer's children (pool, probes, rules) — importing the
load balancer alone just moves the same failure one layer down.

`delete` refuses outright when the hostname you pass with `--hostname`
currently resolves to an address inside the group, because Azure has **no
undelete for a public IP**: deleting the group loses the address permanently
and forces a DNS change. Locks, storage accounts and unattached public IPs are
reported before it asks you to type the group name. There is no `--force`.

## When a deployment fails

[`explain.sh`](explain.sh) turns a failure into the next thing to do:

```bash
terraform apply 2>&1 | tee apply.log
./quickstart/explain.sh apply.log
```

`deploy.sh` runs it for you automatically if an apply fails.

It is read-only — no cloud credentials, no API calls — so it is also safe to
run against a log somebody sends you.

For each failure it recognises it prints **what happened**, **who can fix it**
(you, or whoever administers the subscription), and the exact command or portal
page. Where the fix needs more access than the deployer has, it prints a
paragraph to forward as-is, with the refused action and scope already extracted
from the cloud's own error message.

That last part matters because some of these errors name the wrong cause:

| The cloud says | The cause actually is |
|---|---|
| `SoftDeletedVaultDoesNotExist` on a Key Vault | RBAC scope — the provider's pre-create lookup is a subscription-scoped read that resource-group-scoped access cannot perform |
| `Multi-Zone HA is not supported in this region` | Granted per subscription and per region, and only where the region has zonal capacity for Postgres. Having availability zones is not the same thing. See [AZURE_POSTGRES_ZONE_REDUNDANT_HA.md](../docs/AZURE_POSTGRES_ZONE_REDUNDANT_HA.md) |
| `exceeding approved standardDSv5Family Cores quota` | Every Dsv5 size draws that one pool, so no Dsv5 size will work regardless of vCPU count |

Each of those cost a customer round trip to diagnose before this existed.

## Testing

The wizard is interactive, but its pure logic is unit-tested and runs in CI:

```bash
bash quickstart/tests/deploy_test.sh
bash quickstart/tests/cloud_prereqs_test.sh
bash quickstart/tests/sweep_azure_test.sh
bash quickstart/tests/explain_test.sh
```

`deploy_test.sh` covers cloud detection, the tier → module-name mapping (a typo
there would point a customer at a module that doesn't exist), the marketplace
identifiers matching the Terraform modules, the apply gate requiring the
literal word `APPLY`, external-DB password file handling, and an assertion
that **every** billing-relevant branch emits a cost warning — so a future
contributor can't add an expensive option without one.

`cloud_prereqs_test.sh` covers the cloud-account-prerequisites check the
wizard runs right after you pick a tier (`check_cloud_prerequisites` — Azure
resource-provider registration state, AWS service-linked-role existence)
against a mocked `az`/`aws`, no real cloud credentials needed. It also asserts
that the provider/role lists in the standalone `preflight-azure.sh` /
`preflight-aws.sh` scripts stay in sync with the wizard's copies — the two
paths would otherwise silently drift apart, which is exactly what happened to
[`docs/DEPLOY_FROM_GALLERY.md`](../docs/DEPLOY_FROM_GALLERY.md)'s provider list
before this test existed.

`explain_test.sh` covers `explain.sh` using **real** error text from customer
and lab deployments rather than paraphrases — this tool works by matching
provider error strings, so a paraphrased fixture would test the paraphrase. It
also asserts that nothing is invented: every script path, module variable and
marketplace identifier the tool tells a reader to use is checked against this
repository. Advice that does not work costs a round trip *and* the reader's
confidence in the rest of the output.

`tests/azure_live_drill.sh` is the part the mocked suites cannot do: it runs
against a real subscription and proves Azure *accepts* what the scripts emit.

```bash
./quickstart/tests/azure_live_drill.sh backend    # ~5 min,  ~$0
./quickstart/tests/azure_live_drill.sh recovery   # ~45 min, a few dollars
./quickstart/tests/azure_live_drill.sh cleanup    # remove what drills left
```

`backend` deploys one empty resource group through the new remote backend, then
**deletes the working directory** and requires `terraform plan` to come back
with no changes — the incident, reproduced and then survived. `recovery` does
the whole runbook end to end: deploy the HA tier, destroy the state, rebuild it
from `sweep-azure.sh imports`, and require a clean plan plus every baseline
resource back in state. Anything missing is a gap in the import coverage, and
the drill names it.

Everything a drill creates is named `hbdrill-*` with a UTC timestamp, and
nothing is deleted unless its name carries that prefix.

`sweep_azure_test.sh` covers `sweep-azure.sh` against a mocked `az`. Its two
targets are the failure modes that are silent rather than loud: reporting
"nothing to clean up" when the lookup merely **failed** (an expired login
otherwise reads as an all-clear on precisely the question being asked), and
reading `az ... -o tsv` columns by a position the CLI does not use — with the
multiselect *hash* form (`[].{k:a,...}`) the CLI emits columns **sorted by
key**, not in written order, so `[].{type:type,name:name}` arrives name-first.
The mock reproduces that sorting rather than papering over it, and a static
assertion fails the build if a hash-form query reappears.

`deploy.sh` can be sourced for testing without running the wizard:

```bash
HAILBYTES_WIZARD_LIB=1 . quickstart/deploy.sh
```

## Related

- [`../AZURE_COST_SHAPES.md`](../AZURE_COST_SHAPES.md) — the verified figures the cost warnings are drawn from, plus the levers that reduce them
- [`../COST_SHAPES.md`](../COST_SHAPES.md) — AWS shapes and the channel SKU mapping
- [`../docs/AZURE_HA_PARITY_AUDIT.md`](../docs/AZURE_HA_PARITY_AUDIT.md) — what the Azure topology does and does not deliver today
- [`../docs/AZURE_PATCHING_AND_MIGRATION.md`](../docs/AZURE_PATCHING_AND_MIGRATION.md) — read before your first image update
