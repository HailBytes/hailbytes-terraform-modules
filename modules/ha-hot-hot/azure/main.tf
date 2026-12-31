locals {

  # Load-balancer health probe path, per product.
  #
  # This was hardcoded to "/health", which matches NO route in either product:
  # SAT serves /api/health (controllers/api/server.go) and ASM serves
  # /api/ready (api/views/instance.py). A probe against a 404 never marks a
  # backend healthy, so an HA deployment comes up with an empty pool and the
  # load balancer serves 503 to every request.
  #
  # Both endpoints are unauthenticated, cheap and DB-touching, and both return
  # a non-200 when the database is unreachable, so a node that cannot serve is
  # drained rather than left in rotation.
  health_check_path = var.health_check_path != null ? var.health_check_path : (
    var.product == "sat" ? "/api/health" : "/api/ready"
  )
  # ----- Application ports -----
  #
  # Derived from var.product rather than taken as a literal default so the
  # mapping lives in exactly one place across all tiers:
  #
  #   SAT  admin UI on 3333 (config.json `listen_url`), phishing/landing on 80.
  #   ASM  Django on :8000 behind a proxy container publishing 443, so its admin
  #        surface IS 443, and it has no phishing surface.
  #
  # The wrapper defaults were the bug: asm-*-ha inherited SAT's 3333, so the
  # load balancer probed and forwarded to a port nothing on an ASM node binds.
  # The pool never went healthy and the frontend served nothing, which reads as
  # an application fault rather than a configuration one.
  admin_port = coalesce(var.admin_port, var.product == "sat" ? 3333 : 443)
  phish_port = coalesce(var.phish_port, 80)

  # Who may reach the phishing/landing surface, as opposed to the admin UI.
  #
  # These were one list. That is wrong for SAT specifically: the admin allow-list
  # is an office or VPN range, and the landing pages have to be reachable by the
  # simulation targets, who are by definition somewhere else. Sharing the list
  # means a deployment locked down correctly for the console silently serves
  # nothing to the targets -- the campaign sends, and records no interactions,
  # which reads as a product fault rather than a firewall one.
  #
  # Null inherits allowed_cidrs, so an existing deployment plans clean.
  phish_cidrs = var.phish_allowed_cidrs != null ? var.phish_allowed_cidrs : var.allowed_cidrs

  name_prefix = coalesce(var.name_prefix, "hailbytes-${var.product}-${var.environment}")

  # name_prefix with anything outside letters, digits and hyphens replaced by a
  # hyphen, for the resources Azure refuses an underscore or period in. A name
  # that already deploys contains none, so it comes through unchanged and
  # nothing is renamed.
  dns_safe_prefix = replace(local.name_prefix, "/[^0-9A-Za-z-]/", "-")

  # ----- Key Vault name -----
  #
  # A Key Vault name is GLOBALLY unique across Azure, the vault below is created
  # with purge_protection_enabled = true (the disk encryption set requires it),
  # and deleting one reserves the name for 30 days with no force-purge. So the
  # derived name has to be unique per DEPLOYMENT. It was unique per name_prefix,
  # which is not the same thing and broke two ways:
  #
  #   1. Two customers on module defaults derive the same name -- name_prefix
  #      falls back to "hailbytes-<product>-<environment>", so every default SAT
  #      prod apply in the world asks Azure for "hailbytessatprodkv". The first
  #      one takes it; the rest fail.
  #   2. The obvious reaction to "resource group already exists" -- change
  #      resource_group_name and re-run -- plans a destroy of the old group,
  #      Key Vault included, and a create of a vault with THE SAME NAME. The
  #      create then fails on a name the destroy just spent:
  #
  #        400 SoftDeletedVaultDoesNotExist: A soft deleted vault with the given
  #        name does not exist.
  #
  #      The message is about recovery, so it reads as soft-delete or RBAC. It
  #      is neither -- the name was spent by the previous apply of this same
  #      configuration. Hit on a customer deployment on 2026-09-09.
  #
  # key_vault_name_random_suffix keys a 6-character suffix on the resource group
  # and location, so a new group always draws a new name and no two deployments
  # collide. It is opt-in, not a new default, because turning it on RENAMES the
  # vault -- and a renamed Key Vault is a destroyed one, taking the database
  # password, the session keys and the disk encryption key with it, then
  # reserving the old name for 30 days so the ref cannot simply be rolled back.
  # New deployments should set it true; an existing one should instead set
  # key_vault_name to the name it already holds, which pins that name explicitly
  # rather than leaving it an accident of name_prefix. Both quickstart Azure HA
  # roots set it.
  key_vault_base_name = substr(replace("${local.name_prefix}kv", "/[^0-9A-Za-z]/", ""), 0, var.key_vault_name_random_suffix ? 17 : 24)
  key_vault_derived_name = (
    length(random_string.kv_suffix) > 0
    ? "${local.key_vault_base_name}-${random_string.kv_suffix[0].result}"
    : local.key_vault_base_name
  )

  # Whether vm_subnet_id is a subnet of its own, and so needs its own NSG.
  # Driven by an explicit input, never by comparing the two subnet ID strings:
  # the five resources below branch on this with count/for_each, which Terraform
  # must resolve during plan, and a caller that builds its subnets in the same
  # apply hands us two values that are not known until apply. See
  # var.vm_subnet_is_lb_subnet.
  separate_vm_subnet = !var.vm_subnet_is_lb_subnet

  # VM names. name_prefix governs every other resource, but the VMs themselves
  # are what a customer's host-naming policy actually constrains -- an operator
  # looking at a portal blade or a CMDB entry expects the name their standard
  # produces, not ours. `<prefix>-vm-1` satisfies nobody's convention, and it
  # cannot be coerced into one through name_prefix alone because the `-vm-N`
  # suffix is ours and the index is 1-based and unpadded.
  #
  # vm_names overrides them outright, in zone order: element 0 lands in zone 1,
  # element 1 in zone 2. Null keeps the derived names.
  vm_names = var.vm_names != null ? var.vm_names : [
    for i in range(local.vm_count) : "${local.name_prefix}-vm-${i + 1}"
  ]
  db_vm_name = coalesce(var.db_vm_name, "${local.name_prefix}-db-vm")

  # Listing slugs from the published Azure Marketplace offers:
  #   ASM: lcmcon1687976613543.hardened_ubuntu_with_rengine
  #   SAT: lcmcon1687976613543.gophish-phishing-simulator
  # Verify the SKU (plan name) for your subscription with:
  #   az vm image list --publisher lcmcon1687976613543 --offer <offer> --all -o table
  marketplace_plans = {
    asm = {
      publisher = "lcmcon1687976613543"
      offer     = "hardened_ubuntu_with_rengine"
      sku       = coalesce(var.marketplace_sku_override, "standard-v2")
      version   = var.marketplace_image_version
    }
    sat = {
      publisher = "lcmcon1687976613543"
      offer     = "gophish-phishing-simulator"
      sku       = coalesce(var.marketplace_sku_override, "standard-v2")
      version   = var.marketplace_image_version
    }
  }

  plan = local.marketplace_plans[var.product]

  # The shared backend certificate's CN, which App Gateway matches against the
  # backend host. hailbytes-sat-admin is what the image's own certificate uses.
  backend_cert_cn = coalesce(var.appgw_backend_host_header, "hailbytes-sat-admin")

  # Trusted roots for an Https backend hop: the certificate pinned off a VM,
  # the shared one, or both while the VMs move from one to the other.
  appgw_trusted_roots = var.appgw_backend_protocol != "Https" ? {} : merge(
    var.appgw_backend_root_cert_pem != null ? { "backend-root" = var.appgw_backend_root_cert_pem } : {},
    var.shared_backend_certificate ? { "backend-shared" = azurerm_key_vault_certificate.backend[0].certificate_data_base64 } : {},
  )

  common_tags = merge(
    {
      product     = "hailbytes-${var.product}"
      environment = var.environment
      managed-by  = "terraform"
      module      = "hailbytes-terraform-modules/ha-hot-hot/azure"
    },
    var.tags,
  )

  # What to tell an operator who has one reserved address and two frontends that
  # both want it. Product-aware, and that is load-bearing rather than cosmetic:
  # on SAT the gateway carries one listener on 443 for the admin console and has
  # NO port-80 path, while the load balancer carries 443 -> admin_port AND
  # 80 -> phish_port on a single frontend. So the load balancer does not become
  # an internal hop when the gateway comes up, and freeing its address for the
  # gateway takes the phishing landing pages off the internet. Reading it as a
  # hop is what caused an outage; see quickstart/azure-ha-byoip/README.md.
  appgw_address_clash_advice = (
    var.product == "sat" ?
    join("", [
      "RESERVE A SECOND ADDRESS. On SAT the two frontends are not ",
      "interchangeable and the load balancer's cannot be freed up: the gateway ",
      "carries one listener on 443 to the admin console and has NO port-80 ",
      "path, while the load balancer carries both 443 -> admin_port and ",
      "80 -> phish_port on a single frontend. Hand its address to the gateway ",
      "and the phishing landing pages leave the internet with it. SAT needs two ",
      "reserved addresses and two hostnames: one on the gateway for the console ",
      "(bounded by allowed_cidrs), one on the load balancer for the landing ",
      "pages (bounded by phish_allowed_cidrs). See ",
      "quickstart/azure-ha-byoip/README.md."
    ]) :
    join("", [
      "On ASM the load balancer carries only the admin port, so either route ",
      "works. Reserve a second address for the gateway (no downtime, one more ",
      "reservation); or move this one to the gateway, which takes TWO applies ",
      "because the address must be released before it can be re-attached and ",
      "Terraform cannot order that itself: first apply with public_ip_id = null ",
      "and enable_application_gateway = false, then apply with ",
      "appgw_public_ip_id set to the reserved id and the gateway enabled. The ",
      "console is unreachable on the hostname in between. Setting ",
      "lb_frontend_public = false in the second apply is tidier still: the load ",
      "balancer then needs no public address at all."
    ])
  )

  vm_count = 2
  vm_zones = ["1", "2"]

  # An internal load-balancer frontend only makes sense behind the App Gateway,
  # since otherwise nothing is publicly reachable at all. Both inputs are plain
  # variables, so this resolves during plan and is safe to branch count on.
  lb_frontend_public = var.lb_frontend_public || !local.enable_application_gateway
  create_lb_pip      = local.lb_frontend_public && var.public_ip_id == null

  # one() rather than [0] so these stay null when no public IP exists, instead
  # of failing on an empty-list index in a branch that was not taken.
  lb_public_ip_id = var.public_ip_id != null ? var.public_ip_id : one(azurerm_public_ip.lb[*].id)
  lb_public_ip_address = (
    var.public_ip_id != null
    ? one(data.azurerm_public_ip.supplied[*].ip_address)
    : one(azurerm_public_ip.lb[*].ip_address)
  )

  use_flexible_server = var.db_mode == "flexible_server"
  use_vm_db           = var.db_mode == "vm"
  use_external_db     = var.db_mode == "external"

  db_host = local.use_flexible_server ? one(azurerm_postgresql_flexible_server.main[*].fqdn) : (
    local.use_vm_db ? one(azurerm_linux_virtual_machine.db_vm[*].private_ip_address) : var.external_db_host
  )
  db_port = local.use_external_db ? var.external_db_port : 5432
  db_name = local.use_external_db ? var.external_db_name : "hailbytes"
  db_user = local.use_external_db ? var.external_db_username : "hailbytes"

  # In external mode the customer owns the server, so the password is theirs
  # rather than one we generate. It still lands in this module's Key Vault
  # under the same secret name, so the marketplace image's bootstrap path is
  # byte-identical across all three modes.
  db_password = local.use_external_db ? var.external_db_password : random_password.db.result

  create_backup_storage       = var.create_backup_storage_account
  backup_storage_account_name = local.create_backup_storage ? azurerm_storage_account.backup[0].name : var.backup_storage_account_name
  backup_container_name       = "hailbytes-${var.product}-bundles"

  enable_application_gateway = var.enable_application_gateway

  # Only when there is a gateway AND a subnet to attach to. appgw_subnet_id is
  # null whenever the gateway is off, and a caller can opt out entirely when
  # their landing zone owns subnet ingress.
  manage_appgw_nsg = local.enable_application_gateway && var.associate_appgw_subnet_nsg && var.appgw_subnet_id != null
  # Customer-supplied gateway IP wins, same as the LB frontend above. Both are
  # behind counts, so index rather than attribute-access them.
  appgw_public_ip_id = (
    local.enable_application_gateway
    ? (var.appgw_public_ip_id != null ? var.appgw_public_ip_id : azurerm_public_ip.appgw[0].id)
    : null
  )
  appgw_endpoint = local.enable_application_gateway ? (
    var.appgw_public_ip_id != null
    ? data.azurerm_public_ip.appgw_supplied[0].ip_address
    : azurerm_public_ip.appgw[0].ip_address
  ) : local.lb_public_ip_address

  # Shared session store: required by HA SAT/ASM. Without a shared
  # Redis, both VMs fall back to in-memory sessions and the LB
  # cookie-reshuffle becomes user-visible. Default provisions an
  # Azure Cache for Redis; customers with an existing cache supply
  # var.redis_endpoint_override and set enable_managed_redis = false.
  provision_managed_redis = var.enable_managed_redis && var.redis_endpoint_override == null
  effective_redis_host    = local.provision_managed_redis ? one(azurerm_redis_cache.main[*].hostname) : var.redis_endpoint_override
  effective_redis_port    = local.provision_managed_redis ? 6380 : var.redis_endpoint_override_port

  # Azure Cache for Redis always requires an access key (or Entra auth); unlike
  # ElastiCache there is no "no-auth inside the VNet" mode. The key is written
  # to the same Key Vault as the DB password and the VMs fetch it by name.
  redis_secret_name = "hailbytes-redis-access-key"

  # Private Link for the cache. public_network_access_enabled = false means the
  # cache has no reachable endpoint at all without one, and VNet injection is a
  # Premium-tier feature, so Private Link is the only option that works on the
  # default Standard SKU. Callers composing this module with network/azure can
  # pass a shared zone; standalone deployments get one created here.
  create_redis_dns_zone   = local.provision_managed_redis && var.redis_private_dns_zone_id == null
  effective_redis_zone_id = local.provision_managed_redis ? (local.create_redis_dns_zone ? azurerm_private_dns_zone.redis[0].id : var.redis_private_dns_zone_id) : null

  effective_workspace_id = var.enable_diagnostics ? coalesce(var.log_analytics_workspace_id, one(azurerm_log_analytics_workspace.main[*].id)) : null

  # The vnet that owns vm_subnet_id, needed to link the private DNS zone.
  vm_vnet_id = regex("^(/subscriptions/[^/]+/resourceGroups/[^/]+/providers/Microsoft\\.Network/virtualNetworks/[^/]+)/subnets/", var.vm_subnet_id)[0]
}

