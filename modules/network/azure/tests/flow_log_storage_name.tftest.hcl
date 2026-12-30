# The flow-log storage account is named from name_prefix. Azure accepts only
# 3-24 lowercase letters and digits, and name_prefix is not validated, so a
# mixed-case prefix reached the provider unchanged and the plan failed.
# Plan-only; no credentials needed.

mock_provider "azurerm" {}

variables {
  name_prefix         = "hailbytes-test"
  resource_group_name = "rg-hailbytes-test"
  location            = "eastus"
  enable_flow_logs    = true
}

run "default_flow_log_name_is_unchanged" {
  command = plan

  assert {
    condition     = azurerm_storage_account.flow_logs[0].name == "hailbytestestflowlogs"
    error_message = "flow log storage name changed to '${azurerm_storage_account.flow_logs[0].name}'"
  }
}

run "mixed_case_name_prefix_gives_a_valid_name" {
  command = plan

  variables {
    name_prefix = "Hailbytes-Prod"
  }

  assert {
    condition     = can(regex("^[a-z0-9]{3,24}$", azurerm_storage_account.flow_logs[0].name))
    error_message = "flow log storage name '${azurerm_storage_account.flow_logs[0].name}' is not 3-24 lowercase letters and digits"
  }
}
