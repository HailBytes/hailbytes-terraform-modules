# `ha-hot-hot/azure`

Two HailBytes Marketplace Linux VMs in **active/active** behind a Standard Load Balancer, with shared state in **Azure Database for PostgreSQL Flexible Server** (Zone-Redundant HA).

> [!IMPORTANT]
> **Marketplace subscription required.** Subscribe to [HailBytes ASM](https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.hardened_ubuntu_with_rengine) or [HailBytes SAT](https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.gophish-phishing-simulator?tab=overview) on Azure Marketplace before applying.

## Architecture

```mermaid
flowchart TB
    User([Operators]) -->|HTTPS 443| LB[Standard Load Balancer<br/>health: /health]
    LB --> VM1[(VM #1<br/>Zone 1<br/>Marketplace image)]
    LB --> VM2[(VM #2<br/>Zone 2<br/>Marketplace image)]
    VM1 --> KV[(Key Vault<br/>DB password)]
    VM2 --> KV
    VM1 -->|TLS, Private Link| RC[(Azure Cache for Redis<br/>Standard or Premium<br/>optional, not used by the images)]
    VM2 -->|TLS, Private Link| RC
    VM1 -->|TLS, vnet-integrated| PG[(Postgres Flexible Server<br/>ZoneRedundant HA primary)]
    VM2 -->|TLS, vnet-integrated| PG
    PG -.replication.-> PGS[(Standby in second zone)]
    RC -.failover.-> RCS[(Replica — same zone unless<br/>redis_sku_name = Premium)]
```

## Network exposure: two surfaces, two allow-lists

SAT deployments front **two** things, and they have opposite audiences:

| Surface | Frontend port | Backend | Governed by | Who reaches it |
|---|---|---|---|---|
| Admin console | 443 | `admin_port` (3333) | `allowed_cidrs` | Your operators — an office or VPN range |
| Phishing / landing pages | 80 | `phish_port` (80) | `phish_allowed_cidrs` | Your simulation targets — wherever they are |

`phish_allowed_cidrs` defaults to `null`, which inherits `allowed_cidrs` and
reproduces the historical single-list behaviour exactly, so an existing
deployment plans clean.

**Inheriting is the wrong answer for most real simulations.** A console locked
to `203.0.113.0/24` also locks every target outside that range out of the
landing pages. The campaign still sends; the targets get a connection timeout;
and the deployment records no opens and no clicks — which looks like a broken
product rather than a firewall rule. Set the list explicitly:

```hcl
allowed_cidrs       = ["203.0.113.0/24"]  # operators only
phish_allowed_cidrs = ["0.0.0.0/0"]       # targets, i.e. the internet
```

`allow_internet_ingress` does not gate `phish_allowed_cidrs`. That flag guards
the admin surface, and requiring it here would re-couple the two lists this
variable exists to separate.

ASM has no phishing surface, so `phish_allowed_cidrs` is inert on
`asm-azure-ha` — it is exposed only because wrappers forward the full core
surface.

## TLS termination

The default frontend is the Standard Load Balancer, which does **TCP passthrough on 443** — the operator's browser terminates TLS directly against the VM's self-signed certificate. The marketplace AMI generates that certificate on first boot with the per-VM hostname as the CN, so it will **not** match the LB public IP nor any DNS record (Azure Private DNS, Route 53, etc.) you point at it. Browsers will warn on every visit.

For production, pick one:

- **Recommended.** Set `enable_application_gateway = true` and supply a valid PFX bundle via `appgw_tls_pfx_base64` / `appgw_tls_pfx_password`. App Gateway terminates TLS with your certificate; the backend hop to the VMs is not user-visible. This also unlocks `waf_policy_id` for WAF parity with the AWS ALB story.
- Front the module with your own upstream L7 LB / reverse proxy (Azure Front Door, NGINX, etc.) that terminates TLS with a certificate matching the URL operators actually use.

The default LB mode is appropriate for dev / PoC and for compliance-led deployments where the operator URL is the per-VM hostname inside a private vnet.

## Cost estimate (East US, pay-as-you-go)

For the three-shape AWS comparison and the canonical procurement-grade
source, see [`COST_SHAPES.md`](../../../COST_SHAPES.md). Azure pricing
below is the Azure equivalent of the AWS HA table; the marketplace
meter and tier sizing are aligned.

