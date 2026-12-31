# Variables for SAT on Azure (ha)
# Mirrors modules/ha-hot-hot/azure/variables.tf (without `product`,
# which is hardcoded by this wrapper).

variable "resource_group_name" {
  type = string
}

variable "location" {
  type = string
}

variable "vm_subnet_id" {
  description = "Subnet for VMs. Must be in a vnet that also contains delegated subnet for Flexible Server Postgres."
  type        = string
}

variable "db_delegated_subnet_id" {
  description = "Subnet delegated to Microsoft.DBforPostgreSQL/flexibleServers (vnet-integrated Postgres). Required when db_mode = \"flexible_server\", which a precondition in the core module enforces. Leave null in \"vm\" and \"external\" modes: there is no Flexible Server to inject, so demanding it would force a delegated subnet nobody uses."
  type        = string
  default     = null
}

variable "private_dns_zone_id" {
  description = "Private DNS zone ID for postgres.database.azure.com (linked to the vnet). Required when db_mode = \"flexible_server\", which a precondition in the core module enforces. Leave null in \"vm\" and \"external\" modes."
  type        = string
  default     = null
}

variable "lb_subnet_id" {
  description = "Subnet for the internal Standard Load Balancer frontend. Often the same as vm_subnet_id."
  type        = string
}

variable "allowed_cidrs" {
  type = list(string)
}

variable "phish_allowed_cidrs" {
  description = "CIDRs permitted to reach the phishing/landing surface (SAT only; ASM has no such surface). Leave null to inherit allowed_cidrs, which is the historical behaviour and keeps existing deployments planning clean. Set it whenever the simulation targets are not inside the admin allow-list -- with one shared list, locking the console to an office range also locks every target out of the landing pages, and the campaign sends and then records no interactions. \"0.0.0.0/0\" is the usual value for a live simulation."
  type        = list(string)
  default     = null

  validation {
    condition     = alltrue([for c in coalesce(var.phish_allowed_cidrs, []) : can(cidrhost(c, 0))])
    error_message = "All phish_allowed_cidrs entries must be valid CIDR blocks (e.g. \"0.0.0.0/0\")."
  }
}

variable "admin_username" {
  type = string
}

variable "ssh_public_key" {
  type = string
}

variable "db_log_min_duration_ms" {
  description = "Log Postgres statements slower than this many milliseconds. Flexible Server's default is -1 (log nothing), which makes the PostgreSQLLogs diagnostic setting useless for triage. Matches the AWS parameter group's log_min_duration_statement. Set -1 to disable."
  type        = number
  default     = 1000
}

variable "enable_db_delete_lock" {
  description = "Place a CanNotDelete management lock on the Flexible Server. Azure has no deletion_protection argument the way RDS does; this is the equivalent. It blocks deletion by ANYONE including terraform destroy, so leave it off for PoCs (a locked server makes destroy fail partway and leave a half-destroyed stack) and turn it on for production. Disable it in a separate apply before a planned teardown."
  type        = bool
  default     = false
}

variable "key_vault_name_random_suffix" {
  description = "Append a 6-character suffix, keyed on resource_group_name and location, to the derived Key Vault name. Set true on NEW deployments: Key Vault names are globally unique, so without it two stacks sharing a name_prefix (including any two callers on module defaults) collide, and destroying a stack or moving it to another resource group makes the next create fail with SoftDeletedVaultDoesNotExist for 30 days. Do NOT turn it on for an existing deployment -- it renames the vault, which destroys it; set key_vault_name to the current name instead. Ignored when key_vault_name is set."
  type        = bool
  default     = false
}

variable "enable_public_ip_delete_lock" {
  description = "Place a CanNotDelete management lock on the public IPs this module creates (the load-balancer frontend, and the Application Gateway frontend when enable_application_gateway = true). Azure has no undelete for a public IP -- a deleted address goes back to the pool and DNS has to be re-pointed at a new one. Same trade-off as enable_db_delete_lock: the lock blocks deletion by ANYONE including terraform destroy, so leave it off for PoCs and turn it on for production, disabling it in a separate apply before a planned teardown. Never applied to a caller-supplied public_ip_id or appgw_public_ip_id."
  type        = bool
  default     = false
}

