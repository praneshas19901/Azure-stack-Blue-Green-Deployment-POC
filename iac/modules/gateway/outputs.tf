output "public_ip" {
  value = azurerm_public_ip.this.ip_address

  # Callers want an address that answers.
  depends_on = [azurerm_application_gateway.this]
}