| Component | Default | ~Monthly |
|---|---|---|
| 2× `Standard_D2s_v5` | 24/7 | $140 |
| 2× Premium SSD OS | 64 GB | $20 |
| 2× Premium SSD data | 256 GB | $70 |
| Standard Load Balancer + 1 rule | | $25 |
| Azure Cache for Redis (`Standard C1`, primary/replica — **not** zone-redundant) | optional, the images do not use it yet | $101 |
| Postgres Flexible Server `GP_Standard_D2ds_v5` Zone-Redundant | 128 GB | $260 |
| Postgres backups | retained 14d | $15 |
| Key Vault | secrets ops | $1 |
| **Total infrastructure** | | **~$585/month** |
| **HailBytes marketplace software fee** ($0.24/vCPU-hr) | 4 vCPU × 730h | **~$700/mo** |
| **All-in (procurement-grade)** | | **~$1,285/month** |

## Prerequisites

- Virtual network with:
  - A subnet for VMs (`vm_subnet_id`)
  - A subnet **delegated** to `Microsoft.DBforPostgreSQL/flexibleServers` (`db_delegated_subnet_id`)
  - A private DNS zone `privatelink.postgres.database.azure.com` linked to the vnet (`private_dns_zone_id`)
- Marketplace subscription accepted (handled by module unless you set `accept_marketplace_terms = false`)
- Subscription-level permissions to provision Azure Cache for Redis (Standard tier or higher — Basic is single-node and not HA-safe)

> [!IMPORTANT]
> **Redis zone redundancy needs the Premium tier.** The default `Standard C1`
> gives a primary/replica pair, but Azure only offers *zone redundancy* for
> Azure Cache for Redis on Premium and above, and this module only sets `zones`
> when `redis_sku_name = "Premium"`. If a customer's requirement is "every tier
> is zone-redundant", move them to Premium P1 (+$304/month over Standard C1) —
> don't describe the default as zone-redundant, because it isn't.

