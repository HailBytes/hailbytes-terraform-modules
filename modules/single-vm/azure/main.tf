locals {
  name_prefix = coalesce(var.name_prefix, "hailbytes-${var.product}-${var.environment}")

  # HailBytes Marketplace publisher/offer/sku per product.
  # Publisher ID is the HailBytes Partner Center publisher; offer names match the
  # Azure Marketplace listing slugs:
  #   ASM: https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.hardened_ubuntu_with_rengine
  #   SAT: https://marketplace.microsoft.com/en-us/product/virtual-machines/lcmcon1687976613543.gophish-phishing-simulator
  # To verify the exact `sku` (plan name) for your subscription, run:
  #   az vm image list --publisher lcmcon1687976613543 --offer <offer> --all -o table
  # and override via var.marketplace_sku_override if it differs.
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

  common_tags = merge(
    {
      product     = "hailbytes-${var.product}"
      environment = var.environment
      managed-by  = "terraform"
      module      = "hailbytes-terraform-modules/single-vm/azure"
    },
    var.tags,
  )

  ingress_cidrs = var.allow_internet_ingress ? var.allowed_cidrs : [
    for c in var.allowed_cidrs : c if c != "0.0.0.0/0"
  ]

  # Who may reach the phishing/landing surface, as opposed to the admin UI.
  # See the phish_allowed_cidrs variable: one shared list means a console
  # locked to an office range also locks the simulation targets out of the
  # landing pages. Null inherits, so an existing deployment plans clean.
  #
  # allow_internet_ingress deliberately does NOT filter this list -- it guards
  # the admin surface, and applying it here would silently strip the 0.0.0.0/0
  # that a live simulation needs.
  phish_cidrs = var.phish_allowed_cidrs != null ? var.phish_allowed_cidrs : local.ingress_cidrs


  # ----- Application ports -----
  #
  # The two products do not bind the same ports, and until now every tier but
  # ha-hot-hot assumed 443 for both. That is correct for ASM and wrong for SAT:
  #
  #   SAT  admin UI on 3333 (config.json `listen_url` = "0.0.0.0:3333", TLS on;
  #        the image's bootstrap banner prints https://<ip>:3333 verbatim) and
  #        the phishing/landing surface on 80. Nothing in the image listens on
  #        443, so a rule that opens only 443 yields a VM that answers nothing
  #        on the address the banner just told the operator to visit.
  #   ASM  Django on :8000 behind a proxy container publishing 443, so its
  #        admin surface IS 443. It has no phishing surface.
  #
  # Derived from var.product here rather than defaulted per wrapper so the
  # mapping lives in exactly one place. A wrapper carrying its own literal is a
  # wrapper that can silently drift from the image it deploys.
  admin_port                  = coalesce(var.admin_port, var.product == "sat" ? 3333 : 443)
  phish_port                  = coalesce(var.phish_port, 80)
  create_backup_storage       = var.create_backup_storage_account
  backup_storage_account_name = local.create_backup_storage ? azurerm_storage_account.backup[0].name : var.backup_storage_account_name
  backup_container_name       = "hailbytes-${var.product}-bundles"
}

# 0.0.0.0/0 is dropped from allowed_cidrs unless allow_internet_ingress is set.
# Dropped silently, it left a running VM with no rule for the console, which
# looks like a broken deployment. A check warns and never blocks.
check "admin_console_is_reachable" {
  assert {
    condition     = length(local.ingress_cidrs) > 0
    error_message = "No address can open the admin console: allowed_cidrs is empty, or holds only \"0.0.0.0/0\", which this module ignores unless allow_internet_ingress is true. Set allowed_cidrs to your own address, for example [\"203.0.113.10/32\"]."
  }
}

# ----- Marketplace agreement -----
#
# Accepts the legal terms for the HailBytes Marketplace offer. Required before
# the VM can pull from the marketplace image. Set accept_marketplace_terms = false
# if your org accepts terms through a separate central process.

resource "azurerm_marketplace_agreement" "hailbytes" {
  count = var.accept_marketplace_terms ? 1 : 0

  publisher = local.plan.publisher
  offer     = local.plan.offer
  plan      = local.plan.sku
}

# ----- Public IP (optional) -----

resource "azurerm_public_ip" "vm" {
  count = var.associate_public_ip ? 1 : 0

  name                = "${local.name_prefix}-pip"
  resource_group_name = var.resource_group_name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.common_tags
}

# ----- Network: NSG -----

