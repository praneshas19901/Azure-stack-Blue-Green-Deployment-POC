# The pipeline signs in with the workload identity of the service connection.
# The subscription comes from ARM_SUBSCRIPTION_ID.
provider "azurerm" {
  # Shared keys are off on the storage accounts, so use Microsoft Entra ID.
  storage_use_azuread = true

  features {}
}

provider "acme" {
  server_url = var.acme_server_url
}
