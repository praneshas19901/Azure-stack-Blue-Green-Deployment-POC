# Remote state in Azure Storage. Azure locks the file with a blob lease.
# The account comes from -backend-config in the pipeline. See README section 4.1.
terraform {
  backend "azurerm" {
    container_name   = "tfstate"
    key              = "bluegreen.tfstate"
    use_azuread_auth = true
  }
}