resource "azurerm_marketplace_agreement" "hailbytes" {
  count = var.accept_marketplace_terms ? 1 : 0

  publisher = local.plan.publisher
  offer     = local.plan.offer
  plan      = local.plan.sku
}

# ----- Key Vault for DB creds -----

data "azurerm_client_config" "current" {}

# Only when the name is actually derived: an explicit key_vault_name is the
# caller pinning a name they already hold, and a suffix has no business
# rewriting it.
#
# keepers, not a bare random_string. Without them the value is drawn once and
# never redrawn, so a deployment that moves resource group would carry the old
# group's vault name into the new one -- which is failure (2) above, the one a
# random suffix is supposed to prevent. Changing resource_group_name or location
# is a full teardown and rebuild either way, so there is never a live vault
# whose name is worth keeping across that change.
resource "random_string" "kv_suffix" {
  count   = var.key_vault_name == null && var.key_vault_name_random_suffix ? 1 : 0
  length  = 6
  special = false
  upper   = false
  numeric = true

  keepers = {
    resource_group = var.resource_group_name
    location       = var.location
  }
}

resource "azurerm_key_vault" "main" {
  name                       = coalesce(var.key_vault_name, local.key_vault_derived_name)
  resource_group_name        = var.resource_group_name
  location                   = var.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  purge_protection_enabled   = true
  soft_delete_retention_days = 30
  rbac_authorization_enabled = true
  tags                       = local.common_tags

  network_acls {
    # default_action is wired through var.key_vault_network_default_action so
    # customers can opt into "Deny" once they've added the operator IP to
    # key_vault_ip_rules and a Microsoft.KeyVault service endpoint on
    # vm_subnet_id. Defaulting to "Allow" preserves pre-ACL behavior;
    # data-plane access is still gated by RBAC and the AzureServices bypass.
    default_action             = var.key_vault_network_default_action #tfsec:ignore:azure-keyvault-specify-network-acl
    bypass                     = "AzureServices"
    ip_rules                   = var.key_vault_ip_rules
    virtual_network_subnet_ids = [var.vm_subnet_id]
  }
}

# Validation for db_mode = "external". A lifecycle precondition on a
# null_resource-free anchor: random_password always exists, so this fires on
# every plan regardless of which db_mode is selected.
resource "random_password" "db" {
  lifecycle {
    precondition {
      condition     = var.db_mode != "external" || (var.external_db_host != null && var.external_db_password != null)
      error_message = "db_mode = \"external\" requires both external_db_host and external_db_password."
    }
    precondition {
      condition     = var.db_mode == "external" || (var.external_db_host == null && var.external_db_password == null)
      error_message = "external_db_host / external_db_password are only used when db_mode = \"external\"; unset them or switch db_mode."
    }
    # db_delegated_subnet_id and private_dns_zone_id are consumed ONLY by
    # azurerm_postgresql_flexible_server.main, which is count = 0 outside
    # flexible_server mode. They used to be required variables regardless, so
    # choosing "vm" or "external" still made the operator create a
    # Postgres-delegated subnet and a private DNS zone that nothing would ever
    # reference, and hold the permissions to do it. Now optional, and required
    # only where they are actually read.
    precondition {
      condition     = var.db_mode != "flexible_server" || (var.db_delegated_subnet_id != null && var.private_dns_zone_id != null)
      error_message = "db_mode = \"flexible_server\" requires both db_delegated_subnet_id and private_dns_zone_id: the server is VNet-injected, so it needs a delegated subnet and a linked private DNS zone."
    }
  }

  length           = 32
  special          = true
  override_special = "!@#$%^&*()-_=+"
}

resource "azurerm_role_assignment" "kv_secret_writer" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

# ----- Shared backend TLS certificate (opt-in) -----
#
# The image makes its own self-signed certificate at first boot (CN
# hailbytes-sat-admin, 365 days). App Gateway v2 pins a self-signed backend by
# uploading the certificate itself as a trusted root, so with one certificate
# per VM it can trust only the one it was given: a replaced VM is untrusted
# (502 on 2026-10-13), and the trust lapses when that certificate expires.
#
# One certificate in Key Vault fixes all three: every VM, and every
# replacement, fetches the same one at boot, and the gateway trusts it. Key
# Vault generates the key, so it never enters Terraform state. The VMs read it
# through the certificate's backing secret, which the shared VM identity can
# already read (Key Vault Secrets User).
#
# It does NOT auto-renew. A renewal re-keys in Key Vault, the gateway's trusted
# root comes from this apply, and the VMs re-read the certificate only when
# they restart, so an unattended renewal would split them. Expiry emails the
# vault's certificate contacts instead; rotate by replacing this resource,
# trusting old and new together while the VMs roll.
resource "azurerm_role_assignment" "kv_certificates_officer" {
  count                = var.shared_backend_certificate ? 1 : 0
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Certificates Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_key_vault_certificate" "backend" {
  count        = var.shared_backend_certificate ? 1 : 0
  name         = "hailbytes-backend-tls"
  key_vault_id = azurerm_key_vault.main.id
  tags         = local.common_tags

  certificate_policy {
    issuer_parameters {
      name = "Self"
    }

    key_properties {
      exportable = true # the VMs install the private key
      key_type   = "RSA"
      key_size   = 2048
      reuse_key  = true
    }

    # PEM, so the VM splits key and certificate with openssl and no password.
    secret_properties {
      content_type = "application/x-pem-file"
    }

    x509_certificate_properties {
      # Must equal the gateway's backend host: App Gateway v2 matches the CN.
      subject            = "CN=${local.backend_cert_cn}"
      validity_in_months = 60
      key_usage          = ["digitalSignature", "keyEncipherment"]
      extended_key_usage = ["1.3.6.1.5.5.7.3.1"] # serverAuth

      subject_alternative_names {
        dns_names = [local.backend_cert_cn]
      }
    }

    lifetime_action {
      action {
        action_type = "EmailContacts"
      }
      trigger {
        days_before_expiry = 60
      }
    }
  }

  depends_on = [azurerm_role_assignment.kv_certificates_officer]
}

# When the apply runs as a service principal, kv_secret_writer above grants the
# vault to that principal and to nobody else. Named humans or groups get read
# access here so a credential is reachable during an incident without borrowing
# the deployment identity. Secrets User, not Officer: read, not rewrite.
resource "azurerm_role_assignment" "kv_secret_readers" {
  for_each             = toset(var.key_vault_reader_principal_ids)
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = each.value
}

# ----- Shared session keys (hailbytes-sat#907) -----
#
# Gorilla securecookie derives its hash and encryption keys per process. Two
# nodes therefore mint different keys, and a cookie minted by node A is not
# stale on node B -- it is UNDECRYPTABLE. Every de-pin becomes an unrecoverable
# logout, which is why sticky sessions cannot paper over this.
#
# One key pair per deployment, shared by both nodes, makes the default cookie
# store work across the pair with no Redis and no server-side session store:
# the session payload is a handful of scalars and travels in the cookie.
#
# random_id is stable across applies unless `keepers` changes, which matters --
# regenerating these would invalidate every live session on every apply.
resource "random_id" "session_hash_key" {
  byte_length = 32
}

resource "random_id" "session_enc_key" {
  byte_length = 32 # AES-256
}

# The initial admin password, shared by every node (hailbytes-sat#908).
#
# bootstrap.sh derives this with `openssl rand -hex 12` per VM, and models.Setup
# re-seeds it on EVERY boot while PasswordChangeRequired is still set -- which is
# deliberate on a single VM, so an operator who lost the password from the logs
# can reboot and get a fresh one. On a hot-hot pair that same behaviour means
# each node writes a DIFFERENT password to the shared database and whichever
# booted last decides which one works; a reboot re-decides it.
#
# Rather than suppress the re-seed, give both nodes the SAME value: the re-seed
# then converges instead of fighting, and the single-VM recovery property is
# untouched.
resource "random_password" "admin_initial" {
  length  = 24
  special = false # keeps the value safe in an EnvironmentFile and a shell DSN
}

resource "azurerm_key_vault_secret" "admin_initial_password" {
  name         = "hailbytes-admin-initial-password"
  value        = random_password.admin_initial.result
  key_vault_id = azurerm_key_vault.main.id

  content_type    = "application/x-hailbytes-initial-admin-password"
  expiration_date = timeadd(timestamp(), "${var.db_secret_expiration_hours}h")

  lifecycle {
    ignore_changes = [expiration_date]
  }

  depends_on = [azurerm_role_assignment.kv_secret_writer]
}

resource "azurerm_key_vault_secret" "session_keys" {
  name         = "hailbytes-session-keys"
  value        = "${random_id.session_hash_key.hex}:${random_id.session_enc_key.hex}"
  key_vault_id = azurerm_key_vault.main.id

  # Same checkov obligations as the DB secret: CKV_AZURE_114 (secret semantics)
  # and CKV_AZURE_41 (rotation deadline). Reuses db_secret_expiration_hours
  # rather than adding a second knob -- both secrets share one lifecycle, since
  # a new apply regenerates neither unless explicitly tainted.
  content_type    = "application/x-hailbytes-session-keys"
  expiration_date = timeadd(timestamp(), "${var.db_secret_expiration_hours}h")

  # Same reason as the DB secret: timestamp() would otherwise produce a
  # perpetual diff and a new secret version on every apply.
  lifecycle {
    ignore_changes = [expiration_date]
  }

  depends_on = [azurerm_role_assignment.kv_secret_writer]
}

# ASM cluster key: one random value every ASM node in this deployment reads,
# from which the image derives the keys that must be identical across nodes
# sharing one database -- ASM_ENCRYPTION_KEY (Fernet, for the credentials
# EncryptedCharField stores), the Django SECRET_KEY (session and token
# signing), and Hatchet's shared secrets. Per-node random keys made each node
# unable to read what the other wrote (hailbytes-asm#1734).
#
# ASM only. SAT gets its shared keys from the session-keys secret above, and
# its payload is left byte-identical so no SAT deployment sees a diff. Stable
# across applies: regenerating it would orphan every encrypted credential.
resource "random_id" "asm_cluster_key" {
  count       = var.product == "asm" ? 1 : 0
  byte_length = 64
}

resource "azurerm_key_vault_secret" "asm_cluster_key" {
  count        = var.product == "asm" ? 1 : 0
  name         = "hailbytes-asm-cluster-key"
  value        = random_id.asm_cluster_key[0].hex
  key_vault_id = azurerm_key_vault.main.id

  content_type    = "application/x-hailbytes-asm-cluster-key"
  expiration_date = timeadd(timestamp(), "${var.db_secret_expiration_hours}h")

  lifecycle {
    ignore_changes = [expiration_date]
  }

  depends_on = [azurerm_role_assignment.kv_secret_writer]
}

resource "azurerm_key_vault_secret" "db" {
  name         = "hailbytes-db-password"
  value        = local.db_password
  key_vault_id = azurerm_key_vault.main.id
  # Content type satisfies CKV_AZURE_114 (identify secret semantics for
  # rotation tooling) and expiration_date satisfies CKV_AZURE_41 (every
  # secret has a rotation deadline). The expiration is intentionally
  # advisory — the password is regenerated by the module when a new
  # apply runs random_password.db; expiration is informational for KV
  # secret-rotation alerting.
  content_type    = "application/x-postgresql-password"
  expiration_date = timeadd(timestamp(), "${var.db_secret_expiration_hours}h")

  lifecycle {
    ignore_changes = [expiration_date]
  }

  depends_on = [azurerm_role_assignment.kv_secret_writer]
}

# ----- Disk encryption set (optional CMK) -----
#
# Mirrors the single-vm tier's enable_customer_managed_key option, but keys
# live in this module's own Key Vault (purge protection is already on, as
# disk encryption sets require).

resource "azurerm_role_assignment" "kv_crypto_officer" {
  count = var.enable_customer_managed_key ? 1 : 0

  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Crypto Officer"
  principal_id         = data.azurerm_client_config.current.object_id
}

resource "azurerm_key_vault_key" "disk" {
  count = var.enable_customer_managed_key ? 1 : 0

  name         = "${local.dns_safe_prefix}-disk-key"
  key_vault_id = azurerm_key_vault.main.id
  key_type     = "RSA"
  key_size     = 4096
  key_opts     = ["decrypt", "encrypt", "sign", "unwrapKey", "verify", "wrapKey"]

  depends_on = [azurerm_role_assignment.kv_crypto_officer]
}

resource "azurerm_disk_encryption_set" "vm" {
  count = var.enable_customer_managed_key ? 1 : 0

  name                = "${local.name_prefix}-des"
  resource_group_name = var.resource_group_name
  location            = var.location
  key_vault_key_id    = azurerm_key_vault_key.disk[0].id
  tags                = local.common_tags

  identity {
    type = "SystemAssigned"
  }
}

