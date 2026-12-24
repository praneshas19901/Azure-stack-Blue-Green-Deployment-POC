output "host" {
  value = azurerm_storage_account.this.primary_web_host
}

output "error_page_url" {
  value = "https://${azurerm_storage_account.this.primary_web_host}/error.html"

  # The gateway loads the page when it is created.
  depends_on = [azurerm_storage_blob.page]
}

output "account_name" {
  value = azurerm_storage_account.this.name
}
