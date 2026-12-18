# Minimal-input apply against a mocked azurerm provider. Proves the HA tier
# instantiates with only its required variables and that the load balancer,
# VMs, database, Key Vault and Redis outputs are all populated.
#
# create_backup_storage_account is left false: when true the module derives the
# backup role-assignment `count` from the (computed) storage account name, which
# the mock provider cannot make known at plan time. See single-vm/azure tests.

mock_provider "azurerm" {
  mock_resource "azurerm_log_analytics_workspace" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.OperationalInsights/workspaces/mock-law" }
  }
  # The azurerm provider parses referenced values as fully qualified Azure
  # resource IDs; the mock provider fills computed strings with short tokens.
  mock_resource "azurerm_network_interface" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/networkInterfaces/mock-nic" }
  }
  mock_resource "azurerm_lb_backend_address_pool" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/loadBalancers/mock-lb/backendAddressPools/mock-pool" }
  }
  mock_resource "azurerm_lb" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/loadBalancers/mock-lb" }
  }
  mock_resource "azurerm_application_gateway" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/applicationGateways/mock-appgw" }
  }
  mock_resource "azurerm_linux_virtual_machine" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Compute/virtualMachines/mock-vm" }
  }
  mock_resource "azurerm_user_assigned_identity" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.ManagedIdentity/userAssignedIdentities/mock-vm-id" }
  }
  mock_resource "azurerm_managed_disk" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Compute/disks/mock-disk" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/networkSecurityGroups/mock-nsg" }
  }
  mock_resource "azurerm_public_ip" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/publicIPAddresses/mock-pip" }
  }
  mock_resource "azurerm_postgresql_flexible_server" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.DBforPostgreSQL/flexibleServers/mock-pg" }
  }
  mock_resource "azurerm_key_vault" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.KeyVault/vaults/mock-kv" }
  }
  mock_resource "azurerm_private_dns_zone" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/privateDnsZones/privatelink.redis.cache.windows.net" }
  }
  mock_resource "azurerm_redis_cache" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Cache/redis/mock-redis" }
  }
  # Key Vault validates tenant_id as a UUID; it comes from the client_config
  # data source, which the mock provider would otherwise fill with a short token.
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      object_id       = "00000000-0000-0000-0000-000000000000"
      subscription_id = "00000000-0000-0000-0000-000000000000"
      client_id       = "00000000-0000-0000-0000-000000000000"
    }
  }
}

mock_provider "random" {}

variables {
  product                = "asm"
  resource_group_name    = "rg-hailbytes-test"
  location               = "eastus"
  vm_subnet_id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/virtualNetworks/vnet/subnets/vm"
  db_delegated_subnet_id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/virtualNetworks/vnet/subnets/db"
  private_dns_zone_id    = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/privateDnsZones/test.postgres.database.azure.com"
  lb_subnet_id           = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/virtualNetworks/vnet/subnets/lb"
  allowed_cidrs          = ["10.0.0.0/8"]
  admin_username         = "hbadmin"
  ssh_public_key         = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCVak/KSum8/0jr1oi9r9hvO8WDmnPqJWRRWXLOJiHcN5BuIwlNxHzn6gDP/ov7/UTpCqgrksYHojVdSj93bDnSU4Xi1X79aJ2AUxDwZZNQcPQDWS+x6kcE5q9Dv29xRIYGYgizF9thNJMfPEXVoLYeiA3aiR7UntjYkDgWfHJftrsPxqIo49A0Ep9tn4Qi5EVDRfy+rj04gKo3PCnM7qgYvGkXh4U4LRGji28VfzLkAe4rjo5ABHMRBOR3CQ2+nP1YHPBOOHK/v+ro7kOuPIItd99MhW5nP+/8TD+mJBJ9jFfkXXAqbk6E9lsOMHIuLIa5tuWV29oHo3IIVyw5V87F test@hailbytes"

  create_backup_storage_account = false
}

run "minimal_inputs_apply" {
  command = apply

  assert {
    condition     = output.load_balancer_public_ip != ""
    error_message = "load_balancer_public_ip output must be non-empty"
  }

  assert {
    condition     = length(output.vm_ids) == 2
    error_message = "HA tier must stand up exactly two active/active VMs"
  }

  assert {
    condition     = output.vm_nsg_id != ""
    error_message = "vm_nsg_id must be non-empty when vm_subnet_id differs from lb_subnet_id (the fixture default)"
  }

  assert {
    condition     = output.postgres_fqdn != ""
    error_message = "postgres_fqdn output must be non-empty in flexible_server mode (the default)"
  }

  assert {
    condition     = output.key_vault_uri != ""
    error_message = "key_vault_uri output must be non-empty"
  }

  # The default no longer provisions a cache, so this output is empty. That is
  # the assertion worth keeping: it proves the default composes without one.
  assert {
    condition     = output.redis_endpoint == ""
    error_message = "redis_endpoint must be empty by default - enable_managed_redis defaults to false, and a non-empty endpoint means a cache got created without being asked for."
  }

  # Regression: the app VMs' managed identities had no Key Vault data-plane
  # role, so custom_data pointed them at a vault they got 403 from and the
  # deployment could not start. The grant is on the shared identity.
  assert {
    condition     = azurerm_role_assignment.vm_identity_kv_secrets_user.role_definition_name == "Key Vault Secrets User"
    error_message = "The app VMs' identity must hold a Key Vault Secrets User assignment."
  }

  # The two Redis regressions below moved to redis_opted_in_is_reachable, since
  # the default no longer provisions a cache. They are regressions worth
  # keeping: both were real defects.
  assert {
    condition     = length(azurerm_private_endpoint.redis) == 0
    error_message = "No cache by default means no private endpoint."
  }
}

# The two Redis regressions that used to live in minimal_inputs_apply. Both
# were real defects, so they keep their assertions -- just behind the opt-in
# now that the cache is off by default.
run "redis_opted_in_is_reachable" {
  command = plan

  variables {
    enable_managed_redis = true
  }

  # Regression: the cache is created with public_network_access_enabled = false
  # and the Standard SKU cannot be VNet-injected, so without a private endpoint
  # it is unreachable from the VMs by construction.
  assert {
    condition     = length(azurerm_private_endpoint.redis) == 1
    error_message = "Managed Redis must be reachable over Private Link."
  }

  # Regression: Azure Cache for Redis always requires an access key; the VMs
  # were given host and port but no credential.
  assert {
    condition     = length(azurerm_key_vault_secret.redis) == 1
    error_message = "The Redis access key must be stored in Key Vault for the VMs to read."
  }
}

# ASM nodes sharing one database need the same encryption and signing keys, so
# the module mints one cluster key and hands every node its location
# (hailbytes-asm#1734). SAT must see none of it: its payload staying
# byte-identical is what keeps existing SAT deployments diff-free.
run "asm_gets_a_cluster_key" {
  command = apply

  assert {
    condition     = length(azurerm_key_vault_secret.asm_cluster_key) == 1
    error_message = "an ASM deployment must create the cluster-key secret"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine.vm[0].custom_data)).hailbytes), "asm_cluster_key_secret_name")
    error_message = "the ASM payload must carry asm_cluster_key_secret_name"
  }
}

# Azure fixes a Flexible Server's encryption mode at creation, so this toggle used
# to plan the deletion of the database. It has to stop, in both directions.
run "database_without_a_customer_managed_key" {
  command = apply
}

run "turning_the_key_on_later_is_refused" {
  command = plan

  variables {
    enable_customer_managed_key = true
  }

  expect_failures = [azurerm_postgresql_flexible_server.main]
}