resource "azurerm_role_assignment" "des_kv_crypto_user" {
  count = var.enable_customer_managed_key ? 1 : 0

  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Crypto Service Encryption User"
  principal_id         = azurerm_disk_encryption_set.vm[0].identity[0].principal_id
}

# CMK for the managed services — Flexible Server and the backup Storage Account
# (gap B6). Both require a *user-assigned* managed identity; neither accepts a
# system-assigned one, which is why the disk encryption set above cannot be
# reused. Microsoft's Flexible Server requirement is explicit: "Grant the Azure
# Database for PostgreSQL flexible server's user assigned managed identity
# access to the key", with the RBAC path being the Key Vault Crypto Service
# Encryption User role.
#
# The same RSA-4096 key backs disks, database and backups. One CMK per
# deployment is the normal shape — the point of CMK is that the customer can
# revoke access to their data, and one key does that for all three at once.
#
# https://learn.microsoft.com/en-us/azure/postgresql/security/security-data-encryption
resource "azurerm_user_assigned_identity" "cmk" {
  count = var.enable_customer_managed_key ? 1 : 0

  name                = "${local.name_prefix}-cmk-id"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

resource "azurerm_role_assignment" "cmk_kv_crypto_user" {
  count = var.enable_customer_managed_key ? 1 : 0

  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Crypto Service Encryption User"
  principal_id         = azurerm_user_assigned_identity.cmk[0].principal_id
}

# ----- NSG -----

resource "azurerm_network_security_group" "lb" {
  name                = "${local.name_prefix}-lb-nsg"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

# 0.0.0.0/0 in allowed_cidrs opens the admin listener to the whole internet.
# This tier has no allow_internet_ingress gate (single-vm does), so the entry
# is applied as given. Filtering it here would strip the only ingress of an
# existing wide-open deployment on its next apply, so this check warns and
# never blocks. See SECURITY-DEFAULTS.md and issue #68.
check "admin_console_not_internet_open" {
  assert {
    condition     = !contains(var.allowed_cidrs, "0.0.0.0/0")
    error_message = "allowed_cidrs contains \"0.0.0.0/0\", so the admin console is reachable from the whole internet. This tier has no allow_internet_ingress gate and applies the entry as given. If that is intended, ignore this warning. Otherwise replace it with your own range, for example [\"203.0.113.10/32\"]."
  }
}

resource "azurerm_network_security_rule" "lb_https_in" {
  for_each = { for i, c in var.allowed_cidrs : tostring(i) => c }

  name                        = "allow-https-${each.key}"
  priority                    = 100 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.lb.name
}

# The phishing frontend. Separate from the 443 rule so an operator can see, and
# revoke, the phishing surface independently of the admin surface.
resource "azurerm_network_security_rule" "lb_phish_in" {
  for_each = var.product == "sat" ? { for i, c in local.phish_cidrs : tostring(i) => c } : {}

  name                        = "allow-phish-${each.key}"
  priority                    = 1000 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.phish_port)
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.lb.name
}

# Shared VM/LB subnet, non-443 admin port (SAT: 3333). The LB rule 443 ->
# admin_port reaches the subnet NSG with destination admin_port, so the lb NSG
# must admit it. vm_admin_in below covers the separate-subnet case only.
resource "azurerm_network_security_rule" "lb_admin_in" {
  for_each = !local.separate_vm_subnet && local.admin_port != 443 ? { for i, c in var.allowed_cidrs : tostring(i) => c } : {}

  name                        = "allow-admin-${each.key}"
  priority                    = 300 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.admin_port)
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.lb.name
}

# Attach the NSG to the LB frontend subnet so the allow-https-* rules
# actually take effect. Without this association the rules exist on the
# NSG but the subnet routes traffic unfiltered.
resource "azurerm_subnet_network_security_group_association" "lb" {
  subnet_id                 = var.lb_subnet_id
  network_security_group_id = azurerm_network_security_group.lb.id
}

# The flag and the subnet IDs have to agree, and only apply can confirm it --
# comparing the IDs is exactly what count cannot do (see
# var.vm_subnet_is_lb_subnet). A check block is the one construct that tolerates
# an unknown: Terraform defers it and warns rather than failing, so a caller
# building subnets in the same apply is still told about a mismatch, and is
# still able to apply while fixing it.
check "vm_subnet_is_lb_subnet_matches_ids" {
  assert {
    condition     = var.vm_subnet_is_lb_subnet == (var.vm_subnet_id == var.lb_subnet_id)
    error_message = "vm_subnet_is_lb_subnet is ${var.vm_subnet_is_lb_subnet} but vm_subnet_id and lb_subnet_id ${var.vm_subnet_id == var.lb_subnet_id ? "are the same subnet" : "are different subnets"}. Set vm_subnet_is_lb_subnet = ${var.vm_subnet_id == var.lb_subnet_id ? "true" : "false"}: left as-is, the VM subnet either ends up with no NSG from this module, or Azure rejects a second NSG association on a subnet the lb NSG already filters."
  }
}

# The database standby is the one part of this tier that can be switched off
# without the topology looking any different, and it is the part a customer
# hears as "HA".
#
# db_high_availability_mode = "Disabled" is frequently not a choice: a
# subscription without zone-redundant Postgres in its region fails the create
# about fifteen minutes in with MultiAzHaIsOfferRestricted, and the only way
# past it today is to turn the standby off. That is a reasonable thing to do and
# a terrible thing to do QUIETLY -- the resulting deployment is two app VMs
# across two zones in front of a SINGLE-ZONE database, which is a real
# improvement on one VM and is not what "HA" is usually sold as.
#
# A check block rather than a validation: this must not block an apply that the
# entitlement leaves no alternative to. It warns on every plan and every apply
# instead, so the gap is in front of whoever runs it rather than in a comment in
# someone's tfvars.
#
# Only when this module owns the database. db_mode = "external" means the
# caller's own server, whose standby is not ours to describe.
check "database_has_a_standby" {
  assert {
    condition = local.use_external_db || var.db_high_availability_mode != "Disabled"
    error_message = join("", [
      "The DATABASE has no standby (db_high_availability_mode = \"Disabled\"), ",
      "so a zone loss is a restore from backup, not a failover. The application ",
      "tier is unaffected -- it is still hot-hot across zones 1 and 2 behind a ",
      "zone-redundant address -- but if this deployment was sold as HA, the ",
      "database is the part that is not. ",
      "This is often forced rather than chosen: Azure grants zone-redundant ",
      "Postgres per subscription and per region, only where the region has ",
      "capacity, and without it the create fails ~15 minutes in with ",
      "MultiAzHaIsOfferRestricted. No plan can detect it. ",
      "To fix it properly, file a quota request for this subscription and region ",
      "(docs/AZURE_POSTGRES_ZONE_REDUNDANT_HA.md), then ",
      "set db_high_availability_mode = \"ZoneRedundant\" (it bills 2x compute ",
      "and 2x storage: the standby is a full server, and \"SameZone\" is not a ",
      "saving -- it costs the same and trades SLA for latency). ",
      "To keep it off deliberately, say so to whoever is buying it."
    ])
  }
}

# A separate NSG for the VM subnet, created only when vm_subnet_id is a subnet
# of its own (a subnet can have exactly one associated NSG — when the two
# subnet variables point at the same subnet, azurerm_network_security_group.lb
# above already filters it). Without this, a vm_subnet_id distinct from
# lb_subnet_id got zero inbound filtering from this module: SECURITY-DEFAULTS.md
# promises "deny all inbound" but nothing enforced it for the app VMs.
resource "azurerm_network_security_group" "vm" {
  count = local.separate_vm_subnet ? 1 : 0

  name                = "${local.name_prefix}-vm-nsg"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

# Azure Standard Load Balancer is a pass-through L4 device: for an inbound
# load-balancing rule it does NOT SNAT, so the backend sees the ORIGINAL CLIENT
# source IP, not the load balancer's. The AzureLoadBalancer service tag covers
# only the health-probe source (168.63.129.16) and Azure infrastructure.
#
# So admin_port has to be allowed from allowed_cidrs as well as from the probe
# tag. Allowing it from the probe tag alone is the trap: probes succeed, the
# backend pool reports healthy, the topology looks green -- and every real
# request is dropped by the NSG, which reads as an application bug rather than a
# network one.
#
# This is not a widened public surface. The VMs have no public IP of their own
# (azurerm_public_ip.lb is the only ingress), so the sole route to admin_port is
# through the load balancer's 443 frontend, which allowed_cidrs already bounds.
resource "azurerm_network_security_rule" "vm_admin_in" {
  for_each = local.separate_vm_subnet ? { for i, c in var.allowed_cidrs : tostring(i) => c } : {}

  name                        = "allow-admin-${each.key}"
  priority                    = 100 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.admin_port)
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm[0].name
}

resource "azurerm_network_security_rule" "vm_phish_in" {
  for_each = var.product == "sat" && local.separate_vm_subnet ? { for i, c in local.phish_cidrs : tostring(i) => c } : {}

  name                        = "allow-phish-${each.key}"
  priority                    = 1000 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.phish_port)
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm[0].name
}

# Health probes only. Without this the probe is dropped, the pool never goes
# healthy, and the frontend serves 503 no matter what the application is doing.
resource "azurerm_network_security_rule" "vm_probe_in" {
  count = local.separate_vm_subnet ? 1 : 0

  name              = "allow-lb-probe"
  priority          = 2000
  direction         = "Inbound"
  access            = "Allow"
  protocol          = "Tcp"
  source_port_range = "*"
  destination_port_ranges = var.product == "sat" ? [
    tostring(local.admin_port),
    tostring(local.phish_port),
  ] : [tostring(local.admin_port)]
  source_address_prefix       = "AzureLoadBalancer"
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm[0].name
}

resource "azurerm_subnet_network_security_group_association" "vm" {
  count = var.associate_vm_subnet_nsg && local.separate_vm_subnet ? 1 : 0

  subnet_id                 = var.vm_subnet_id
  network_security_group_id = azurerm_network_security_group.vm[0].id
}

# ----- Load Balancer -----

# Read the address off a customer-supplied IP so load_balancer_public_ip still
# answers, rather than going empty the moment someone brings their own.
data "azurerm_public_ip" "supplied" {
  count               = var.public_ip_id != null ? 1 : 0
  name                = reverse(split("/", var.public_ip_id))[0]
  resource_group_name = split("/", var.public_ip_id)[4]
}

resource "azurerm_public_ip" "lb" {
  count               = local.create_lb_pip ? 1 : 0
  name                = "${local.name_prefix}-lb-pip"
  resource_group_name = var.resource_group_name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = ["1", "2", "3"]
  tags                = local.common_tags
}

# Public IPs are the one resource here whose loss is not recoverable by
# re-running anything: Azure has no undelete for an address, and a released one
# goes back to the pool. A customer lost the address their hostname resolved to
# this way -- it was reserved INSIDE the deployment resource group, so
# `az group delete` on a failed attempt took the address with it and the DNS
# record had to be re-pointed at a newly reserved one.
#
# Same shape and same trade-off as enable_db_delete_lock, so the same default:
# the lock blocks deletion by anyone, terraform destroy included, which is
# exactly what protects a production address and exactly what makes a PoC
# teardown fail part-way. Remove it in a separate apply before a planned
# teardown.
#
# Only ever on addresses this module created. A caller-supplied public_ip_id is
# the caller's resource, in whatever resource group they reserved it in, and its
# lifecycle -- locks included -- stays theirs.
resource "azurerm_management_lock" "lb_pip" {
  count      = local.create_lb_pip && var.enable_public_ip_delete_lock ? 1 : 0
  name       = "${local.name_prefix}-lb-pip-no-delete"
  scope      = azurerm_public_ip.lb[0].id
  lock_level = "CanNotDelete"
  notes      = "HailBytes ${var.product} load-balancer address. Azure cannot undelete a public IP; losing it means re-pointing DNS. Remove this lock deliberately before a planned teardown; see enable_public_ip_delete_lock."
}

resource "azurerm_lb" "main" {
  name                = "${local.name_prefix}-lb"
  resource_group_name = var.resource_group_name
  location            = var.location
  sku                 = "Standard"
  tags                = local.common_tags

  # Public frontend by default. With lb_frontend_public = false the frontend
  # takes a private address in lb_subnet_id instead, which removes the second
  # public route to admin_port that otherwise bypasses the App Gateway and any
  # WAF policy attached to it.
  frontend_ip_configuration {
    name                          = "frontend"
    public_ip_address_id          = local.lb_frontend_public ? local.lb_public_ip_id : null
    subnet_id                     = local.lb_frontend_public ? null : var.lb_subnet_id
    private_ip_address_allocation = local.lb_frontend_public ? null : "Dynamic"
  }

  lifecycle {
    precondition {
      condition     = var.lb_frontend_public || local.enable_application_gateway
      error_message = <<-EOM
        lb_frontend_public = false requires enable_application_gateway = true.
        The App Gateway does not sit in front of this load balancer -- the two
        are parallel entry points -- so with both the gateway disabled and the
        frontend internal, nothing would be publicly reachable at all.
      EOM
    }
    precondition {
      condition     = var.lb_frontend_public || var.public_ip_id == null
      error_message = <<-EOM
        lb_frontend_public = false cannot be combined with public_ip_id.
        public_ip_id supplies an address for the LOAD BALANCER frontend, and an
        internal frontend has no public address to attach it to. If the intent
        was to reserve the address DNS points at, that is appgw_public_ip_id --
        the gateway is the front door once it is enabled.
      EOM
    }
    precondition {
      condition     = var.lb_frontend_public || var.product != "sat"
      error_message = <<-EOM
        lb_frontend_public = false is not supported for product = "sat".
        Both load-balancer rules share the single frontend_ip_configuration
        above: 443 -> admin_port, and -- for SAT only -- 80 -> phish_port. An
        internal frontend takes BOTH of them internal, and the App Gateway
        replaces only the first: it declares one frontend_port (443) and one
        listener, routing to the admin backend, with no port-80 path to the
        phishing server. So this would remove the phishing landing pages from
        the internet, which for SAT is the product's core function rather than a
        secondary route.

        On ASM the input does what it says, because azurerm_lb_rule.phish has
        count = 0 there and the admin port is the only thing on the frontend.

        Carrying the phishing surface on the gateway instead is not an option:
        the gateway fronts the admin console only, by design -- a WAF in front
        of a simulated credential-harvest page blocks the interactions the
        product records. See ARCHITECTURE.md.

        To bound public access to a SAT admin console, use allowed_cidrs, which
        applies to the gateway and the load balancer alike. The phishing surface
        has its own allow-list in phish_allowed_cidrs.
      EOM
    }
  }
}