variable "key_vault_name" {
  description = "Override the Key Vault name. Leave null to derive it from name_prefix. Key Vault names are globally unique AND the vault is created with purge_protection_enabled = true and a 30-day soft-delete window, which disk encryption sets require and which cannot be force-purged. So destroying a stack and re-creating it under the same name inside 30 days FAILS, with no way out but waiting or renaming. If you are iterating on a PoC, set a unique name per iteration (e.g. hbsatkv0731a). Max 24 chars, alphanumerics and hyphens."
  type        = string
  default     = null

  validation {
    condition     = var.key_vault_name == null || can(regex("^[a-zA-Z][a-zA-Z0-9-]{2,23}$", var.key_vault_name))
    error_message = "key_vault_name must be 3-24 characters, start with a letter, and contain only alphanumerics and hyphens."
  }
}

variable "key_vault_network_default_action" {
  description = "Default action for the Key Vault network ACL. 'Allow' preserves the pre-network-ACL behavior (public endpoint open, RBAC-gated); set 'Deny' once you've added the operator IP to key_vault_ip_rules and the Microsoft.KeyVault service endpoint on vm_subnet_id. AzureServices bypass is always on so the VMs' managed identities can read secrets either way."
  type        = string
  default     = "Allow"
}

variable "vm_subnet_is_lb_subnet" {
  description = "Set true when vm_subnet_id and lb_subnet_id name the SAME subnet — Azure permits one NSG per subnet, so the module then skips its dedicated VM NSG and lets the lb NSG filter the shared subnet. It is an explicit input rather than a comparison of the two IDs because the module branches on it with count/for_each, which must resolve at plan time; a caller that creates its subnets in the same apply passes IDs that are not known until apply, and comparing them would fail the plan. Default false (the subnets differ) matches the network/azure module and the documented common case."
  type        = bool
  default     = false
}

variable "associate_vm_subnet_nsg" {
  description = "Associate the module-managed NSG (allow-https-* rules built from allowed_cidrs) with vm_subnet_id. Only applies when vm_subnet_is_lb_subnet = false (when both point at the same subnet, the lb NSG already covers it). Set false if the subnet already has an NSG attached and your landing-zone tooling manages ingress; the NSG ID is still exported as vm_nsg_id for you to reference."
  type        = bool
  default     = true
}

variable "key_vault_ip_rules" {
  description = "IPv4 addresses or CIDRs allowed to reach the Key Vault data plane (typically the operator IP running terraform apply, or your bastion's egress NAT). Required only when default_action = Deny and you don't have Private Link configured."
  type        = list(string)
  default     = []
}

variable "environment" {
  type    = string
  default = "prod"
}

variable "name_prefix" {
  type    = string
  default = null
}

variable "vm_names" {
  description = "Exact names for the two application VMs, in zone order -- element 0 lands in zone 1, element 1 in zone 2. Leave null to derive them as <name_prefix>-vm-1 and -vm-2. Set this when a host-naming standard governs VM names (e.g. [\"examplephish-web-P-01\", \"examplephish-web-P-02\"]); name_prefix still governs every other resource. Renaming an existing VM REPLACES it, so on a live deployment change one element at a time and apply with -target, or accept that both nodes are rebuilt at once -- which on a two-node HA pair is a full outage."
  type        = list(string)
  default     = null

  validation {
    condition     = var.vm_names == null || length(coalesce(var.vm_names, [])) == 2
    error_message = "vm_names must contain exactly two names -- the HA tier runs exactly two application VMs."
  }

  validation {
    condition = alltrue([
      for n in coalesce(var.vm_names, []) :
      can(regex("^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}[a-zA-Z0-9_]$", n))
    ])
    error_message = "Each vm_names entry must be 2-64 characters of letters, digits, hyphens, underscores or periods, and may not begin or end with a hyphen or period -- Azure rejects the rest."
  }

  validation {
    condition     = var.vm_names == null || length(distinct(coalesce(var.vm_names, []))) == length(coalesce(var.vm_names, []))
    error_message = "vm_names entries must be distinct."
  }
}

