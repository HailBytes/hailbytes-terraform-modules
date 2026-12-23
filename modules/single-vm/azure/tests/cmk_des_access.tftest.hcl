# With CMK on, the disk encryption set's identity must be granted access to the
# Key Vault key, or Azure refuses the disks built on it.

mock_provider "azurerm" {}

variables {
  product                       = "sat"
  resource_group_name           = "rg-hailbytes-test"
  location                      = "eastus"
  subnet_id                     = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.Network/virtualNetworks/vnet/subnets/snet"
  allowed_cidrs                 = ["10.0.0.0/8"]
  admin_username                = "hbadmin"
  ssh_public_key                = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl test@hailbytes"
  create_backup_storage_account = false
  enable_customer_managed_key   = true
  key_vault_id                  = "/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg-hailbytes-test/providers/Microsoft.KeyVault/vaults/kv-hailbytes"
}

run "des_identity_can_use_the_key" {
  command = plan

  assert {
    condition     = length(azurerm_role_assignment.des_kv_crypto_user) == 1
    error_message = "With enable_customer_managed_key = true the disk encryption set's identity must be granted Key Vault Crypto Service Encryption User on the vault, or disk creation fails."
  }
}