resource "azurerm_lb_backend_address_pool" "main" {
  loadbalancer_id = azurerm_lb.main.id
  name            = "backend"
}

# The application binds admin on local.admin_port (TLS) and the phishing server
# on local.phish_port (plaintext) -- see hailbytes-sat/config.json. Nothing binds
# 443 on the backend, so both the probe and the rule have to target the real
# ports or the pool never goes healthy and the frontend serves 503.
resource "azurerm_lb_probe" "https" {
  loadbalancer_id     = azurerm_lb.main.id
  name                = "health"
  protocol            = "Https"
  port                = local.admin_port
  request_path        = local.health_check_path
  interval_in_seconds = 15
  number_of_probes    = 2
}

resource "azurerm_lb_rule" "https" {
  loadbalancer_id                = azurerm_lb.main.id
  name                           = "https"
  protocol                       = "Tcp"
  frontend_port                  = 443
  backend_port                   = local.admin_port
  frontend_ip_configuration_name = "frontend"
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.main.id]
  probe_id                       = azurerm_lb_probe.https.id
  idle_timeout_in_minutes        = 4
  tcp_reset_enabled              = true
}

# The phishing and tracking surface. On SAT this carries the landing pages and
# the click/open tracking that the product exists to deliver, so an HA pair that
# only fronts the admin port is not serving the product.
#
# A Tcp probe rather than Http with a path: landing pages are campaign-specific
# and there is no path on the phish server guaranteed to return 200 on a fresh
# deployment, so a path-based probe would drain healthy nodes.
resource "azurerm_lb_probe" "phish" {
  count = var.product == "sat" ? 1 : 0

  loadbalancer_id     = azurerm_lb.main.id
  name                = "phish"
  protocol            = "Tcp"
  port                = local.phish_port
  interval_in_seconds = 15
  number_of_probes    = 2
}

resource "azurerm_lb_rule" "phish" {
  count = var.product == "sat" ? 1 : 0

  loadbalancer_id                = azurerm_lb.main.id
  name                           = "phish"
  protocol                       = "Tcp"
  frontend_port                  = 80
  backend_port                   = local.phish_port
  frontend_ip_configuration_name = "frontend"
  backend_address_pool_ids       = [azurerm_lb_backend_address_pool.main.id]
  probe_id                       = azurerm_lb_probe.phish[0].id
  idle_timeout_in_minutes        = 4
  tcp_reset_enabled              = true
}

# ----- VMs -----

resource "azurerm_network_interface" "vm" {
  count = local.vm_count

  name                = "${local.name_prefix}-nic-${count.index + 1}"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.vm_subnet_id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_backend_address_pool_association" "vm" {
  count = local.vm_count

  network_interface_id    = azurerm_network_interface.vm[count.index].id
  ip_configuration_name   = "primary"
  backend_address_pool_id = azurerm_lb_backend_address_pool.main.id
}

resource "azurerm_linux_virtual_machine" "vm" {
  count = local.vm_count

  name = local.vm_names[count.index]
  # A Linux hostname cannot contain an underscore, and computer_name defaults to
  # the resource name. Set only when needed: it is ForceNew.
  computer_name                   = strcontains(local.vm_names[count.index], "_") ? replace(local.vm_names[count.index], "_", "-") : null
  resource_group_name             = var.resource_group_name
  location                        = var.location
  size                            = var.vm_size
  zone                            = local.vm_zones[count.index]
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.vm[count.index].id]
  tags = merge(local.common_tags, {
    "hailbytes-${var.product}" = "true"
  })

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.ssh_public_key
  }

  # The shared identity below, not a per-VM system-assigned one: see
  # azurerm_user_assigned_identity.vm. AADSSHLoginForLinux needs a
  # system-assigned identity, so management access keeps one alongside.
  identity {
    type         = var.enable_management_access ? "SystemAssigned, UserAssigned" : "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.vm.id]
  }

  os_disk {
    caching                = "ReadWrite"
    storage_account_type   = "Premium_LRS"
    disk_size_gb           = 100
    disk_encryption_set_id = var.enable_customer_managed_key ? azurerm_disk_encryption_set.vm[0].id : null
  }

  # Exactly one of these two paths is live. Default (source_image_id == null) is
  # the marketplace image with its `plan` block, which is what every real
  # deployment uses and what marketplace billing keys off. See the
  # source_image_id variable for why the test-only path exists and what it gives
  # up.
  source_image_id = var.source_image_id

  dynamic "source_image_reference" {
    for_each = var.source_image_id == null ? [1] : []

    content {
      publisher = local.plan.publisher
      offer     = local.plan.offer
      sku       = local.plan.sku
      version   = local.plan.version
    }
  }

  dynamic "plan" {
    for_each = var.source_image_id == null ? [1] : []

    content {
      name      = local.plan.sku
      publisher = local.plan.publisher
      product   = local.plan.offer
    }
  }

  boot_diagnostics {}

  # This payload is what the image consumes to wire itself to the shared DB.
  #
  # It used to be inert: the published image ignored it and every VM came up on
  # its own local Postgres, which is a split-brain pair rather than an HA pair.
  # That was hailbytes-sat#906, and it is fixed. cloud_tools/bootstrap.sh now
  # reads /var/lib/waagent/CustomData and resolves the secrets named below from
  # Key Vault over IMDS, so no Azure CLI is needed on the box.
  #
  # The fix landed in hailbytes-sat b739f2e7 at commit count 2353. Any image at
  # or above 1.2353 contains it; marketplace_image_version pins which one you
  # actually get, so check that before trusting this block. Verified for
  # v1.2368 with `git merge-base --is-ancestor`.
  #
  # Caveat worth keeping: "the image contains the code" is not "the wiring is
  # proven live". Confirm on a real deployment by logging in through the load
  # balancer twice and checking both nodes report the same schema version
  # (scripts/ci/lb_login_probe.sh does exactly this).
  #
  # Redis is NOT required for HA. The session payload is a handful of scalars,
  # so shared hash/encryption keys alone make the default cookie store work
  # across nodes (hailbytes-sat#907); Redis is an optimisation.
  custom_data = base64encode(jsonencode({
    hailbytes = merge({
      mode           = "ha"
      db_mode        = var.db_mode
      key_vault_uri  = azurerm_key_vault.main.vault_uri
      db_secret_name = azurerm_key_vault_secret.db.name
      # Shared session keys, "<hash hex>:<enc hex>". Both nodes read the same
      # secret so a cookie minted on one is decryptable on the other.
      session_keys_secret_name = azurerm_key_vault_secret.session_keys.name
      # Shared initial admin password, so the per-boot re-seed converges on one
      # value across nodes instead of the last node to boot winning.
      admin_password_secret_name = azurerm_key_vault_secret.admin_initial_password.name
      db_fqdn                    = local.db_host
      db_port                    = local.db_port
      db_name                    = local.db_name
      db_user                    = local.db_user
      db_sslmode                 = local.use_external_db ? var.external_db_sslmode : "require"
      product                    = var.product
      cluster_member_idx         = count.index
      redis_host                 = local.effective_redis_host
      redis_port                 = local.effective_redis_port
      redis_tls                  = local.provision_managed_redis ? true : var.redis_endpoint_override_tls
      # Azure Cache for Redis requires an access key. The VM reads it from the
      # same Key Vault as the DB password; only the secret name travels here.
      redis_secret_name = local.provision_managed_redis ? local.redis_secret_name : null
      # Console origin for SSO/SAML callback URLs; bootstrap writes it to
      # HAILBYTES_SAT_ADMIN_PUBLIC_URL. Null when unset.
      admin_public_url = var.admin_public_url
      },
      # ASM only, so SAT's payload -- and therefore every SAT VM -- is unchanged.
      var.product == "asm" ? {
        asm_cluster_key_secret_name = azurerm_key_vault_secret.asm_cluster_key[0].name
      } : {},
      # Opt-in, so the payload of a deployment that does not ask is unchanged.
      # The certificate's backing secret has the certificate's name.
      var.shared_backend_certificate ? {
        backend_cert_secret_name = azurerm_key_vault_certificate.backend[0].name
      } : {},
      # SAT only, and only when set, so the payload of a deployment that does
      # not ask is unchanged. Comma-joined; bootstrap writes it verbatim to
      # HAILBYTES_SAT_ADMIN_TRUSTED_PROXIES.
      var.product == "sat" && length(var.admin_trusted_proxies) > 0 ? {
        admin_trusted_proxies = join(",", var.admin_trusted_proxies)
      } : {},
    )
  }))

  # Both attributes force replacement, and `count` means a single apply would
  # replace BOTH app VMs at once — a full outage of a topology whose entire
  # purpose is not having one. marketplace_image_version defaults to "latest",
  # so an unrelated apply (a tag change, a new allowed CIDR) picks up whatever
  # version Microsoft published since and takes the deployment down without the
  # operator ever asking for an upgrade.
  #
  # Image rotation is therefore explicit and one VM at a time:
  #   terraform apply -replace='module.sat.azurerm_linux_virtual_machine.vm[0]'
  # which is exactly the rolling procedure in docs/AZURE_PATCHING_AND_MIGRATION.md.
  # This mirrors ignore_changes = [ami, user_data] on the AWS side.
  lifecycle {
    ignore_changes = [source_image_reference, custom_data]
  }

  depends_on = [
    azurerm_marketplace_agreement.hailbytes,
    azurerm_postgresql_flexible_server.main,
    azurerm_linux_virtual_machine.db_vm,
    azurerm_redis_cache.main,
    azurerm_role_assignment.des_kv_crypto_user,
    # The grant must exist before a VM boots: first boot reads the DB password
    # from Key Vault, and the image does not start the app without it.
    azurerm_role_assignment.vm_identity_kv_secrets_user,
  ]
}