variable "db_vm_name" {
  description = "Exact name for the self-managed Postgres VM when db_mode = \"vm\". Leave null to derive it as <name_prefix>-db-vm. Ignored in flexible_server and external modes, where there is no VM to name. Renaming replaces the VM, which on this tier means restoring the database."
  type        = string
  default     = null

  validation {
    condition     = var.db_vm_name == null || can(regex("^[a-zA-Z0-9][a-zA-Z0-9._-]{0,62}[a-zA-Z0-9_]$", var.db_vm_name))
    error_message = "db_vm_name must be 2-64 characters of letters, digits, hyphens, underscores or periods, and may not begin or end with a hyphen or period."
  }
}

variable "vm_size" {
  description = "Azure VM SKU for the HailBytes application node(s). Any Standard_* size with 2 or more vCPU is accepted; the default is the smallest general-compute shape, on the D family generation most likely to already have quota. THE DEFAULT IS Standard_D2s_v3 FOR ONE REASON: it is the size a subscription that has never asked for anything is most likely to be able to actually deploy. It draws standardDSv3Family, which Azure grants a non-zero default to on most subscriptions; standardDSv5Family is commonly 0 on a subscription that has never requested it, which is what failed the 2026-09-06 apply twelve minutes in, after the network, Key Vault and database were already built. Two vCPU because that is the smallest shape this stack runs on, so it fits inside the smallest regional grant -- size UP from measured load, rather than starting large and discovering the quota ceiling during an apply. It is not burstable, which B-series is: B-series banks CPU credits while idle and throttles to a fraction of a core once they are spent, so it suits a pilot and steady low load but not sustained campaign sending. THE ALLOWLIST WAS REMOVED ON PURPOSE. It was an enumerated list of nine Dsv5 rungs plus two B-series, and it blocked two real deployments: Standard_B4ms was rejected while it was the only family with quota in the target subscription, and every newer family (Dsv6, the as/ps AMD and ARM variants, the memory and compute-optimised lines) was rejected for having been released after the list was written. A hand-maintained list of SKUs goes stale faster than anyone updates it, and the failure mode is refusing a size the customer can actually get. QUOTA IS THE THING TO CHECK, NOT THE NAME, and no validation can see it: it is per-family and per-region. quickstart/preflight-azure.sh and the deployment bundles check the pool for whatever size is set, before anything is built. Confirm with: az vm list-usage --location <region> -o table. Size from measured load rather than from a rung -- see hailbytes-sat/docs/VM_SCALING.md."
  type        = string
  default     = "Standard_D2s_v3"

  validation {
    # Shape, not membership. The vCPU count is the first run of digits after
    # the family letters, which holds across every current Azure family:
    # D4s_v5 -> 4, B4ms -> 4, E8ds_v5 -> 8, D16as_v5 -> 16, D2plds_v6 -> 2,
    # DC2s_v3 -> 2, DS2_v2 -> 2. Verified against those and against malformed
    # input before this replaced the enumerated list.
    #
    # Known imprecision, and it is the safe direction: a constrained-core SKU
    # such as Standard_E8-2s_v5 reports 8 here when only 2 vCPU are licensed.
    # That passes a >= 2 gate, which is correct -- it just is not a vCPU count
    # to bill from.
    # try(), not `can(...) && tonumber(regex(...))`. Terraform's && does not
    # short-circuit inside a validation condition: it evaluates both operands,
    # so a malformed size ("d4s_v5") made the second regex() throw
    #   Call to function "regex" failed: pattern did not match any part of the
    #   given string
    # instead of failing the condition. The operator then got a function-call
    # error naming variables.tf and a line number, rather than the error_message
    # written for exactly this case, and tests/vm_size_default.tftest.hcl's
    # a_malformed_size_is_refused failed because expect_failures cannot match a
    # thrown error. try() yields false on the throw, which is the intended
    # meaning: unparseable is not >= 2.
    condition = try(
      tonumber(regex("^Standard_[A-Za-z]{1,5}([0-9]+)", var.vm_size)[0]) >= 2,
      false
    )
    error_message = "vm_size must be an Azure SKU name of the form Standard_<family><vCPUs>[suffix][_vN] with 2 or more vCPU -- for example Standard_D4s_v5, Standard_B4ms, Standard_E8ds_v5, Standard_D16as_v5. Single-vCPU sizes (Standard_B1s, Standard_A1_v2) are refused: the application node runs the web tier, the worker and the phishing server together, and one core cannot carry them. Any family is allowed -- what is NOT checked here is whether this subscription has quota for it, because that is per-family and per-region and no validation can see it. Run quickstart/preflight-azure.sh, or az vm list-usage --location <region> -o table."
  }
}

