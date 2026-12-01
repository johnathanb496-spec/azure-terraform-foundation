resource "azurerm_log_analytics_workspace" "records" {
  name                = "log-networking-dev-southcentralus"
  resource_group_name = data.azurerm_resource_group.lab.name
  location            = data.azurerm_resource_group.lab.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  daily_quota_gb      = 0.1
}

resource "azurerm_monitor_diagnostic_setting" "records" {
  name                       = "diag-record-blob"
  target_resource_id         = "${azurerm_storage_account.records.id}/blobServices/default"
  log_analytics_workspace_id = azurerm_log_analytics_workspace.records.id


  enabled_log {
    category = "StorageRead"
  }

  enabled_log {
    category = "StorageWrite"
  }

  enabled_log {
    category = "StorageDelete"
  }
}