# The app VMs' managed identity must be able to read the DB password (and the
# Redis key) from Key Vault -- custom_data points them at the vault, but the
# vault is rbac_authorization_enabled so without this role assignment they get
# 403 and the deployment cannot start. This is the Azure counterpart of
# aws_iam_role_policy.secrets in the AWS module.
#
# ONE user-assigned identity for every app VM, created and granted before them.
# It used to be each VM's system-assigned identity, granted after the VM
# existed because the grant needs its principal id. `-replace` -- the rolling
# upgrade -- creates a VM with a NEW principal, so the replacement booted with
# no Key Vault access at all, and the grant made a moment later then took
# minutes to propagate. A shared identity survives the replacement with its
# grant already in place, which is the same shape AWS has with one instance
# profile for every node.
resource "azurerm_user_assigned_identity" "vm" {
  name                = "${local.name_prefix}-vm-id"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

resource "azurerm_role_assignment" "vm_identity_kv_secrets_user" {
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.vm.principal_id
}

# With management access on, the VMs also carry a system-assigned identity, and
# IMDS hands out THAT one to a token request that names no identity -- which is
# how every published image asks. Those deployments keep their per-VM grants
# until the image names the shared identity; everyone else loses them.
resource "azurerm_role_assignment" "vm_kv_secrets_user" {
  count = var.enable_management_access ? local.vm_count : 0

  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_linux_virtual_machine.vm[count.index].identity[0].principal_id
}

resource "azurerm_managed_disk" "data" {
  count = local.vm_count

  name                   = "${local.name_prefix}-data-${count.index + 1}"
  resource_group_name    = var.resource_group_name
  location               = var.location
  storage_account_type   = "Premium_LRS"
  create_option          = "Empty"
  disk_size_gb           = var.data_disk_size_gb
  zone                   = local.vm_zones[count.index]
  disk_encryption_set_id = var.enable_customer_managed_key ? azurerm_disk_encryption_set.vm[0].id : null
  tags                   = local.common_tags

  depends_on = [azurerm_role_assignment.des_kv_crypto_user]
}

resource "azurerm_virtual_machine_data_disk_attachment" "data" {
  count = local.vm_count

  managed_disk_id    = azurerm_managed_disk.data[count.index].id
  virtual_machine_id = azurerm_linux_virtual_machine.vm[count.index].id
  lun                = 0
  caching            = "ReadWrite"
}

# ----- Shared session store: Azure Cache for Redis (zone-redundant) -----
#
# HA SAT/ASM require a shared Redis endpoint for cross-instance sessions
# and the worker-lock heartbeat. Without it both VMs fall back to
# in-memory sessions and the LB's cookie reshuffle becomes a user-
# visible logout. Equivalent to AWS ElastiCache; the asm-aws-ha and
# sat-aws-ha modules provision the same shape with the same defaults.

resource "azurerm_redis_cache" "main" {
  count                         = local.provision_managed_redis ? 1 : 0
  name                          = "${replace(local.dns_safe_prefix, "/-{2,}/", "-")}-redis"
  resource_group_name           = var.resource_group_name
  location                      = var.location
  capacity                      = var.redis_capacity
  family                        = var.redis_family
  sku_name                      = var.redis_sku_name
  non_ssl_port_enabled          = false
  minimum_tls_version           = "1.2"
  public_network_access_enabled = false
  # Standard gives a primary/replica pair, but BOTH nodes sit in one zone:
  # Azure offers zone redundancy for this service on Premium and above only,
  # which is why `zones` is set for Premium and null otherwise. An earlier
  # version of this comment called Standard "Multi-AZ". It is not, and on a
  # tier whose entire purpose is surviving a zone loss the distinction is the
  # whole point -- see the enable_managed_redis variable for what that costs
  # you and why the cheapest correct answer may be to turn the cache off.
  zones = var.redis_sku_name == "Premium" ? ["1", "2"] : null
  tags  = local.common_tags

  redis_configuration {
    maxmemory_policy = "allkeys-lru"
  }
}

# ----- Redis reachability: Private Link -----
#
# Without this the cache is provisioned but unreachable: the module sets
# public_network_access_enabled = false, and VNet injection needs Premium.
# Private Link works on Standard, so this is what makes the default SKU usable.

resource "azurerm_private_dns_zone" "redis" {
  count = local.create_redis_dns_zone ? 1 : 0

  name                = "privatelink.redis.cache.windows.net"
  resource_group_name = var.resource_group_name
  tags                = local.common_tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "redis" {
  count = local.create_redis_dns_zone ? 1 : 0

  name                  = "${local.name_prefix}-redis-link"
  resource_group_name   = var.resource_group_name
  private_dns_zone_name = azurerm_private_dns_zone.redis[0].name
  virtual_network_id    = local.vm_vnet_id
  registration_enabled  = false
  tags                  = local.common_tags
}

resource "azurerm_private_endpoint" "redis" {
  count = local.provision_managed_redis ? 1 : 0

  name                = "${local.name_prefix}-redis-pe"
  resource_group_name = var.resource_group_name
  location            = var.location
  subnet_id           = coalesce(var.redis_private_endpoint_subnet_id, var.vm_subnet_id)
  tags                = local.common_tags

  private_service_connection {
    name                           = "${local.name_prefix}-redis-psc"
    private_connection_resource_id = azurerm_redis_cache.main[0].id
    subresource_names              = ["redisCache"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "redis"
    private_dns_zone_ids = [local.effective_redis_zone_id]
  }
}

# The access key the VMs authenticate with, alongside the DB password in the
# same vault. Rotating the cache regenerates the key; re-running apply
# refreshes this secret.
resource "azurerm_key_vault_secret" "redis" {
  count = local.provision_managed_redis ? 1 : 0

  name            = local.redis_secret_name
  value           = azurerm_redis_cache.main[0].primary_access_key
  key_vault_id    = azurerm_key_vault.main.id
  content_type    = "application/x-redis-access-key"
  expiration_date = timeadd(timestamp(), "${var.db_secret_expiration_hours}h")

  lifecycle {
    ignore_changes = [expiration_date]
  }

  depends_on = [azurerm_role_assignment.kv_secret_writer]
}

# ----- Postgres backend (Flexible Server in default mode; self-managed VM in 'vm' mode) -----
#
# Flexible Server is the recommended production backend. Customers who must
# keep the data plane on a Linux VM they control (compliance, simplification,
# or BYO-DBA) can flip var.db_mode = "vm" and the module provisions a third
# Standard_D2s_v5 with Postgres 16 installed via cloud-init. The Key Vault
# secret format is identical, so the SAT marketplace VHD bootstraps without
# branching.

resource "azurerm_postgresql_flexible_server" "main" {
  count               = local.use_flexible_server ? 1 : 0
  name                = "${lower(local.dns_safe_prefix)}-pg"
  resource_group_name = var.resource_group_name
  location            = var.location
  version             = var.db_version

  sku_name   = var.db_sku_name
  storage_mb = var.db_storage_mb

  administrator_login    = "hailbytes"
  administrator_password = random_password.db.result # never local.db_password: external mode creates no server

  delegated_subnet_id = var.db_delegated_subnet_id
  private_dns_zone_id = var.private_dns_zone_id

  # MUST be false whenever delegated_subnet_id is set. This module always sets
  # it -- the server is VNet-injected by design -- and azurerm defaults this
  # argument to true, so leaving it unset made Azure refuse the create:
  #
  #   400 ConflictingPublicNetworkAccessAndVirtualNetworkConfiguration:
  #   Conflicting configuration is detected between Public Network Access and
  #   Virtual Network arguments. Public Network Access is not supported along
  #   with Virtual Network feature.
  #
  # It failed on a customer's first apply, ~40 minutes in, after the Redis
  # cache and the rest of the network were already built. terraform plan cannot
  # catch it: the conflict is server-side, exactly like the Key Vault service
  # endpoint and the duplicate NSG name before it.
  public_network_access_enabled = false

  backup_retention_days        = var.db_backup_retention_days
  geo_redundant_backup_enabled = var.postgres_geo_redundant_backup_enabled

  # Conditional, because "no HA" is not a mode -- azurerm has no "Disabled"
  # value, so the only way to switch it off is to omit the block. It used to be
  # unconditional, which meant a subscription that cannot offer zone-redundant
  # Postgres had no way through at all:
  #
  #   Status: "MultiAzHaIsOfferRestricted"
  #   Multi-Zone HA is not supported in this region. Please choose a different
  #   region. For exceptions to this rule please open a support request...
  #
  # Azure grants zone-redundant Flexible Server per subscription and per
  # region, and only where the region has zonal capacity: in September 2026
  # Microsoft declined a North Europe request as capacity-restricted. Terraform
  # cannot see either at plan time, and it surfaces ~15 minutes into the
  # create, after the server has been accepted.
  dynamic "high_availability" {
    for_each = var.db_high_availability_mode == "Disabled" ? [] : [1]
    content {
      mode = var.db_high_availability_mode
    }
  }

  # Zone. Pinned only when there is NO standby.
  #
  # With HA on, Azure owns the placement: it chooses the primary and standby
  # zones and swaps them on failover. `zone` is in ignore_changes below for
  # exactly that reason, so setting it here would fight the platform for no
  # benefit.
  #
  # With HA off, leaving it unset means Azure picks and nobody records which
  # zone got it. That makes THREE zones fatal instead of two: lose whichever
  # zone holds the database and the whole service stops, including the case
  # where no application VM was in it. /api/health pings the database and
  # returns 503, so both nodes fail the load-balancer probe and drain, which
  # makes the console unreachable rather than degraded.
  #
  # Pinning the database beside vm[0] concentrates that risk instead of
  # spreading it. Losing zone 2 then costs one application node and nothing
  # else, and only zone 1 is fatal. Concentration is the right trade here
  # precisely BECAUSE there is no standby: with nothing to fail over to, a
  # second exposed zone buys no availability, only a second way to lose.
  #
  # Derived from local.vm_zones rather than written as "1", so the two cannot
  # drift apart. db_mode = "vm" has always pinned its zone this way; the
  # Flexible Server was the one database shape left to chance.
  #
  # SAFE ON EXISTING DEPLOYMENTS. Changing a Flexible Server's zone REPLACES
  # the server, and `zone` is in ignore_changes, so a server already sitting in
  # another zone stays there and no plan proposes moving it. Only new
  # deployments get the pin. Retrofitting an existing one means a
  # point-in-time restore into a new server, which is not worth doing for this
  # alone.
  #
  # No new regional requirement: the module already assigns explicit zones to
  # both application VMs and to zone-redundant public IPs, so it has always
  # needed a region with availability zones.
  zone = var.db_high_availability_mode == "Disabled" ? local.vm_zones[0] : null

  # CMK (gap B6). Two Microsoft constraints shape this block:
  #
  # 1. "You can configure customer managed key encryption only during creation
  #    of a new server, not as an update to an existing" server — and it cannot
  #    be reverted either. So flipping enable_customer_managed_key on an
  #    existing deployment would REPLACE the database. The ignore_changes and
  #    the postcondition below turn that into a refusal at plan time.
  # 2. The key URI is deliberately versionless (versionless_id, not id). With a
  #    versioned URI the server pins to that version and goes Inaccessible when
  #    it expires; versionless enables automatic key version updates, which is
  #    what Microsoft recommends and what makes Key Vault autorotation safe.
  dynamic "identity" {
    for_each = var.enable_customer_managed_key ? [1] : []
    content {
      type         = "UserAssigned"
      identity_ids = [azurerm_user_assigned_identity.cmk[0].id]
    }
  }

  dynamic "customer_managed_key" {
    for_each = var.enable_customer_managed_key ? [1] : []
    content {
      key_vault_key_id                  = azurerm_key_vault_key.disk[0].versionless_id
      primary_user_assigned_identity_id = azurerm_user_assigned_identity.cmk[0].id
    }
  }

  tags = local.common_tags

  lifecycle {
    ignore_changes = [administrator_password, zone, high_availability[0].standby_availability_zone, customer_managed_key, identity]

    # Azure fixes the encryption mode when the server is created, so applying a
    # change to it means deleting the database. ignore_changes stops Terraform
    # proposing that; this says why the setting did not take effect.
    postcondition {
      condition     = length(self.customer_managed_key) == (var.enable_customer_managed_key ? 1 : 0)
      error_message = "enable_customer_managed_key cannot change on an existing database: Azure only sets it when the server is created, so this change would delete the database and everything in it. Put enable_customer_managed_key back to its previous value. To move to or from a customer-managed key, build a second deployment with the new setting and restore a pg_dump into it."
    }

    # Geo-redundant backup with CMK needs a SECOND key, in a second Key Vault,
    # in the geo-paired region, reached by a SECOND user-assigned identity that
    # Microsoft documents cannot be the same one: "You can't use the same
    # user-managed identity to authenticate for the primary database's Key Vault
    # instance and the Key Vault instance that holds the encryption key for
    # geo-redundant backup." This module provisions one vault in one region, so
    # the combination is refused at plan time rather than failing mid-apply.
    precondition {
      condition     = !(var.enable_customer_managed_key && var.postgres_geo_redundant_backup_enabled)
      error_message = "enable_customer_managed_key and postgres_geo_redundant_backup_enabled cannot both be set: Azure requires a separate key, Key Vault and user-assigned identity in the geo-paired region for the geo-backup, which this module does not provision. Pick one, or supply the geo-region key vault yourself outside the module."
    }
  }

  # Required for CMK correctness: the crypto-user grant must exist before the
  # server uses the key. It also costs time when CMK is OFF, which is default.
  #
  # MEASURED, two independent applies (2026-09-07): this server begins creating
  # on the exact tick azurerm_key_vault.main completes, and so do both
  # azurerm_managed_disk.data instances, which carry the same pattern via
  # des_kv_crypto_user. The role assignments are count = 0 in those runs, so the
  # edge survives count = 0 -- Terraform builds its graph from static config
  # references, and the assignment's `scope` names the vault.
  #
  # NOT CONFIRMED: that breaking the edge would recover the ~3 minutes. In the
  # same logs two azurerm_subnet_* associations ALSO took 3m6s, which points at
  # Azure serializing concurrent mutations on a single VNet rather than at Key
  # Vault being slow. If that is the cause, breaking this edge buys nothing and
  # the fix is to reduce concurrent VNet operations. Measure first.
  #
  # Terraform has no conditional depends_on, so dropping the edge when CMK is
  # off means splitting this into CMK and non-CMK resources with count, which
  # changes state addresses and needs `terraform state mv` on every existing
  # deployment. Not worth it for an unconfirmed 3 minutes.
  depends_on = [azurerm_role_assignment.cmk_kv_crypto_user]
}

resource "azurerm_postgresql_flexible_server_configuration" "require_ssl" {
  count     = local.use_flexible_server ? 1 : 0
  name      = "require_secure_transport"
  server_id = azurerm_postgresql_flexible_server.main[0].id
  value     = "ON"
}

# Slow-query logging, the Azure counterpart of the AWS parameter group's
# log_min_duration_statement (gap C4). Without it the diagnostic setting added
# for B2 ships PostgreSQLLogs to Log Analytics with nothing interesting in them:
# Flexible Server's default is -1, which logs no statement durations at all.
# 1000 ms matches the AWS side so a triage runbook reads the same on both
# clouds.
resource "azurerm_postgresql_flexible_server_configuration" "log_min_duration_statement" {
  count     = local.use_flexible_server ? 1 : 0
  name      = "log_min_duration_statement"
  server_id = azurerm_postgresql_flexible_server.main[0].id
  value     = tostring(var.db_log_min_duration_ms)
}

# Deletion protection. Azure has no `deletion_protection` argument on Flexible
# Server the way RDS does, so a CanNotDelete management lock is the equivalent —
# it blocks deletion of the server (and its backups) by anyone, including the
# operator running `terraform destroy`, until the lock is removed.
#
# Off by default *because* it is effective: with the lock in place
# `terraform destroy` fails partway through and leaves a half-destroyed stack,
# which is a worse first experience for a PoC than an accidental delete. Turn it
# on for production, and remove it deliberately before a planned teardown:
#   terraform apply -var='enable_db_delete_lock=false' && terraform destroy
resource "azurerm_management_lock" "db" {
  count      = local.use_flexible_server && var.enable_db_delete_lock ? 1 : 0
  name       = "${local.name_prefix}-pg-no-delete"
  scope      = azurerm_postgresql_flexible_server.main[0].id
  lock_level = "CanNotDelete"
  notes      = "HailBytes ${var.product} database. Remove this lock deliberately before a planned teardown; see enable_db_delete_lock."
}

resource "azurerm_postgresql_flexible_server_database" "main" {
  count     = local.use_flexible_server ? 1 : 0
  name      = "hailbytes"
  server_id = azurerm_postgresql_flexible_server.main[0].id
  charset   = "UTF8"
  collation = "en_US.utf8"
}

# Self-managed Postgres on a Linux VM (var.db_mode = "vm")

# The DB VM's own identity, Key Vault Secrets User only. Named "-db-id", not
# "-vm-id": the app VMs' shared identity is "-vm-id" and carries backup access.
resource "azurerm_user_assigned_identity" "db_vm" {
  count               = local.use_vm_db ? 1 : 0
  name                = "${local.name_prefix}-db-id"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

resource "azurerm_role_assignment" "db_vm_identity_kv_secrets_user" {
  count                = local.use_vm_db ? 1 : 0
  scope                = azurerm_key_vault.main.id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.db_vm[0].principal_id
}

resource "azurerm_network_security_group" "db_vm" {
  count               = local.use_vm_db ? 1 : 0
  name                = "${local.name_prefix}-db-vm-nsg"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

resource "azurerm_network_security_rule" "db_vm_pg_in" {
  count                       = local.use_vm_db ? 1 : 0
  name                        = "allow-pg-from-vmsubnet"
  priority                    = 100
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "5432"
  source_address_prefix       = tolist(data.azurerm_subnet.vm[0].address_prefixes)[0]
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.db_vm[0].name
}

data "azurerm_subnet" "vm" {
  count                = local.use_vm_db ? 1 : 0
  name                 = regex("subnets/([^/]+)$", var.vm_subnet_id)[0]
  virtual_network_name = regex("virtualNetworks/([^/]+)/", var.vm_subnet_id)[0]
  resource_group_name  = regex("resourceGroups/([^/]+)/", var.vm_subnet_id)[0]
}

resource "azurerm_network_interface" "db_vm" {
  count               = local.use_vm_db ? 1 : 0
  name                = "${local.name_prefix}-db-nic"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.vm_subnet_id
    private_ip_address_allocation = "Dynamic"
  }
}

resource "azurerm_network_interface_security_group_association" "db_vm" {
  count                     = local.use_vm_db ? 1 : 0
  network_interface_id      = azurerm_network_interface.db_vm[0].id
  network_security_group_id = azurerm_network_security_group.db_vm[0].id
}

resource "azurerm_managed_disk" "db_data" {
  count                  = local.use_vm_db ? 1 : 0
  name                   = "${local.name_prefix}-db-data"
  resource_group_name    = var.resource_group_name
  location               = var.location
  storage_account_type   = "Premium_LRS"
  create_option          = "Empty"
  disk_size_gb           = var.db_vm_data_disk_size_gb
  zone                   = "1"
  disk_encryption_set_id = var.enable_customer_managed_key ? azurerm_disk_encryption_set.vm[0].id : null
  tags                   = local.common_tags

  depends_on = [azurerm_role_assignment.des_kv_crypto_user]
}

resource "azurerm_linux_virtual_machine" "db_vm" {
  count                           = local.use_vm_db ? 1 : 0
  name                            = local.db_vm_name
  computer_name                   = strcontains(local.db_vm_name, "_") ? replace(local.db_vm_name, "_", "-") : null
  resource_group_name             = var.resource_group_name
  location                        = var.location
  size                            = var.db_vm_size
  zone                            = "1"
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.db_vm[0].id]
  tags                            = local.common_tags

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.ssh_public_key
  }

  # A dedicated identity, not a system-assigned one and not the app VMs' shared
  # identity. Its only grant is Key Vault Secrets User (db_vm_identity_kv_secrets_user),
  # created before this VM boots, so cloud-init's token request finds it. The
  # shared identity also carries Storage Blob Data Contributor, which the DB VM must not get.
  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.db_vm[0].id]
  }

  os_disk {
    caching                = "ReadWrite"
    storage_account_type   = "Premium_LRS"
    disk_size_gb           = 30
    disk_encryption_set_id = var.enable_customer_managed_key ? azurerm_disk_encryption_set.vm[0].id : null
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }

  boot_diagnostics {}

  custom_data = base64encode(<<-EOC
    #cloud-config
    package_update: true
    packages:
      - postgresql-16
      - postgresql-contrib-16
      - xfsprogs
      - jq
    write_files:
      - path: /usr/local/sbin/hailbytes-init-postgres.sh
        permissions: '0700'
        owner: root:root
        content: |
          #!/bin/bash
          set -euo pipefail
          # The one whole disk with no partitions and no child devices: the OS disk
          # and any temp disk carry partitions. lsblk -p already prints /dev/... paths.
          for _ in $(seq 1 60); do
            DEV=""
            for d in $(lsblk -dnrpo NAME,TYPE | awk '$2=="disk" {print $1}'); do
              if [ "$(lsblk -nrpo NAME "$d" | wc -l)" -eq 1 ]; then DEV=$d; break; fi
            done
            if [ -n "$DEV" ]; then break; fi
            sleep 2
          done
          : "$${DEV:?data disk did not attach within 120 seconds}"
          if ! blkid "$DEV" >/dev/null 2>&1; then mkfs.xfs "$DEV"; fi
          mkdir -p /var/lib/postgresql/16/main
          UUID=$(blkid -s UUID -o value "$DEV")
          grep -q "$UUID" /etc/fstab || echo "UUID=$UUID /var/lib/postgresql/16/main xfs defaults,nofail 0 2" >> /etc/fstab
          mountpoint -q /var/lib/postgresql/16/main || mount /var/lib/postgresql/16/main
          chown -R postgres:postgres /var/lib/postgresql

          systemctl stop postgresql || true
          if [ ! -s /var/lib/postgresql/16/main/PG_VERSION ]; then
            sudo -u postgres /usr/lib/postgresql/16/bin/initdb -D /var/lib/postgresql/16/main
          fi
          CONF=/etc/postgresql/16/main/postgresql.conf
          HBA=/etc/postgresql/16/main/pg_hba.conf
          grep -q "^listen_addresses" "$CONF" || echo "listen_addresses = '*'" >> "$CONF"
          grep -q "^ssl = on"          "$CONF" || echo "ssl = on"             >> "$CONF"
          grep -q "^password_encryption" "$CONF" || echo "password_encryption = scram-sha-256" >> "$CONF"
          grep -q "host hailbytes hailbytes ${tolist(data.azurerm_subnet.vm[0].address_prefixes)[0]} scram-sha-256" "$HBA" \
            || echo "host hailbytes hailbytes ${tolist(data.azurerm_subnet.vm[0].address_prefixes)[0]} scram-sha-256" >> "$HBA"
          systemctl enable postgresql
          systemctl start postgresql

          # Pull DB password from Key Vault via the VM's managed identity.
          curl -sSf -H Metadata:true -m 5 "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://vault.azure.net" \
            | jq -r .access_token > /tmp/aad.token
          PW=$(curl -sSf -H "Authorization: Bearer $(cat /tmp/aad.token)" \
            "${azurerm_key_vault.main.vault_uri}secrets/hailbytes-db-password?api-version=7.4" \
            | jq -r .value)
          shred -u /tmp/aad.token
          if [ -z "$PW" ] || [ "$PW" = "null" ]; then
            echo "ERROR: could not read hailbytes-db-password from Key Vault" >&2
            exit 1
          fi
          sudo -u postgres psql -tAc "SELECT 1 FROM pg_roles WHERE rolname='hailbytes'" | grep -q 1 \
            || sudo -u postgres psql -c "CREATE USER hailbytes WITH PASSWORD '$PW';"
          sudo -u postgres psql -c "ALTER USER hailbytes WITH PASSWORD '$PW';"
          sudo -u postgres psql -tAc "SELECT 1 FROM pg_database WHERE datname='hailbytes'" | grep -q 1 \
            || sudo -u postgres psql -c "CREATE DATABASE hailbytes OWNER hailbytes;"
    runcmd:
      - /usr/local/sbin/hailbytes-init-postgres.sh
  EOC
  )

  # source_image_reference.version is "latest" here too, and this VM holds the
  # database on an attached data disk. An implicit replacement would detach the
  # disk and re-run initdb's guard against a volume that already has a cluster
  # on it — recoverable, but only after an outage nobody scheduled. Ubuntu
  # security patching happens in-guest via unattended-upgrades, not by replacing
  # the VM. Mirrors ignore_changes = [ami, user_data] on aws_instance.db_ec2.
  lifecycle {
    ignore_changes = [source_image_reference, custom_data]
  }

  depends_on = [
    azurerm_role_assignment.des_kv_crypto_user,
    azurerm_role_assignment.db_vm_identity_kv_secrets_user,
  ]
}