variable "data_disk_size_gb" {
  type    = number
  default = 256
}

variable "enable_customer_managed_key" {
  description = "Encrypt VM disks, the PostgreSQL Flexible Server, and the backup Storage Account with a customer-managed RSA-4096 key in this module's Key Vault, instead of platform-managed keys. WARNING — DESTRUCTIVE ON AN EXISTING DEPLOYMENT: Azure allows Flexible Server CMK to be configured only at server creation, so turning this on for a server that already exists REPLACES the database. Set it on day one or migrate via point-in-time restore to a new server. It also cannot be turned back off once on. Cannot be combined with postgres_geo_redundant_backup_enabled (Azure requires a second key vault and identity in the paired region). Azure Cache for Redis is NOT covered: CMK there is an Enterprise-tier-only feature, and Enterprise retires 2027-03-31."
  type        = bool
  default     = false
}

variable "db_sku_name" {
  description = "Flexible Server SKU (e.g. GP_Standard_D2ds_v5)."
  type        = string
  default     = "GP_Standard_D2ds_v5"
}

variable "db_storage_mb" {
  type    = number
  default = 131072
}

variable "db_version" {
  type    = string
  default = "16"
}

variable "db_backup_retention_days" {
  type    = number
  default = 14
}

variable "db_high_availability_mode" {
  description = "ZoneRedundant gives HA across availability zones; SameZone keeps the standby in the primary's zone (same cost, no zone-loss protection); Disabled has no standby."
  type        = string
  default     = "ZoneRedundant"
}

variable "accept_marketplace_terms" {
  type    = bool
  default = true
}

# TEST ONLY. See modules/ha-hot-hot/azure/variables.tf for the full rationale
# and the guard rails. Null by default; every real deployment leaves it null and
# is marketplace-billed. Setting it drops the marketplace `plan` block, so such a
# deployment is NOT metered and is unfit to sell from -- it exists so image-side
# fixes can be validated before publication.
variable "source_image_id" {
  description = "TEST ONLY. Azure Compute Gallery image version id to boot instead of the published marketplace image. Leave null for all real deployments."
  type        = string
  default     = null
}

variable "marketplace_sku_override" {
  description = "Override the marketplace SKU (plan name) if your subscription points at a non-default plan."
  type        = string
  default     = null
}

variable "marketplace_image_version" {
  description = "Marketplace image version. Pin to an explicit version for reproducible production deploys."
  type        = string
  default     = "latest"
}

# ----- Patching and migration safety -----

variable "db_mode" {
  description = "Database backend. 'flexible_server' (default) provisions Azure Database for PostgreSQL Flexible Server — recommended for production, and the only mode with zone-redundant failover and point-in-time restore. 'vm' provisions a third Linux VM with self-managed Postgres 16 for customers that must keep data plane on a VM. 'external' connects to a Postgres server the customer already operates: this module provisions no database at all, and the customer owns its availability, backups and patching."
  type        = string
  default     = "flexible_server"
  validation {
    # 'external' was rejected here while main.tf forwarded every external_db_*
    # variable to ha-hot-hot and outputs.tf documented db_is_customer_managed:
    # the wrapper forbade the one mode its own passthrough and outputs already
    # supported. ha-hot-hot has always accepted all three.
    condition     = contains(["flexible_server", "vm", "external"], var.db_mode)
    error_message = "db_mode must be one of: flexible_server, vm, external."
  }
}

variable "db_vm_size" {
  description = "VM SKU for the self-managed Postgres VM (db_mode = vm)."
  type        = string
  default     = "Standard_D2s_v5"
}

variable "db_vm_data_disk_size_gb" {
  description = "Size of the Premium_LRS disk backing /var/lib/postgresql on the self-managed Postgres VM."
  type        = number
  default     = 256
}

