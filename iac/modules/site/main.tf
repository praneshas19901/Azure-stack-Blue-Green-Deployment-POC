# Static website with the maintenance page and the error page. The gateway sends
# users here in maintenance mode, and Front Door when no region can answer. It
# does not depend on the compute platform.
resource "azurerm_storage_account" "this" {
  name                            = var.name
  resource_group_name             = var.resource_group_name
  location                        = var.location
  account_tier                    = "Standard"
  account_replication_type        = "ZRS"
  min_tls_version                 = "TLS1_2"
  shared_access_key_enabled       = false
  default_to_oauth_authentication = true
  # The static website endpoint works without public containers.
  allow_nested_items_to_be_public = false
  tags                            = var.tags
}

resource "azurerm_storage_account_static_website" "this" {
  storage_account_id = azurerm_storage_account.this.id
  index_document     = "error.html"
  error_404_document = "error.html"
}

resource "azurerm_storage_blob" "page" {
  for_each = {
    "maintenance.html" = { source = var.maintenance_page, type = "text/html; charset=utf-8" }
    "error.html"       = { source = var.error_page, type = "text/html; charset=utf-8" }
  }

  name                 = each.key
  storage_container_id = "${azurerm_storage_account.this.id}/blobServices/default/containers/$web"
  type                 = "Block"
  source               = each.value.source
  content_md5          = filemd5(each.value.source)
  content_type         = each.value.type
  cache_control        = "no-store"

  depends_on = [azurerm_storage_account_static_website.this]
}

# Front Door asks every origin for this path.
resource "azurerm_storage_blob" "health" {
  name                 = "health"
  storage_container_id = "${azurerm_storage_account.this.id}/blobServices/default/containers/$web"
  type                 = "Block"
  source_content       = "{\"status\":\"static\"}"
  content_type         = "application/json"
  cache_control        = "no-store"

  depends_on = [azurerm_storage_account_static_website.this]
}