resource "azurerm_virtual_machine_data_disk_attachment" "db_data" {
  count              = local.use_vm_db ? 1 : 0
  managed_disk_id    = azurerm_managed_disk.db_data[0].id
  virtual_machine_id = azurerm_linux_virtual_machine.db_vm[0].id
  lun                = 0
  caching            = "ReadWrite"
}

# ----- Backup Storage Account + immutable container -----

resource "azurerm_storage_account" "backup" {
  count                           = local.create_backup_storage ? 1 : 0
  name                            = coalesce(var.backup_storage_account_name, substr(lower(replace("${local.name_prefix}backup", "/[^0-9A-Za-z]/", "")), 0, 24))
  resource_group_name             = var.resource_group_name
  public_network_access_enabled   = false
  allow_nested_items_to_be_public = false
  location                        = var.location
  account_tier                    = "Standard"
  account_replication_type        = var.backup_storage_replication
  # BlobStorage, not StorageV2. Reading queue service properties goes over the
  # storage DATA PLANE, which this account refuses -- it has both shared keys
  # and public network access disabled, and there is no private endpoint or
  # service endpoint to reach it by. The provider only manages queue properties
  # for kinds that support queues, so a blob-only kind removes the call. These
  # bundles are blobs; nothing here uses queues, files or tables.
  #
  # REPLACEMENT: changing account_kind on an existing account destroys and
  # recreates it, taking any bundles with it. See CHANGELOG before upgrading.
  #
  # This kind also constrains account_replication_type: BlobStorage offers LRS,
  # GRS and RAGRS only. The zone-redundant tiers belong to StorageV2 and
  # BlockBlobStorage, so ZRS here fails the apply with "`account_replication_type`
  # of `ZRS` isn't supported for Blob Storage accounts" -- and it fails partway
  # through, after the rest of the deployment is already built.
  # var.backup_storage_replication validates the value at plan time instead.
  account_kind              = "BlobStorage"
  access_tier               = "Cool"
  min_tls_version           = "TLS1_2"
  shared_access_key_enabled = false
  tags                      = local.common_tags

  blob_properties {
    versioning_enabled = true

    delete_retention_policy {
      days = var.backup_blob_soft_delete_days
    }

    container_delete_retention_policy {
      days = var.backup_blob_soft_delete_days
    }
  }

  # CMK for the pre-patch backup bundles (gap B6). Unlike Flexible Server this
  # one is switchable on an existing account — Azure Storage rewraps the account
  # DEK with the new key and the data stays encrypted throughout — so no
  # precondition is needed here.
  dynamic "identity" {
    for_each = var.enable_customer_managed_key ? [1] : []
    content {
      type         = "UserAssigned"
      identity_ids = [azurerm_user_assigned_identity.cmk[0].id]
    }
  }

  dynamic "customer_managed_key" {
    for_each = var.enable_customer_managed_key ? [1] : []
    content {
      key_vault_key_id          = azurerm_key_vault_key.disk[0].versionless_id
      user_assigned_identity_id = azurerm_user_assigned_identity.cmk[0].id
    }
  }

  depends_on = [azurerm_role_assignment.cmk_kv_crypto_user]
}

resource "azurerm_storage_management_policy" "backup" {
  count              = local.create_backup_storage ? 1 : 0
  storage_account_id = azurerm_storage_account.backup[0].id

  rule {
    name    = "tier-and-expire"
    enabled = true
    filters {
      prefix_match = ["${local.backup_container_name}/hailbytes-${var.product}-"]
      blob_types   = ["blockBlob"]
    }
    actions {
      base_blob {
        tier_to_cool_after_days_since_modification_greater_than    = 30
        tier_to_archive_after_days_since_modification_greater_than = 90
      }
      version {
        change_tier_to_cool_after_days_since_creation    = 30
        change_tier_to_archive_after_days_since_creation = 90
        delete_after_days_since_creation                 = var.backup_blob_noncurrent_expiration_days
      }
    }
  }
}

resource "azurerm_storage_container" "backup" {
  count                 = local.create_backup_storage ? 1 : 0
  name                  = local.backup_container_name
  storage_account_id    = azurerm_storage_account.backup[0].id
  container_access_type = "private"
}

resource "azurerm_storage_container_immutability_policy" "backup" {
  count                                 = local.create_backup_storage ? 1 : 0
  storage_container_resource_manager_id = azurerm_storage_container.backup[0].id
  immutability_period_in_days           = var.backup_immutability_days
  protected_append_writes_all_enabled   = false
}

data "azurerm_storage_account" "existing_backup" {
  count               = (!local.create_backup_storage && var.backup_storage_account_name != null) ? 1 : 0
  name                = var.backup_storage_account_name
  resource_group_name = var.resource_group_name
}