variable "create_backup_storage_account" {
  # false, matching the core module. The account is created with shared keys and
  # public network access both off and no private endpoint, and the azurerm
  # provider reads its queue service properties over the storage DATA PLANE --
  # so an apply from outside the vnet fails 403 KeyBasedAuthenticationNotPermitted
  # on refresh as well as create. See the core module's comment for the full
  # reasoning and for what has to be confirmed before this can go back to true.
  #
  # This wrapper kept `true` after the core was flipped to `false`, and because
  # wrappers forward their own value the core's safe default was overridden for
  # every caller of the product modules -- which are the public API. Keep the
  # two in step; the wrapper-forwarding CI gate now fails on a drifted default.
  description = "Provision a Storage Account + immutable container for pre-patch /api/instance/export bundles."
  type        = bool
  default     = false
}

variable "backup_storage_account_name" {
  description = "Name of an existing Storage Account to use. If null and create_backup_storage_account is true, the module names one."
  type        = string
  default     = null
}

variable "backup_storage_replication" {
  description = "Replication type for the backup storage account. GRS (geo-redundant, cross-region) is the default and the strongest option this account can take: account_kind is BlobStorage, which supports LRS, GRS and RAGRS only -- the zone-redundant tiers (ZRS, GZRS, RAGZRS) are a StorageV2/BlockBlobStorage feature and Azure rejects them here at apply time. For backup bundles cross-region beats zone-local anyway: GRS survives the loss of the whole region, ZRS only the loss of a zone."
  type        = string
  default     = "GRS"

  validation {
    condition     = contains(["LRS", "GRS", "RAGRS"], var.backup_storage_replication)
    error_message = "backup_storage_replication must be LRS, GRS or RAGRS. The backup account is account_kind = \"BlobStorage\" (blob-only, chosen so the azurerm provider makes no queue-service call over a data plane this account closes), and that kind does not offer the zone-redundant tiers -- Azure fails the apply with \"`account_replication_type` of `ZRS` isn't supported for Blob Storage accounts\" partway through, after other resources are already built."
  }
}

variable "backup_immutability_days" {
  description = "Days the immutable blob policy keeps backup objects pinned (unlocked mode so customers can extend later)."
  type        = number
  default     = 30
}

variable "backup_blob_soft_delete_days" {
  description = "Soft-delete window for blobs and containers."
  type        = number
  default     = 30
}

variable "backup_blob_noncurrent_expiration_days" {
  description = "Expire noncurrent blob versions after this many days."
  type        = number
  default     = 365
}

variable "enable_pre_patch_run_command" {
  description = "Install an Azure Run Command named RunPrePatchBackup on the first VM, for customers to fire from the Portal before a patch. Default false. NOTE: azurerm_virtual_machine_run_command EXECUTES on create -- so enabling it on a FIRST apply runs a backup against an empty instance and lets that run decide whether the deployment succeeds. Enable it in a later apply instead, where the one execution it triggers happens against a live instance and is worth having."
  type        = bool
  default     = false
}

variable "enable_application_gateway" {
  description = "Front the LB topology with an Azure Application Gateway. Required if you want WAF parity with the AWS ALB+WAF story; the existing Standard LB is L4-only and cannot host WAF rules."
  type        = bool
  default     = false
}

variable "public_ip_id" {
  description = "Resource ID of an existing Static, Standard-SKU public IP to use for the load balancer frontend. Leave null and the module creates one. Bring your own to reserve the address and register DNS before the first apply; its lifecycle stays yours, so it survives a destroy."
  type        = string
  default     = null
}

variable "key_vault_reader_principal_ids" {
  description = "Additional Entra object IDs (users, groups or service principals) to grant Key Vault Secrets User on the deployment's vault. Use when the apply runs as a service principal, so that a human can still read and rotate the database password and session keys."
  type        = list(string)
  default     = []
}

variable "lb_frontend_public" {
  # Kept so that a caller who sets it gets the explanation rather than an
  # "unsupported argument" error, and so the two HA wrappers keep the same
  # surface. SAT cannot use it: the phishing server shares the load-balancer
  # frontend and the App Gateway has no port-80 listener to take over.
  description = "Whether the load balancer frontend gets a public IP. Must stay true for SAT -- the phishing server shares this frontend (80 -> 80) and the App Gateway has only a 443 listener to the admin port, so an internal frontend would take the phishing landing pages off the internet. Setting false is refused at plan time. To bound public access to the admin console, use allowed_cidrs."
  type        = bool
  default     = true
}