> [!WARNING]
> **Azure Cache for Redis is being retired.** Microsoft has published retirement
> dates for every tier: Basic/Standard/**Premium** on **2028-09-30** (instances
> disabled from 2028-10-01), Enterprise/Enterprise Flash on **2027-03-31**. The
> replacement is [Azure Managed
> Redis](https://learn.microsoft.com/en-us/azure/redis/overview), a first-party
> service with no Marketplace component.
>
> Read this alongside the note above before quoting the Premium upgrade: Azure
> Managed Redis is **zone-redundant by default**, so it delivers zone redundancy
> without the Premium step-up, and it authenticates with Entra ID rather than
> access keys. For any contract term running past 2028, migration is the
> destination, not Premium. This module has not moved yet — the change touches
> the resource type, the clustering contract, and the credential model the
> marketplace image consumes. See
> [`AZURE_HA_PARITY_AUDIT.md`](../../../docs/AZURE_HA_PARITY_AUDIT.md#new-finding--azure-cache-for-redis-is-being-retired).
> Source: [retirement
> FAQ](https://learn.microsoft.com/en-us/azure/azure-cache-for-redis/retirement-faq).

## Names and addresses that cannot be re-taken

Two resources here are not idempotent in the way the rest of the stack is: once
spent, the identifier does not come back on the next apply. Both cost a customer
deployment time in September 2026.

### The Key Vault name

Key Vault names are **globally unique**, this module sets
`purge_protection_enabled = true` (the disk encryption set requires it), and a
deleted vault reserves its name for **30 days** with no force-purge. The derived
name is `<name_prefix>kv`, which is unique per `name_prefix` — not per
deployment. Two consequences:

- Two stacks sharing a `name_prefix` cannot coexist. On module defaults
  `name_prefix` falls back to `hailbytes-<product>-<environment>`, so every
  default `sat`/`prod` caller asks Azure for `hailbytessatprodkv`.
- The standard reaction to a half-built stack — change `resource_group_name` and
  re-run — plans a destroy of the old group, vault included, and a create of a
  vault with **the same name**. The create then fails on a name its own destroy
  just spent:

  ```
  400 SoftDeletedVaultDoesNotExist: A soft deleted vault with the given name
  does not exist.
  ```

  The message is about recovery, so it reads as soft delete or RBAC. It is
  neither.

`key_vault_name_random_suffix = true` appends a 6-character suffix keyed on
`resource_group_name` and `location`, so a new resource group always draws a new
name. **Set it on new deployments only.** On a deployment that already has a
vault it renames one — and a renamed Key Vault is a destroyed one, taking the
database password, the session keys and the disk encryption key with it, then
reserving the old name for 30 days so the module ref cannot simply be rolled
back. For an existing deployment set `key_vault_name` to the name you already
hold, which pins it explicitly instead of leaving it an accident of
`name_prefix`.

### The public IP

Azure has **no undelete for a public IP**: a deleted address returns to the pool.
An address reserved inside the deployment's own resource group goes with that
group when a failed attempt is torn down, which is how one deployment lost the
address its hostname resolved to.

- Reserve addresses in a **separate** resource group and pass them as
  `public_ip_id` / `appgw_public_ip_id`. Their lifecycle stays yours, so they
  survive a `terraform destroy` and DNS stays valid across a rebuild.
- For addresses this module creates, `enable_public_ip_delete_lock = true` puts a
  `CanNotDelete` lock on them. Same trade-off as `enable_db_delete_lock`: it
  blocks deletion by anyone, `terraform destroy` included, so disable it in its
  own apply before a planned teardown.

A public IP also attaches to **exactly one** resource, so `public_ip_id` and
`appgw_public_ip_id` cannot name the same address — the module refuses that pair
at plan time rather than letting Azure fail part-way through building the
gateway with `PublicIPAddressCannotBeUsedBySeveralResources`.

What to do about it **differs by product, and getting it wrong caused an
outage**:

- **SAT: reserve two addresses.** The two frontends are not interchangeable.
  The gateway carries one listener on 443 to the admin console and has no
  port-80 path; the load balancer carries `443 -> admin_port` **and**
  `80 -> phish_port` on a single frontend. Freeing the load balancer's address
  for the gateway takes the phishing landing pages off the internet. Budget two
  reserved addresses and two hostnames — console on the gateway, landing pages
  on the load balancer.
- **ASM: either works.** The load balancer carries only the admin port, so
  nothing addresses it once the gateway is up. Reserve a second address, or move
  the existing one across in two applies (`public_ip_id = null`, apply; then set
  `appgw_public_ip_id`, apply) — the address must be released before it can be
  re-attached and Terraform cannot order that itself. `lb_frontend_public =
  false` in the second apply is tidier still: the load balancer then needs no
  public address at all.

See [`quickstart/azure-ha-byoip`](../../../quickstart/azure-ha-byoip) for the
worked version.

## Usage

> No release tag exists yet ([#48](https://github.com/HailBytes/hailbytes-terraform-modules/issues/48)), so the snippets on this page pin a commit SHA. Move the pin forward deliberately; an unpinned or `?ref=main` source changes under you on the next `terraform init -upgrade`.

```hcl
module "hailbytes_asm_ha" {
  source = "github.com/hailbytes/hailbytes-terraform-modules//modules/ha-hot-hot/azure?ref=33b5fc155facecec15257c825c3ea4c566ce671c"

  product                = "asm"
  environment            = "prod"
  resource_group_name    = "rg-hailbytes-prod"
  location               = "eastus"
  vm_subnet_id           = azurerm_subnet.workload.id
  lb_subnet_id           = azurerm_subnet.workload.id
  vm_subnet_is_lb_subnet = true # both point at one subnet — see below
  db_delegated_subnet_id = azurerm_subnet.db.id
  private_dns_zone_id    = azurerm_private_dns_zone.pg.id
  allowed_cidrs          = ["10.0.0.0/8"]
  admin_username         = "hbadmin"
  ssh_public_key         = file("~/.ssh/id_ed25519.pub")
}
```

### `vm_subnet_is_lb_subnet`

Azure allows exactly one NSG per subnet. When `vm_subnet_id` and `lb_subnet_id`
name the same subnet — as in the example above — the module's LB NSG already
filters it, so set `vm_subnet_is_lb_subnet = true` and the module skips its
dedicated VM NSG. Leave it at the default `false` when the two are distinct
subnets, which is what [`modules/network/azure`](../../network/azure) emits.

It is a flag rather than a `vm_subnet_id != lb_subnet_id` comparison because the
module branches on it with `count`/`for_each`, and Terraform must resolve those
during **plan**. If you create the subnets in the same `terraform apply` that
calls this module, both IDs are still *"known after apply"* at that point, and
comparing them would fail the whole plan:

```
Error: Invalid count argument
The "count" value depends on resource attributes that cannot be determined
until apply...
```

Set it wrong and you get a loud failure, not a silent one: a `true` that should
be `false` leaves the VM subnet unfiltered by this module, and a `false` that
should be `true` makes Azure reject a second NSG association on an
already-filtered subnet. The module's `check` block reports the mismatch on the
first apply where both IDs are known.

## Deployment

```bash
cd examples/basic
cp terraform.tfvars.example terraform.tfvars
# edit terraform.tfvars — replace every REPLACE placeholder before applying
terraform init && terraform apply
```

## Post-deploy verification

```bash
# 1. Public IP serving traffic
curl https://$(terraform output -raw load_balancer_public_ip)/health

# 2. Postgres reachable from VMs (via SSH bastion + psql)
# 3. Failover: stop one VM, verify second continues serving
az vm deallocate -g <rg> -n $(terraform output -json vm_ids | jq -r '.[0] | split("/")[-1]')
```

## Inputs / Outputs

See [`variables.tf`](variables.tf) and [`outputs.tf`](outputs.tf).
