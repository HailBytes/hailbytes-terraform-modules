# Minimal-input apply against a mocked azurerm provider. Proves the autoscale
# tier instantiates with only its required variables and that the scale set,
# load balancer, database, Key Vault and Redis outputs are all populated.
#
# create_backup_storage_account is left false: when true the module derives the
# backup role-assignment `count` from the (computed) storage account name, which
# the mock provider cannot make known at plan time. See single-vm/azure tests.

mock_provider "azurerm" {
  # The azurerm provider parses referenced values as fully qualified Azure
  # resource IDs and validates client_config.tenant_id as a UUID; the mock
  # provider would otherwise fill these with short random tokens.
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000000"
      object_id       = "00000000-0000-0000-0000-000000000000"
      subscription_id = "00000000-0000-0000-0000-000000000000"
      client_id       = "00000000-0000-0000-0000-000000000000"
    }
  }
  mock_resource "azurerm_key_vault" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.KeyVault/vaults/mock-kv" }
  }
  mock_resource "azurerm_public_ip" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/publicIPAddresses/mock-pip" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/networkSecurityGroups/mock-nsg" }
  }
  mock_resource "azurerm_postgresql_flexible_server" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.DBforPostgreSQL/flexibleServers/mock-pg" }
  }
  mock_resource "azurerm_redis_cache" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Cache/redis/mock-redis" }
  }
  mock_resource "azurerm_lb_backend_address_pool" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/loadBalancers/mock-lb/backendAddressPools/mock-pool" }
  }
  mock_resource "azurerm_lb" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/loadBalancers/mock-lb" }
  }
  mock_resource "azurerm_monitor_action_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/microsoft.insights/actionGroups/mock-ag" }
  }
  mock_resource "azurerm_lb_probe" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/loadBalancers/mock-lb/probes/mock-probe" }
  }
  mock_resource "azurerm_linux_virtual_machine_scale_set" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Compute/virtualMachineScaleSets/mock-vmss" }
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
    condition     = output.vmss_id != ""
    error_message = "vmss_id output must be non-empty"
  }

  assert {
    condition     = output.vmss_name != ""
    error_message = "vmss_name output must be non-empty"
  }

  assert {
    condition     = output.postgres_primary_fqdn != ""
    error_message = "postgres_primary_fqdn output must be non-empty"
  }

  assert {
    condition     = output.key_vault_uri != ""
    error_message = "key_vault_uri output must be non-empty"
  }

  assert {
    condition     = output.redis_endpoint != ""
    error_message = "redis_endpoint output must be non-empty when managed Redis is enabled (the default)"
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
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "asm_cluster_key_secret_name")
    error_message = "the ASM payload must carry asm_cluster_key_secret_name"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "admin_password_secret_name")
    error_message = "the ASM payload must carry admin_password_secret_name"
  }

  assert {
    condition     = length(azurerm_key_vault_secret.session_keys) == 0
    error_message = "session keys are SAT only; ASM derives its keys from the cluster key"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "db_name")
    error_message = "the ASM payload must carry db_name"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "db_user")
    error_message = "the ASM payload must carry db_user"
  }
}

run "sat_payload_carries_the_shared_secrets" {
  command = apply

  variables {
    product = "sat"
  }

  assert {
    condition     = length(azurerm_key_vault_secret.asm_cluster_key) == 0
    error_message = "a SAT deployment must not create the ASM cluster-key secret"
  }

  assert {
    condition     = !contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "asm_cluster_key_secret_name")
    error_message = "asm_cluster_key_secret_name is ASM-only"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "admin_password_secret_name")
    error_message = "the SAT payload must carry admin_password_secret_name, or each instance seeds its own password"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "session_keys_secret_name")
    error_message = "the SAT payload must carry session_keys_secret_name, or instances cannot read each other's sessions and stored credentials"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "db_name")
    error_message = "the SAT payload must carry db_name: the image refuses to write a DSN without it"
  }

  assert {
    condition     = contains(keys(jsondecode(base64decode(azurerm_linux_virtual_machine_scale_set.main.custom_data)).hailbytes), "db_user")
    error_message = "the SAT payload must carry db_user: the image refuses to write a DSN without it"
  }
}

# Runs after the applies above, which created the group at the default count.
# The autoscaler owns the running count once the group exists. A later apply that
# writes the starting count back scales a busy fleet in. The mock cannot scale
# out by itself, so this changes the starting count instead: the same write.
run "a_later_apply_leaves_the_running_count_alone" {
  command = apply

  variables {
    vmss_default_count = 4
  }

  assert {
    condition     = azurerm_linux_virtual_machine_scale_set.main.instances == 3
    error_message = "a second apply reset the running instance count"
  }
}
