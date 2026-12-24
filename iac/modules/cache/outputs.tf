output "host" {
  value = azurerm_managed_redis.this.hostname

  depends_on = [azurerm_key_vault_secret.key]
}

output "port" {
  value = 10000
}