resource "azurerm_role_assignment" "vm_identity_backup_writer" {
  count                = local.backup_storage_account_name == null ? 0 : 1
  scope                = local.create_backup_storage ? azurerm_storage_account.backup[0].id : data.azurerm_storage_account.existing_backup[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_user_assigned_identity.vm.principal_id
}

# Per-VM, for the same reason as vm_kv_secrets_user: only while management
# access gives the VMs a system-assigned identity that IMDS prefers.
resource "azurerm_role_assignment" "vm_backup_writer" {
  count                = local.backup_storage_account_name == null || !var.enable_management_access ? 0 : local.vm_count
  scope                = local.create_backup_storage ? azurerm_storage_account.backup[0].id : data.azurerm_storage_account.existing_backup[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_linux_virtual_machine.vm[count.index].identity[0].principal_id
}

# ----- Pre-patch Run Command document -----
#
# Targets the first SAT VM; the customer can run it from Azure Portal under
# Operations -> Run command -> RunPrePatchBackup. The script reads the same
# Key Vault DB secret the VM is already wired to, ships an /api/instance/export
# bundle to the immutable Storage Account container, and triggers a Flexible
# Server on-demand backup (or a managed-disk snapshot in db_mode = "vm").

resource "azurerm_virtual_machine_run_command" "pre_patch_backup" {
  count              = var.enable_pre_patch_run_command ? 1 : 0
  name               = "RunPrePatchBackup"
  location           = var.location
  virtual_machine_id = azurerm_linux_virtual_machine.vm[0].id

  source {
    script = <<-EOSH
      #!/bin/bash
      set -euo pipefail
      TS=$(date -u +%Y-%m-%dT%H-%M-%SZ)
      export AZURE_STORAGE_ACCOUNT='${local.backup_storage_account_name == null ? "" : local.backup_storage_account_name}'
      export AZURE_STORAGE_CONTAINER='${local.backup_container_name}'
      export AZURE_BLOB_PREFIX="hailbytes-${var.product}-$${TS}"

      # The script needs libpq coordinates and a password, or it exits 1 before
      # pg_dump runs. The password comes from the same Key Vault secret the app
      # reads, via this VM's managed identity.
      export HAILBYTES_SAT_DB_HOST='${local.db_host}'
      export HAILBYTES_SAT_DB_PORT='${local.db_port}'
      export HAILBYTES_SAT_DB_USER='${local.db_user}'
      export HAILBYTES_SAT_DB_NAME='${local.db_name}'
      KV_TOKEN=$(curl -sS -H Metadata:true -m 10 \
        "http://169.254.169.254/metadata/identity/oauth2/token?api-version=2018-02-01&resource=https://vault.azure.net" \
        | jq -r .access_token)
      if [ -z "$KV_TOKEN" ] || [ "$KV_TOKEN" = "null" ]; then
        echo "ERROR: could not obtain a managed-identity token for Key Vault." >&2
        exit 1
      fi
      PGPASSWORD=$(curl -sS -m 10 -H "Authorization: Bearer $KV_TOKEN" \
        "${azurerm_key_vault.main.vault_uri}secrets/${azurerm_key_vault_secret.db.name}?api-version=7.4" \
        | jq -r .value)
      if [ -z "$PGPASSWORD" ] || [ "$PGPASSWORD" = "null" ]; then
        echo "ERROR: could not read the DB password from Key Vault. Confirm this VM's" >&2
        echo "       identity holds the Key Vault Secrets User role on the vault." >&2
        exit 1
      fi
      export PGPASSWORD
      unset KV_TOKEN

      if [ -x /opt/hailbytes/bin/ha-pre-patch-backup.sh ]; then
        sudo -E /opt/hailbytes/bin/ha-pre-patch-backup.sh
      else
        echo "ERROR: /opt/hailbytes/bin/ha-pre-patch-backup.sh not present on this VM image." >&2
        echo "       Rebuild the marketplace image from main; provision.sh installs the script." >&2
        exit 1
      fi
      DB_MODE='${var.db_mode}'
      if [ "$DB_MODE" = "external" ]; then
        echo "NOTE: db_mode=external — the database is customer-managed, so this"
        echo "      Run Command takes no server-side snapshot. Ensure your own"
        echo "      backup or PITR covers the patch window before proceeding."
        exit 0
      fi
      # The Marketplace image does not ship the Azure CLI, and nothing in
      # scripts/packer/hailbytes-sat.pkr.hcl installs it. Everything above this
      # point uses curl + IMDS precisely because of that; these two snapshot
      # calls did not, so the whole Run Command exited 127 AFTER writing a
      # valid backup bundle. Because azurerm_virtual_machine_run_command
      # EXECUTES on create (unlike the aws_ssm_document it mirrors, which only
      # registers), that turned a successful backup into a failed apply and
      # took the entire deployment red at resource 55 of 59.
      #
      # Fail soft instead: the application-level bundle is the part that
      # protects the customer's data, and it is already written. The
      # server-side snapshot is belt-and-braces, so say plainly that it was
      # skipped rather than destroying the apply over it.
      if ! command -v az >/dev/null 2>&1; then
        echo "NOTE: the Azure CLI is not installed on this image, so NO server-side"
        echo "      snapshot was taken. The application backup bundle above WAS"
        echo "      written successfully and is the part that holds your data."
        echo ""
        echo "      Before patching, take a server-side backup from the Portal, or"
        echo "      run this from Cloud Shell (not on the VM), as one line:"
        if [ "$DB_MODE" = "flexible_server" ]; then
          echo "        az postgres flexible-server backup create --resource-group '${var.resource_group_name}' --name '${try(azurerm_postgresql_flexible_server.main[0].name, "")}' --backup-name '${local.name_prefix}-pre-patch-$${TS}'"
        else
          echo "        az snapshot create --resource-group '${var.resource_group_name}' --name '${local.name_prefix}-db-pre-patch-$${TS}' --source '${try(azurerm_managed_disk.db_data[0].id, "")}' --incremental true"
        fi
        exit 0
      fi
      az login --identity --allow-no-subscriptions >/dev/null
      if [ "$DB_MODE" = "flexible_server" ]; then
        az postgres flexible-server backup create \
          --resource-group '${var.resource_group_name}' \
          --name '${try(azurerm_postgresql_flexible_server.main[0].name, "")}' \
          --backup-name "${local.name_prefix}-pre-patch-$${TS}" \
          || echo "WARN: on-demand backup not supported on this Flexible Server tier; relying on automated backups."
      else
        az snapshot create \
          --resource-group '${var.resource_group_name}' \
          --name "${local.name_prefix}-db-pre-patch-$${TS}" \
          --source '${try(azurerm_managed_disk.db_data[0].id, "")}' \
          --incremental true \
          --tags Module=hailbytes-terraform-modules Phase=pre-patch
      fi
    EOSH
  }
}

# ----- Post-patch verify Run Command -----
#
# Mirrors the AWS aws_ssm_document.post_patch_verify in
# modules/ha-hot-hot/aws/main.tf. Customers run this from Azure Portal
# under Operations -> Run command -> RunPostPatchVerify after each VM
# comes back from an image swap, before draining the second VM.

resource "azurerm_virtual_machine_run_command" "post_patch_verify" {
  count              = var.enable_post_patch_run_command ? local.vm_count : 0
  name               = "RunPostPatchVerify"
  location           = var.location
  virtual_machine_id = azurerm_linux_virtual_machine.vm[count.index].id

  source {
    script = <<-EOSH
      #!/bin/bash
      set -euo pipefail
      export HAILBYTES_SCHEMA_VERSION_PATH='${var.schema_version_endpoint_path}'
      # The verifier takes the admin host as a positional argument and exits 1
      # on the usage check without one. Running on-box, that is localhost.
      if [ -x /opt/hailbytes/bin/ha-post-patch-verify.sh ]; then
        sudo -E /opt/hailbytes/bin/ha-post-patch-verify.sh 127.0.0.1 ${local.admin_port}
      else
        echo "ERROR: /opt/hailbytes/bin/ha-post-patch-verify.sh not present on this VM image." >&2
        echo "       Rebuild the marketplace image from main; provision.sh installs the script." >&2
        exit 1
      fi
    EOSH
  }
}

# ----- Optional Application Gateway + WAF (procurement-grade WAF parity) -----
#
# Azure WAF requires Application Gateway (the Standard Load Balancer above is
# L4 only). Customers who want WAF parity with the AWS ALB story flip
# var.enable_application_gateway = true; the module then:
#   * provisions an App Gateway in the same vnet (var.appgw_subnet_id)
#   * points its backend pool at the VM private IPs (see backend_address_pool
#     below) and terminates TLS with the caller's certificate
#   * optionally attaches a customer-supplied WAF policy
#
# The gateway does NOT sit in front of the load balancer -- the two are PARALLEL
# public entry points to the same VMs, not a chain:
#
#   gateway public IP -> TLS terminated with your certificate -> VM:admin_port
#   lb public IP      -> L4 pass-through                      -> VM:admin_port
#
# Two consequences that are easy to miss:
#
#   1. DNS must point at the GATEWAY address, not the load balancer's. Only the
#      gateway holds the caller's certificate; traffic arriving on the lb
#      frontend still gets the image's first-boot self-signed certificate, so a
#      hostname left pointing there sees no benefit from enabling the gateway
#      at all. var.appgw_public_ip_id exists so that address can be reserved
#      and registered in DNS ahead of the apply.
#
#   2. The lb frontend REMAINS PUBLIC and still reaches admin_port, bypassing
#      the gateway and any WAF policy attached to it. var.allowed_cidrs bounds
#      both paths, so this is not an open surface -- but an operator who
#      enables a WAF should know a second, un-WAF-ed route to the same port
#      exists, and close the lb frontend separately if that matters to them.

# Read the address off a customer-supplied gateway IP so load_balancer_public_ip
# still answers when someone brings their own.
data "azurerm_public_ip" "appgw_supplied" {
  count               = local.enable_application_gateway && var.appgw_public_ip_id != null ? 1 : 0
  name                = reverse(split("/", var.appgw_public_ip_id))[0]
  resource_group_name = split("/", var.appgw_public_ip_id)[4]
}

resource "azurerm_public_ip" "appgw" {
  count               = local.enable_application_gateway && var.appgw_public_ip_id == null ? 1 : 0
  name                = "${local.name_prefix}-appgw-pip"
  resource_group_name = var.resource_group_name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = ["1", "2", "3"]
  tags                = local.common_tags
}

resource "azurerm_management_lock" "appgw_pip" {
  count      = local.enable_application_gateway && var.appgw_public_ip_id == null && var.enable_public_ip_delete_lock ? 1 : 0
  name       = "${local.name_prefix}-appgw-pip-no-delete"
  scope      = azurerm_public_ip.appgw[0].id
  lock_level = "CanNotDelete"
  notes      = "HailBytes ${var.product} Application Gateway address -- the one DNS points at once the gateway is the front door. Azure cannot undelete a public IP. Remove this lock deliberately before a planned teardown; see enable_public_ip_delete_lock."
}

# ----- Application Gateway subnet NSG -----
#
# WITHOUT THIS, ENABLING THE GATEWAY PUTS THE ADMIN CONSOLE ON THE INTERNET, and
# it does so silently. Found on a live customer deployment: they enabled the
# gateway, and the console became reachable from outside their allow-list.
#
# The mechanism. allowed_cidrs is enforced by NSGs on the VM and load-balancer
# subnets. The gateway lives in its own subnet, and until now nothing attached
# an NSG to it -- so the gateway itself was open on 443 to the whole internet.
# Worse, a caller wiring this up correctly has to ADD the gateway subnet to
# allowed_cidrs, because the gateway reaches the backends from its own subnet
# IPs and the AzureLoadBalancer service tag does not cover them. So the full
# path was:
#
#   internet -> gateway (nothing filtering it) -> a subnet IP that IS on the
#   VM allow-list -> VM admin_port
#
# Every input was doing its job; the composition was the hole.
#
# THE GATEWAYMANAGER RULE IS NOT OPTIONAL. Attaching any NSG brings the default
# DenyAllInBound into play, and Application Gateway v2 requires inbound
# GatewayManager on TCP 65200-65535 or Azure cannot report backend health and
# the gateway goes Unknown. A bare deny-all here breaks the gateway, which is
# why this creates the rule rather than leaving it to the caller.
# https://learn.microsoft.com/en-us/azure/application-gateway/configuration-infrastructure
#
# AzureLoadBalancer inbound and outbound-to-internet are left to the NSG
# defaults, which already permit them. Microsoft is explicit that neither
# should be overridden with a Deny.
resource "azurerm_network_security_group" "appgw" {
  count = local.manage_appgw_nsg ? 1 : 0

  name                = "${local.name_prefix}-appgw-nsg"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

# Client traffic, bounded by the same list that bounds every other ingress.
#
# Note for callers that follow the documented composition: allowed_cidrs will
# already contain the gateway's own subnet prefix, so one of these rules permits
# the gateway subnet to reach the gateway. That is a no-op, not a hole.
resource "azurerm_network_security_rule" "appgw_client_in" {
  for_each = local.manage_appgw_nsg ? { for i, c in var.allowed_cidrs : tostring(i) => c } : {}

  name                        = "allow-appgw-client-${each.key}"
  priority                    = 100 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "443"
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.appgw[0].name
}

# Required by Azure. Priority is deliberately above the client block so that a
# long allowed_cidrs list cannot collide with it.
resource "azurerm_network_security_rule" "appgw_gatewaymanager_in" {
  count = local.manage_appgw_nsg ? 1 : 0

  name                        = "allow-gatewaymanager"
  priority                    = 500
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "65200-65535"
  source_address_prefix       = "GatewayManager"
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.appgw[0].name
}

resource "azurerm_subnet_network_security_group_association" "appgw" {
  count = local.manage_appgw_nsg ? 1 : 0

  subnet_id                 = var.appgw_subnet_id
  network_security_group_id = azurerm_network_security_group.appgw[0].id
}

resource "azurerm_application_gateway" "main" {
  count               = local.enable_application_gateway ? 1 : 0
  name                = "${local.name_prefix}-appgw"
  resource_group_name = var.resource_group_name
  location            = var.location
  zones               = ["1", "2", "3"]
  http2_enabled       = true
  tags                = local.common_tags

  sku {
    name = var.waf_policy_id == null ? "Standard_v2" : "WAF_v2"
    tier = var.waf_policy_id == null ? "Standard_v2" : "WAF_v2"
  }

  autoscale_configuration {
    min_capacity = 2
    max_capacity = 10
  }

  firewall_policy_id = var.waf_policy_id

  gateway_ip_configuration {
    name      = "ip-cfg"
    subnet_id = var.appgw_subnet_id
  }

  frontend_ip_configuration {
    name                 = "frontend"
    public_ip_address_id = local.appgw_public_ip_id
  }

  frontend_port {
    name = "https"
    port = 443
  }

  backend_address_pool {
    name         = "vms"
    ip_addresses = azurerm_network_interface.vm[*].private_ip_address
  }

  # Backend hop. See the A6 note in docs/AZURE_HA_PARITY_AUDIT.md: App Gateway
  # v2 validates the backend certificate. Per Microsoft's end-to-end TLS
  # documentation, a self-signed backend certificate — which is exactly what the
  # marketplace image generates on first boot — requires its root uploaded as a
  # trusted root certificate, AND the backend settings' host must match the
  # certificate's CN. Without both, the gateway marks the pool unhealthy and
  # returns 502. var.appgw_backend_protocol = "Http" is the other supported
  # path: terminate TLS at the gateway and use the private VNet hop in clear.
  backend_http_settings {
    name                                = "backend"
    cookie_based_affinity               = "Enabled"
    port                                = var.appgw_backend_port
    protocol                            = var.appgw_backend_protocol
    request_timeout                     = 60
    pick_host_name_from_backend_address = false
    host_name                           = var.appgw_backend_host_header
    probe_name                          = "backend-health"

    trusted_root_certificate_names = keys(local.appgw_trusted_roots)
  }

  dynamic "trusted_root_certificate" {
    for_each = local.appgw_trusted_roots
    content {
      name = trusted_root_certificate.key
      data = trusted_root_certificate.value
    }
  }

  probe {
    name                                      = "backend-health"
    protocol                                  = var.appgw_backend_protocol
    path                                      = local.health_check_path
    interval                                  = 15
    timeout                                   = 5
    unhealthy_threshold                       = 3
    pick_host_name_from_backend_http_settings = true
  }

  ssl_certificate {
    name     = "tls"
    data     = var.appgw_tls_pfx_base64
    password = var.appgw_tls_pfx_password
  }

  http_listener {
    name                           = "https-listener"
    frontend_ip_configuration_name = "frontend"
    frontend_port_name             = "https"
    protocol                       = "Https"
    ssl_certificate_name           = "tls"
  }

  request_routing_rule {
    name                      = "https-to-vms"
    rule_type                 = "Basic"
    http_listener_name        = "https-listener"
    backend_address_pool_name = "vms"
    # "backend", not "https-passthrough". This referenced a name no
    # backend_http_settings block has ever had, so Azure refused the whole
    # gateway with 400 InvalidResourceReference -- found by the 2026-09-07
    # smoke run, phase 2. Nothing in a plan can catch it: Application Gateway
    # resolves its internal names server-side at create.
    #
    # The block is named "backend" because the hop protocol is conditional
    # (var.appgw_backend_protocol, HTTP by default), so a name asserting HTTPS
    # would be wrong for the default configuration.
    backend_http_settings_name = "backend"
    priority                   = 100
  }

  lifecycle {
    precondition {
      condition     = var.appgw_subnet_id != null
      error_message = "appgw_subnet_id is required when enable_application_gateway = true."
    }
    # An Azure public IP attaches to exactly ONE resource. Pointing both
    # frontends at the same reserved address is the obvious thing to want --
    # it is the only shape in which the hostname never moves -- and Azure
    # refuses it at apply time, part-way through building the gateway:
    #
    #   PublicIPAddressCannotBeUsedBySeveralResources
    #
    # Both inputs are plain variables, so the clash is knowable at plan time.
    # Caught here it costs nothing; caught at apply it leaves a half-built
    # gateway to unpick, typically on the morning of a cutover.
    #
    # coalesce with two different placeholders rather than a null guard ahead of
    # lower(): Terraform's || evaluates both operands, so `x == null || lower(x)`
    # still calls lower() on a null and errors. The placeholders can never
    # collide, so either input being null passes.
    precondition {
      condition = (
        lower(coalesce(var.public_ip_id, "(none: lb)")) !=
        lower(coalesce(var.appgw_public_ip_id, "(none: appgw)"))
      )
      error_message = join("", [
        "public_ip_id and appgw_public_ip_id are the same address. An Azure ",
        "public IP attaches to exactly one resource, so the load balancer and ",
        "the gateway cannot both hold it -- Azure refuses this part-way through ",
        "the apply with PublicIPAddressCannotBeUsedBySeveralResources. ",
        local.appgw_address_clash_advice
      ])
    }
    precondition {
      condition     = var.appgw_tls_pfx_base64 != null && var.appgw_tls_pfx_password != null
      error_message = "appgw_tls_pfx_base64 and appgw_tls_pfx_password are required when enable_application_gateway = true."
    }
    # Application Gateway v2 validates the backend certificate: a self-signed
    # or unknown-CA backend needs its root uploaded, and the backend host must
    # match the certificate CN. Refuse to build a topology Microsoft documents
    # as returning 502 rather than shipping it and letting the customer find
    # out during a patch window.
    precondition {
      condition = var.appgw_backend_protocol != "Https" || (
        length(local.appgw_trusted_roots) > 0 && var.appgw_backend_host_header != null
      )
      error_message = <<-EOM
        appgw_backend_protocol = "Https" needs a trusted root (either
        shared_backend_certificate = true or appgw_backend_root_cert_pem) AND
        appgw_backend_host_header. Application Gateway v2 validates the backend
        certificate against an uploaded trusted root and checks that the backend
        host matches the certificate's CN; without both it marks the pool
        unhealthy and serves 502.

        Set appgw_backend_host_header = "hailbytes-sat-admin", then either:
          * shared_backend_certificate = true (needs a SAT image that reads it),
            so every VM serves one certificate the gateway already trusts; or
          * appgw_backend_root_cert_pem = the certificate off a VM, which the
            image generates on first boot (it is its own root); or
          * appgw_backend_protocol = "Http" to terminate TLS at the gateway
            and use the private VNet hop in clear.
      EOM
    }
  }
}

# Reserving the load balancer's address is how a customer gets DNS answering on
# the first apply. Enabling the gateway then moves the front door, and the
# gateway takes a DIFFERENT address unless it is given one -- so the A record
# that was correct an hour ago now points at an internal hop.
#
# A check rather than a precondition: this is a legitimate configuration, and
# for a customer with no reserved address to spare it is the only one. It just
# must not be discovered from a hostname that has stopped resolving to the
# console.
#
# Silent when the load-balancer frontend is internal: there is then no public
# load-balancer address for DNS to have been pointing at, and azurerm_lb.main
# refuses that combination anyway.
check "gateway_frontend_address_moves_dns" {
  assert {
    condition = (
      !local.enable_application_gateway ||
      !local.lb_frontend_public ||
      var.appgw_public_ip_id != null ||
      var.public_ip_id == null
    )
    error_message = join("", [
      "public_ip_id reserves the LOAD BALANCER's address, but with the App Gateway ",
      "enabled the gateway is the public front door and appgw_public_ip_id is null, ",
      "so it is creating an address of its own. Any DNS record pointing at the ",
      "reserved address will resolve to a load balancer that is no longer the entry ",
      "point, and has to be re-pointed at the address the load_balancer_public_ip ",
      "output reports once this apply finishes. ",
      var.product == "sat" ?
      join("", [
        "On SAT that is two hostnames, not one moved record: the load balancer ",
        "keeps this address and stays public because it is the only route to the ",
        "phishing landing pages on port 80, which the gateway has no listener ",
        "for. Point the console hostname at the gateway and leave the phishing ",
        "hostname on this address. Reserve an address for the gateway and set ",
        "appgw_public_ip_id if you would rather the console record did not move ",
        "on the day. Do NOT free this address up for the gateway -- that takes ",
        "the landing pages off the internet."
      ]) :
      join("", [
        "On ASM the load balancer carries only the admin port, so set ",
        "appgw_public_ip_id to a reserved address to avoid the change -- either ",
        "a second reservation, or this one released by a prior apply."
      ])
    ])
  }
}

# ----- Azure Monitor tripwire alerts -----

resource "azurerm_monitor_action_group" "alerts" {
  count               = var.alert_email == null ? 0 : 1
  name                = "${local.name_prefix}-ag"
  resource_group_name = var.resource_group_name
  short_name          = substr("hb${var.product}", 0, 12)
  tags                = local.common_tags

  email_receiver {
    name                    = "oncall"
    email_address           = var.alert_email
    use_common_alert_schema = true
  }
}

resource "azurerm_monitor_metric_alert" "lb_unhealthy" {
  count               = var.alert_email == null ? 0 : 1
  name                = "${local.name_prefix}-lb-unhealthy-backends"
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_lb.main.id]
  description         = "LB backend pool reports unhealthy targets; expected to fire only during a rolling patch."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"

  criteria {
    metric_namespace = "Microsoft.Network/loadBalancers"
    metric_name      = "VipAvailability"
    aggregation      = "Average"
    operator         = "LessThan"
    threshold        = 100
  }

  action {
    action_group_id = azurerm_monitor_action_group.alerts[0].id
  }

  tags = local.common_tags
}

resource "azurerm_monitor_metric_alert" "appgw_5xx" {
  count               = (var.alert_email == null || !local.enable_application_gateway) ? 0 : 1
  name                = "${local.name_prefix}-appgw-5xx-rate"
  resource_group_name = var.resource_group_name
  scopes              = [azurerm_application_gateway.main[0].id]
  description         = "App Gateway backend 5xx response count high; rolling-patch tripwire."
  severity            = 2
  frequency           = "PT1M"
  window_size         = "PT5M"

  criteria {
    metric_namespace = "Microsoft.Network/applicationGateways"
    metric_name      = "BackendResponseStatus"
    aggregation      = "Total"
    operator         = "GreaterThan"
    threshold        = var.refresh_rollback_5xx_count_threshold
    dimension {
      name     = "BackendHttpStatus"
      operator = "Include"
      values   = ["5xx"]
    }
  }

  action {
    action_group_id = azurerm_monitor_action_group.alerts[0].id
  }

  tags = local.common_tags
}

# ----- Observability: diagnostic settings (gap B2) -----
#
# The AWS module ships optional ALB access logs to a versioned, lifecycled S3
# bucket; SECURITY-DEFAULTS.md claimed the Azure equivalent existed. It did
# not — there was no azurerm_monitor_diagnostic_setting anywhere in the Azure
# modules, and no destination for one. This sends the load balancer, the
# database and (when enabled) the Application Gateway to a Log Analytics
# workspace, which is where an Azure security reviewer expects to find them.

resource "azurerm_log_analytics_workspace" "main" {
  count = var.enable_diagnostics && var.log_analytics_workspace_id == null ? 1 : 0

  name                = "${local.dns_safe_prefix}-law"
  resource_group_name = var.resource_group_name
  location            = var.location
  sku                 = "PerGB2018"
  retention_in_days   = var.diagnostics_retention_days
  tags                = local.common_tags
}

resource "azurerm_monitor_diagnostic_setting" "lb" {
  count = var.enable_diagnostics ? 1 : 0

  name                       = "${local.name_prefix}-lb-diag"
  target_resource_id         = azurerm_lb.main.id
  log_analytics_workspace_id = local.effective_workspace_id

  enabled_metric {
    category = "AllMetrics"
  }
}

resource "azurerm_monitor_diagnostic_setting" "postgres" {
  count = var.enable_diagnostics && local.use_flexible_server ? 1 : 0

  name                       = "${local.name_prefix}-pg-diag"
  target_resource_id         = azurerm_postgresql_flexible_server.main[0].id
  log_analytics_workspace_id = local.effective_workspace_id

  enabled_log {
    category = "PostgreSQLLogs"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}

resource "azurerm_monitor_diagnostic_setting" "redis" {
  count = var.enable_diagnostics && local.provision_managed_redis ? 1 : 0

  name                       = "${local.name_prefix}-redis-diag"
  target_resource_id         = azurerm_redis_cache.main[0].id
  log_analytics_workspace_id = local.effective_workspace_id

  enabled_metric {
    category = "AllMetrics"
  }
}

resource "azurerm_monitor_diagnostic_setting" "appgw" {
  count = var.enable_diagnostics && local.enable_application_gateway ? 1 : 0

  name                       = "${local.name_prefix}-appgw-diag"
  target_resource_id         = azurerm_application_gateway.main[0].id
  log_analytics_workspace_id = local.effective_workspace_id

  # The closest Azure analogue of ALB access logs. Only the App Gateway has
  # request-level logs; a Standard Load Balancer is L4 and has none, which is
  # worth knowing before promising "LB access logs" to a reviewer.
  enabled_log {
    category = "ApplicationGatewayAccessLog"
  }

  enabled_log {
    category = "ApplicationGatewayFirewallLog"
  }

  enabled_metric {
    category = "AllMetrics"
  }
}

# ----- Break-glass management access (gap B3) -----
#
# SECURITY-DEFAULTS.md promised "Modules wire these up when
# enable_management_access = true" and named Azure Bastion. Nothing did. The
# AAD-login extension is the lighter-weight half of that promise: it gives
# Entra-authenticated, RBAC-gated SSH without a public IP and without the
# ~$140/month a Bastion host costs, and it pairs with `az ssh vm`.
resource "azurerm_virtual_machine_extension" "aad_ssh_login" {
  count = var.enable_management_access ? local.vm_count : 0

  name                       = "AADSSHLoginForLinux"
  virtual_machine_id         = azurerm_linux_virtual_machine.vm[count.index].id
  publisher                  = "Microsoft.Azure.ActiveDirectory"
  type                       = "AADSSHLoginForLinux"
  type_handler_version       = "1.0"
  auto_upgrade_minor_version = true
  tags                       = local.common_tags
}