variable "associate_appgw_subnet_nsg" {
  description = "Create an NSG for the Application Gateway subnet, bounding inbound 443 to allowed_cidrs, and associate it with appgw_subnet_id. Default true. Without it the gateway is open to the internet on 443 even though allowed_cidrs bounds every other ingress -- and because the gateway subnet has to be in allowed_cidrs to reach the backends, that is a complete bypass of the allow-list. The NSG also carries the inbound GatewayManager rule on TCP 65200-65535 that Application Gateway v2 requires. Set false if your own tooling manages that subnet's ingress."
  type        = bool
  default     = true
}

variable "appgw_public_ip_id" {
  description = "Resource ID of an existing Static, Standard-SKU public IP for the Application Gateway frontend. Leave null and the module creates one. Ignored unless enable_application_gateway = true. public_ip_id fronts the load balancer; when the gateway is enabled it is the front door, so this is the one DNS points at."
  type        = string
  default     = null
}

variable "appgw_subnet_id" {
  description = "Subnet for the Application Gateway. Required when enable_application_gateway = true. Must be /24 or larger, in the same vnet as the VMs."
  type        = string
  default     = null
}

variable "appgw_tls_pfx_base64" {
  description = "Base64-encoded PFX bundle for the App Gateway HTTPS listener. Required when enable_application_gateway = true."
  type        = string
  default     = null
  sensitive   = true
}

variable "appgw_tls_pfx_password" {
  description = "Password for the PFX bundle. Required when enable_application_gateway = true if the PFX is encrypted."
  type        = string
  default     = null
  sensitive   = true
}

variable "admin_public_url" {
  description = "Origin users reach the SAT console on, e.g. \"https://sat.example.com\" -- the App Gateway or load-balancer hostname, no path. The image builds SSO (Entra ID / Google) and SAML callback URLs from it; left null they fall back to the VM listen address (https://0.0.0.0:3333), which no identity provider can redirect to. Delivered in custom_data, which is in ignore_changes: setting it on a running deployment takes effect on each VM's next -replace (the rolling procedure in docs/AZURE_PATCHING_AND_MIGRATION.md), never as an in-place change. Requires a SAT image that reads HAILBYTES_SAT_ADMIN_PUBLIC_URL; older images ignore it."
  type        = string
  default     = null
  validation {
    condition     = var.admin_public_url == null || can(regex("^https?://[A-Za-z0-9.-]+(:[0-9]+)?/?$", var.admin_public_url))
    error_message = "admin_public_url must be a bare origin such as https://sat.example.com (scheme and host, optional port, no path)."
  }
}

variable "appgw_backend_host_header" {
  description = "Optional Host header App Gateway sends to the SAT backend pool. Leave null to use the backend's IP."
  type        = string
  default     = null
}

variable "waf_policy_id" {
  description = "Optional ID of an azurerm_web_application_firewall_policy to attach to the App Gateway. HailBytes does not bundle a managed ruleset; most enterprises bring their own."
  type        = string
  default     = null
}

variable "alert_email" {
  description = "Email subscribed to the patching tripwire action group. Pass null to skip."
  type        = string
  default     = null
}

variable "refresh_rollback_5xx_count_threshold" {
  description = "Backend 5xx response count over 5 minutes that trips the patching alarm on the Application Gateway. Tune for site traffic; the Azure metric is a count, not a rate."
  type        = number
  default     = 10
}

variable "schema_version_endpoint_path" {
  description = "Path on the SAT/ASM API that returns the running schema version."
  type        = string
  default     = "/api/instance/schema-version"
}

variable "enable_post_patch_run_command" {
  description = "Install an Azure Run Command document named RunPostPatchVerify on each VM, mirroring the AWS aws_ssm_document.post_patch_verify in the SAT/ASM aws-ha modules. Customers fire it from the Portal after a Run Command-driven image swap."
  type        = bool
  default     = true
}

# ----- Shared session store (Azure Cache for Redis) -----

variable "enable_managed_redis" {
  description = "Provision an Azure Cache for Redis. Not needed for HA or scaling: every node reads the same secrets from the module, and the HailBytes images do not connect to Redis today, so a cache adds cost and deploy time and changes nothing."
  type        = bool
  default     = false
}

