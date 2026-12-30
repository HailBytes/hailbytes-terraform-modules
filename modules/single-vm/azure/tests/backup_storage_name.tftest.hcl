# The module names the backup storage account from name_prefix. Azure accepts
# only 3-24 lowercase letters and digits for a storage account name, but
# name_prefix and environment are unvalidated, so a mixed-case or underscored
# input reached the provider unchanged and the plan failed. Plan-only: the
# provider's own name check runs at plan, so no credentials are needed.

mock_provider "azurerm" {
  mock_resource "azurerm_network_interface" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/networkInterfaces/mock-nic" }
  }
  mock_resource "azurerm_network_security_group" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/networkSecurityGroups/mock-nsg" }
  }
  mock_resource "azurerm_managed_disk" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Compute/disks/mock-disk" }
  }
  mock_resource "azurerm_linux_virtual_machine" {
    defaults = { id = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Compute/virtualMachines/mock-vm" }
  }
}

variables {
  product                       = "sat"
  resource_group_name           = "rg-hailbytes-test"
  location                      = "eastus"
  subnet_id                     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/virtualNetworks/vnet/subnets/snet"
  allowed_cidrs                 = ["10.0.0.0/8"]
  admin_username                = "hbadmin"
  ssh_public_key                = "ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQCVak/KSum8/0jr1oi9r9hvO8WDmnPqJWRRWXLOJiHcN5BuIwlNxHzn6gDP/ov7/UTpCqgrksYHojVdSj93bDnSU4Xi1X79aJ2AUxDwZZNQcPQDWS+x6kcE5q9Dv29xRIYGYgizF9thNJMfPEXVoLYeiA3aiR7UntjYkDgWfHJftrsPxqIo49A0Ep9tn4Qi5EVDRfy+rj04gKo3PCnM7qgYvGkXh4U4LRGji28VfzLkAe4rjo5ABHMRBOR3CQ2+nP1YHPBOOHK/v+ro7kOuPIItd99MhW5nP+/8TD+mJBJ9jFfkXXAqbk6E9lsOMHIuLIa5tuWV29oHo3IIVyw5V87F test@hailbytes"
  create_backup_storage_account = true
}

# Defaults: the name must not change, or an existing deployment would replace
# its backup account.
run "default_names_are_unchanged" {
  command = plan
  variables {
    environment = "dev"
  }
  assert {
    condition     = azurerm_storage_account.backup[0].name == "hailbytessatdevbackup"
    error_message = "default backup storage name changed to '${azurerm_storage_account.backup[0].name}'"
  }
}

run "mixed_case_environment_gives_a_valid_name" {
  command = plan
  variables {
    environment = "Prod"
  }
  assert {
    condition     = can(regex("^[a-z0-9]{3,24}$", azurerm_storage_account.backup[0].name))
    error_message = "backup storage name '${azurerm_storage_account.backup[0].name}' is not 3-24 lowercase letters and digits"
  }
}

run "underscore_in_name_prefix_gives_a_valid_name" {
  command = plan
  variables {
    name_prefix = "hb_sat_eu"
  }
  assert {
    condition     = can(regex("^[a-z0-9]{3,24}$", azurerm_storage_account.backup[0].name))
    error_message = "backup storage name '${azurerm_storage_account.backup[0].name}' is not 3-24 lowercase letters and digits"
  }
}
