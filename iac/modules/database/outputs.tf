output "writer_host" {
  description = "Follows the primary after a promotion."
  value       = "${azurerm_postgresql_flexible_server_virtual_endpoint.this.name}.writer.postgres.database.azure.com"
}

output "server_hosts" {
  description = "The server in each region. Good for reads, whatever its role is."
  value       = { for key, server in local.servers : key => server.fqdn }
}
