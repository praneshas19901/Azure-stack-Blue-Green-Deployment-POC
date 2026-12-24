output "site_url" {
  description = "Public website URL (Front Door)."
  value       = "https://${var.domain_name}"
}

output "compute_platform" {
  description = "aca or aks. The same in both regions."
  value       = var.compute_platform
}

output "resource_groups" {
  value = merge(
    { for key, group in azurerm_resource_group.region : key => group.name },
    { global = azurerm_resource_group.global.name },
  )
}

output "gateway_addresses" {
  description = "Public address of each Application Gateway."
  value       = { for key, gateway in module.gateway : key => gateway.public_ip }
}

output "front_door" {
  value = {
    endpoint = module.edge.endpoint_host
    id       = azurerm_cdn_frontdoor_profile.this.resource_guid
  }
}

output "registry" {
  value = azurerm_container_registry.this.login_server
}

output "key_vaults" {
  value = { for key, vault in azurerm_key_vault.region : key => vault.name }
}

output "static_sites" {
  description = "Direct address of the maintenance and error pages in each region."
  value       = { for key, site in module.site : key => "https://${site.host}" }
}

output "database" {
  description = "The writer name follows a promotion."
  value = {
    writer  = module.database.writer_host
    servers = module.database.server_hosts
  }
}

output "cache_hosts" {
  value = { for key, cache in module.cache : key => cache.host }
}