variable "redis_sku_name" {
  description = "Redis SKU. Standard delivers a primary/replica pair across two zones; Premium adds persistence and explicit zone selection. Basic is single-node and NOT a valid HA option (validated)."
  type        = string
  default     = "Standard"
}

variable "redis_family" {
  description = "Redis SKU family. 'C' = Standard/Basic, 'P' = Premium. Must match redis_sku_name."
  type        = string
  default     = "C"
}

variable "redis_capacity" {
  description = "Redis capacity (size index). For SKU=Standard / family=C, valid values are 0 (250MB) through 6 (53GB). cache.t4g.small-equivalent is 1 (1GB)."
  type        = number
  default     = 1
}

variable "redis_endpoint_override" {
  description = "Host of an existing customer-managed Redis endpoint (Azure Cache, self-managed Redis Sentinel, etc.). Pair with enable_managed_redis = false."
  type        = string
  default     = null
}

variable "redis_endpoint_override_port" {
  description = "Port on the customer-managed Redis endpoint. 6380 (TLS) is the Azure default. Ignored unless redis_endpoint_override is set."
  type        = number
  default     = 6380
}

variable "redis_endpoint_override_tls" {
  description = "Whether the customer-managed Redis endpoint requires in-transit TLS. Ignored unless redis_endpoint_override is set."
  type        = bool
  default     = true
}


variable "db_secret_expiration_hours" {
  description = "Hours until the Key Vault DB-password secret expires. Set on every apply via `timeadd(timestamp(), ...)` and then ignored on subsequent applies so a stale value doesn't show drift. Default 8760 = one calendar year — long enough that ops don't need to rotate weekly, short enough that the secret never lives unrotated past a year without operator attention."
  type        = number
  default     = 8760
}


variable "postgres_geo_redundant_backup_enabled" {
  description = "Enable geo-redundant backup on the Postgres Flexible Server. Defaults to false; adds cross-region replication of backups for DR scenarios. CKV_AZURE_136."
  type        = bool
  default     = false
}

variable "tags" {
  type    = map(string)
  default = {}
}

variable "redis_private_dns_zone_id" {
  description = "Resource ID of an existing 'privatelink.redis.cache.windows.net' private DNS zone, linked to the vnet holding vm_subnet_id. Leave null and the module creates and links one. Supply a shared zone when several stacks live in the same resource group — private DNS zone names are unique per resource group, so two stacks that each create their own will collide."
  type        = string
  default     = null
}

variable "redis_private_endpoint_subnet_id" {
  description = "Subnet for the Azure Cache for Redis private endpoint. Defaults to vm_subnet_id, which is correct for the standard topology; override only if your landing zone requires private endpoints in a dedicated subnet."
  type        = string
  default     = null
}

variable "admin_port" {
  description = "Port the HailBytes admin server listens on. The load balancer's 443 frontend forwards here, the health probe targets it, and the post-patch verifier probes it over localhost. Leave null to derive it from `product`: 3333 for SAT, 443 for ASM."
  type        = number
  default     = null
}

variable "phish_port" {
  description = "Port the HailBytes phishing/tracking server listens on. The load balancer's 80 frontend forwards here. On SAT this is the landing-page and interaction-tracking surface, which is the product; on ASM it is unused. Leave null for the image default of 80."
  type        = number
  default     = null
}

variable "external_db_host" {
  description = "Hostname or private IP of a customer-operated PostgreSQL server. Required when db_mode = \"external\", ignored otherwise. Must be resolvable and reachable from vm_subnet_id."
  type        = string
  default     = null
}

variable "external_db_port" {
  description = "Port of the customer-operated PostgreSQL server."
  type        = number
  default     = 5432
}

variable "external_db_name" {
  description = "Database name on the customer-operated server. It must already exist; the module does not create it."
  type        = string
  default     = "hailbytes"
}

variable "external_db_username" {
  description = "Role the application connects as. It needs full DDL rights on external_db_name — the binary runs goose migrations at boot."
  type        = string
  default     = "hailbytes"
}

variable "external_db_password" {
  description = "Password for external_db_username. Required when db_mode = \"external\". Written to the deployment's Key Vault; supply it through a tfvars file or TF_VAR_ environment variable, never a literal in version control."
  type        = string
  default     = null
  sensitive   = true
}

