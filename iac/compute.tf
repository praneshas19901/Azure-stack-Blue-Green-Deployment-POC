# ---------------------------------------------------------------------------
# Compute platform: Azure Container Apps or Azure Kubernetes Service.
# var.compute_platform is one switch for both regions, so the two are never
# mixed.
#
# Both run behind the same gateways, listeners and pools, so blue-green, the
# WAF, Front Door and the failover are the same. Terraform builds the
# environment or the cluster. The release scripts start the containers.
# ---------------------------------------------------------------------------

locals {
  aca_regions = { for key, region in local.regions : key => region if var.compute_platform == "aca" }
  aks_regions = { for key, region in local.regions : key => region if var.compute_platform == "aks" }

  # Where each gateway finds blue and green.
  #   aca: the name of the container app, over HTTPS
  #   aks: a fixed address of an internal load balancer, over HTTP in the VNet
  backends = {
    for key, region in local.regions : key => {
      protocol = var.compute_platform == "aca" ? "Https" : "Http"
      port     = var.compute_platform == "aca" ? 443 : 80
      blue = {
        fqdns = var.compute_platform == "aca" ? ["web-blue.${module.aca[key].default_domain}"] : []
        ips   = var.compute_platform == "aks" ? [module.network[key].aks_addresses.blue] : []
      }
      green = {
        fqdns = var.compute_platform == "aca" ? ["web-green.${module.aca[key].default_domain}"] : []
        ips   = var.compute_platform == "aks" ? [module.network[key].aks_addresses.green] : []
      }
    }
  }

  settings = {
    for key, region in local.regions : key => {
      platform     = var.compute_platform
      location     = region.location
      registry     = azurerm_container_registry.this.login_server
      port         = local.app_port
      cpu          = var.container_cpu
      memory_gib   = var.container_cpu * 2
      min_replicas = var.min_replicas
      max_replicas = var.max_replicas
      cpu_target   = var.cpu_target_utilization
      vault_uri    = azurerm_key_vault.region[key].vault_uri
      site_host    = module.site[key].host
      site_account = module.site[key].account_name
      # The gateway accepts requests with this id only.
      front_door_id = azurerm_cdn_frontdoor_profile.this.resource_guid
      env = {
        NODE_ENV          = "production"
        PORT              = tostring(local.app_port)
        REGION            = region.location
        DB_WRITER_HOST    = module.database.writer_host
        DB_READER_HOST    = module.database.server_hosts[key]
        DB_PORT           = "5432"
        DB_NAME           = var.db_name
        DB_USER           = var.db_admin_username
        REDIS_HOST        = module.cache[key].host
        REDIS_PORT        = tostring(module.cache[key].port)
        REDIS_TLS         = "true"
        CACHE_TTL_SECONDS = tostring(var.cache_ttl_seconds)
      }
      aca = var.compute_platform == "aca" ? {
        environment_id = module.aca[key].environment_id
        identity_id    = azurerm_user_assigned_identity.app[key].id
      } : null
      aks = var.compute_platform == "aks" ? {
        cluster        = module.aks[key].cluster_name
        ingress_subnet = module.network[key].ingress_subnet_name
        addresses      = module.network[key].aks_addresses
      } : null
    }
  }
}

module "aca" {
  source   = "./modules/aca"
  for_each = local.aca_regions

  name                = "${local.name}-${each.key}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  subnet_id           = module.network[each.key].aca_subnet_id
  vnet_id             = module.network[each.key].vnet_id
  log_analytics_id    = azurerm_log_analytics_workspace.region[each.key].id
  tags                = local.tags
}

module "aks" {
  source   = "./modules/aks"
  for_each = local.aks_regions

  name                = "${local.name}-${each.key}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  tenant_id           = data.azurerm_client_config.current.tenant_id
  deployer_object_id  = data.azurerm_client_config.current.object_id
  kubernetes_version  = var.aks_kubernetes_version
  node_size           = var.aks_node_size
  max_nodes           = var.aks_max_nodes
  api_allowed_cidrs   = var.aks_api_allowed_cidrs
  subnet_id           = module.network[each.key].aks_subnet_id
  vnet_id             = module.network[each.key].vnet_id
  registry_id         = azurerm_container_registry.this.id
  log_analytics_id    = azurerm_log_analytics_workspace.region[each.key].id
  tags                = local.tags
}

# The release scripts read this. It has no passwords in it.
resource "azurerm_key_vault_secret" "settings" {
  for_each = local.regions

  name         = "release-settings"
  key_vault_id = azurerm_key_vault.region[each.key].id
  content_type = "application/json"
  value        = jsonencode(local.settings[each.key])
}