resource "azurerm_network_security_group" "vm" {
  name                = "${local.name_prefix}-nsg"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags
}

# The admin surface. Port comes from local.admin_port, not a literal 443: SAT
# serves it on 3333 and there is no proxy in the single-VM image to bridge the
# two, so a hardcoded 443 leaves the dashboard unreachable.
resource "azurerm_network_security_rule" "https_in" {
  for_each = { for i, c in local.ingress_cidrs : tostring(i) => c }

  name                        = "allow-https-${each.key}"
  priority                    = 100 + tonumber(each.key)
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = tostring(local.admin_port)
  source_address_prefix       = each.value
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

# The phishing/landing surface. Separate from the admin rule so an operator can
# see, and revoke, the phishing surface independently -- and gated on SAT, since
# ASM has no such surface. Mirrors ha-hot-hot/azure.lb_phish_in.
resource "azurerm_network_security_rule" "phish_in" {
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
  network_security_group_name = azurerm_network_security_group.vm.name
}

resource "azurerm_network_security_rule" "deny_all_in" {
  name                        = "deny-all-inbound"
  priority                    = 4096
  direction                   = "Inbound"
  access                      = "Deny"
  protocol                    = "*"
  source_port_range           = "*"
  destination_port_range      = "*"
  source_address_prefix       = "*"
  destination_address_prefix  = "*"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.vm.name
}

resource "azurerm_network_interface" "vm" {
  name                = "${local.name_prefix}-nic"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = local.common_tags

  ip_configuration {
    name                          = "primary"
    subnet_id                     = var.subnet_id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = var.associate_public_ip ? azurerm_public_ip.vm[0].id : null
  }
}

resource "azurerm_network_interface_security_group_association" "vm" {
  network_interface_id      = azurerm_network_interface.vm.id
  network_security_group_id = azurerm_network_security_group.vm.id
}

# ----- Disk encryption set (optional CMK) -----

resource "azurerm_key_vault_key" "disk" {
  count = var.enable_customer_managed_key ? 1 : 0

  name         = "${replace(local.name_prefix, "/[^0-9A-Za-z-]/", "-")}-disk-key"
  key_vault_id = var.key_vault_id
  key_type     = "RSA"
  key_size     = 4096
  key_opts     = ["decrypt", "encrypt", "sign", "unwrapKey", "verify", "wrapKey"]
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

# The disk encryption set's identity must be able to unwrap the key, or every
# disk built on the set fails. Mirrors ha-hot-hot/azure.des_kv_crypto_user.
resource "azurerm_role_assignment" "des_kv_crypto_user" {
  count = var.enable_customer_managed_key ? 1 : 0

  scope                = var.key_vault_id
  role_definition_name = "Key Vault Crypto Service Encryption User"
  principal_id         = azurerm_disk_encryption_set.vm[0].identity[0].principal_id
}

# ----- VM -----

resource "azurerm_linux_virtual_machine" "vm" {
  name = "${local.name_prefix}-vm"
  # A Linux hostname cannot contain an underscore, and computer_name defaults to
  # the resource name. Set only when needed: it is ForceNew.
  computer_name                   = strcontains(local.name_prefix, "_") ? "${replace(local.name_prefix, "_", "-")}-vm" : null
  resource_group_name             = var.resource_group_name
  location                        = var.location
  size                            = var.vm_size
  admin_username                  = var.admin_username
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.vm.id]
  tags = merge(local.common_tags, {
    "hailbytes-${var.product}" = "true"
  })

  admin_ssh_key {
    username   = var.admin_username
    public_key = var.ssh_public_key
  }

  identity {
    type = "SystemAssigned"
  }

  os_disk {
    caching                = "ReadWrite"
    storage_account_type   = "Premium_LRS"
    disk_size_gb           = var.os_disk_size_gb
    disk_encryption_set_id = var.enable_customer_managed_key ? azurerm_disk_encryption_set.vm[0].id : null
  }

  source_image_reference {
    publisher = local.plan.publisher
    offer     = local.plan.offer
    sku       = local.plan.sku
    version   = local.plan.version
  }

  plan {
    name      = local.plan.sku
    publisher = local.plan.publisher
    product   = local.plan.offer
  }

  boot_diagnostics {}

  # source_image_reference forces replacement and marketplace_image_version
  # defaults to "latest", so without this an apply made for an unrelated reason
  # would rebuild the VM against whatever version Microsoft published since —
  # destroying the OS disk and every local change on it. Rotate images
  # explicitly: terraform apply -replace='module.sat.azurerm_linux_virtual_machine.vm'
  # after taking a backup. Mirrors ignore_changes = [ami] on the AWS side.
  lifecycle {
    ignore_changes = [source_image_reference]
  }

  depends_on = [azurerm_marketplace_agreement.hailbytes, azurerm_role_assignment.des_kv_crypto_user]
}

resource "azurerm_managed_disk" "data" {
  name                   = "${local.name_prefix}-data"
  resource_group_name    = var.resource_group_name
  location               = var.location
  storage_account_type   = "Premium_LRS"
  create_option          = "Empty"
  disk_size_gb           = var.data_disk_size_gb
  disk_encryption_set_id = var.enable_customer_managed_key ? azurerm_disk_encryption_set.vm[0].id : null
  tags                   = local.common_tags

  depends_on = [azurerm_role_assignment.des_kv_crypto_user]
}

resource "azurerm_virtual_machine_data_disk_attachment" "data" {
  managed_disk_id    = azurerm_managed_disk.data.id
  virtual_machine_id = azurerm_linux_virtual_machine.vm.id
  lun                = 0
  caching            = "ReadWrite"
}

# ----- Patching and migration safety -----
#
# Storage Account (with versioning, soft delete, immutable blob policy in
# unlocked mode so customers can extend retention later) is the Azure
# equivalent of the AWS S3 backup bucket. The VM's system-assigned managed
# identity gets least-privilege "Storage Blob Data Contributor" on this one
# container — write access for ha-pre-patch-backup.sh, nothing else.
#
# azurerm_virtual_machine_run_command bakes the pre-patch backup script in as
# a deployable Run Command document. Customers fire it from Azure Portal:
#   VM -> Operations -> Run command -> select RunPrePatchBackup
# matching the AWS "Systems Manager -> Run Command" experience.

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

resource "azurerm_role_assignment" "vm_backup_writer" {
  count                = local.backup_storage_account_name == null ? 0 : 1
  scope                = local.create_backup_storage ? azurerm_storage_account.backup[0].id : data.azurerm_storage_account.existing_backup[0].id
  role_definition_name = "Storage Blob Data Contributor"
  principal_id         = azurerm_linux_virtual_machine.vm.identity[0].principal_id
}

data "azurerm_storage_account" "existing_backup" {
  count               = (!local.create_backup_storage && var.backup_storage_account_name != null) ? 1 : 0
  name                = var.backup_storage_account_name
  resource_group_name = var.resource_group_name
}

# Customer-callable Run Command document for pre-patch backup. The marketplace
# AMI provides /opt/hailbytes/bin/ha-pre-patch-backup.sh; this Run Command
# wires up AZURE_STORAGE_ACCOUNT / AZURE_STORAGE_CONTAINER, fires the script,
# and snapshots the data disk so the runbook is one click.

resource "azurerm_virtual_machine_run_command" "pre_patch_backup" {
  count              = var.enable_pre_patch_run_command ? 1 : 0
  name               = "RunPrePatchBackup"
  location           = var.location
  virtual_machine_id = azurerm_linux_virtual_machine.vm.id

  source {
    script = <<-EOSH
      #!/bin/bash
      set -euo pipefail
      TS=$(date -u +%Y-%m-%dT%H-%M-%SZ)
      export AZURE_STORAGE_ACCOUNT='${local.backup_storage_account_name == null ? "" : local.backup_storage_account_name}'
      export AZURE_STORAGE_CONTAINER='${local.backup_container_name}'
      export AZURE_BLOB_PREFIX="hailbytes-${var.product}-$${TS}"
      if [ -x /opt/hailbytes/bin/ha-pre-patch-backup.sh ]; then
        sudo -E /opt/hailbytes/bin/ha-pre-patch-backup.sh
      else
        echo "WARN: /opt/hailbytes/bin/ha-pre-patch-backup.sh not present; skipping local bundle."
      fi
      # Trigger a managed-disk snapshot via the VM's managed identity (requires
      # Disk Snapshot Contributor on this RG, see module README).
      az login --identity --allow-no-subscriptions >/dev/null
      az snapshot create \
        --resource-group '${var.resource_group_name}' \
        --name '${local.name_prefix}-pre-patch-'"$$TS" \
        --source '${azurerm_managed_disk.data.id}' \
        --incremental true \
        --tags Module=hailbytes-terraform-modules Phase=pre-patch
    EOSH
  }
}