variable "external_db_sslmode" {
  description = "libpq sslmode for the connection to the customer-operated server. 'require' is the minimum accepted; 'verify-full' is recommended."
  type        = string
  default     = "require"
}

variable "appgw_backend_protocol" {
  description = "Protocol for the App Gateway -> VM hop. \"Http\" terminates TLS at the gateway. \"Https\" gives end-to-end encryption but requires appgw_backend_root_cert_pem and appgw_backend_host_header — App Gateway v2 validates the backend certificate."
  type        = string
  default     = "Http"
}

variable "appgw_backend_port" {
  description = "Port App Gateway connects to on the VMs. 443 pairs with Https; 80 pairs with Http."
  type        = number
  default     = 80
}

variable "appgw_backend_root_cert_pem" {
  description = "PEM-encoded root certificate of the backend server certificate, uploaded as an App Gateway trusted root. Required when appgw_backend_protocol = \"Https\", unless shared_backend_certificate is on."
  type        = string
  default     = null
}

variable "shared_backend_certificate" {
  description = "Give every SAT VM one backend TLS certificate from the deployment's Key Vault, trusted by App Gateway, so a replaced VM stays trusted and the trust does not lapse after the image's 365-day self-signed certificate expires. Requires a SAT image whose bootstrap reads backend_cert_secret_name; an older image keeps its own certificate and the gateway rejects it. appgw_backend_root_cert_pem stays trusted alongside, so existing VMs stay reachable until replaced."
  type        = bool
  default     = false
}

variable "enable_diagnostics" {
  description = "Send load-balancer, database, cache and Application Gateway diagnostics to a Log Analytics workspace. Log Analytics ingestion is billed per GB by Azure."
  type        = bool
  default     = true
}

variable "log_analytics_workspace_id" {
  description = "Resource ID of an existing Log Analytics workspace. Leave null and the module creates one; supply your landing zone's central workspace if you have one."
  type        = string
  default     = null
}

variable "diagnostics_retention_days" {
  description = "Retention for the module-created Log Analytics workspace. Ignored when log_analytics_workspace_id is supplied."
  type        = number
  default     = 30
}

variable "enable_management_access" {
  description = "Install AADSSHLoginForLinux on each app VM for Entra-authenticated, RBAC-gated SSH via `az ssh vm` with no public IP. Operators still need the Virtual Machine Administrator Login or User Login role assigned."
  type        = bool
  default     = false
}

variable "health_check_path" {
  description = "Override the load-balancer health probe path. Leave null to use the product default: /api/health for SAT, /api/ready for ASM. Both are unauthenticated and return non-200 when the database is unreachable."
  type        = string
  default     = null
}

variable "admin_trusted_proxies" {
  description = "Addresses or CIDR ranges of the proxies in front of the SAT admin console. Sent in the boot payload as HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES, so the console takes a client address from X-Forwarded-For only for a request whose TCP peer is in this list. That address is what IP allowlists on API tokens and SCIM are checked against. Ignored when product is \"asm\"; left out of the payload when empty. Admin traffic reaches the console through one of two public entry points. The Standard Load Balancer is layer 4: it keeps the client address and adds no X-Forwarded-For, so that path needs no entry here. The Application Gateway (enable_application_gateway = true, with DNS pointing at it) is layer 7: it adds X-Forwarded-For and its instances take addresses from appgw_subnet_id. With the gateway enabled, list the CIDR range of appgw_subnet_id. The VMs ignore custom_data changes (ignore_changes), so the value reaches an existing VM only when that VM is replaced, by the rolling procedure in docs/AZURE_PATCHING_AND_MIGRATION.md. Requires a SAT image release that reads HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES; older images ignore it."
  type        = list(string)
  default     = []
  validation {
    condition     = alltrue([for p in var.admin_trusted_proxies : can(cidrhost(p, 0)) || can(cidrhost("${p}/${length(regexall(":", p)) > 0 ? 128 : 32}", 0))])
    error_message = "Every admin_trusted_proxies entry must be an IP address or a CIDR range, for example \"10.0.5.4\" or \"10.0.0.0/16\"."
  }
}
