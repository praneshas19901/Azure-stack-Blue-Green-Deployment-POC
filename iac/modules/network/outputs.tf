output "vnet_id" {
  value = azurerm_virtual_network.this.id
}

output "gateway_subnet_id" {
  value = azurerm_subnet.gateway.id

  # A gateway needs the rules of its subnet first.
  depends_on = [azurerm_subnet_network_security_group_association.gateway]
}

output "endpoints_subnet_id" {
  value = azurerm_subnet.endpoints.id
}

output "aca_subnet_id" {
  value = azurerm_subnet.aca.id
}

output "aks_subnet_id" {
  value = azurerm_subnet.aks.id
}

output "ingress_subnet_name" {
  value = azurerm_subnet.ingress.name
}

output "aks_addresses" {
  description = "Fixed internal addresses of blue and green on AKS. Azure keeps the first four of a subnet."
  value = {
    blue  = cidrhost(local.ingress_cidr, 10)
    green = cidrhost(local.ingress_cidr, 11)
  }
}
