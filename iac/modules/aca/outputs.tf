output "environment_id" {
  value = azurerm_container_app_environment.this.id
}

output "default_domain" {
  value = azurerm_container_app_environment.this.default_domain

  depends_on = [
    azurerm_private_dns_a_record.this,
    azurerm_private_dns_zone_virtual_network_link.this,
  ]
}
