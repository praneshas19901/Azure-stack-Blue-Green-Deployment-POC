data "azurerm_client_config" "current" {}

locals {
  name = "${var.project}-${var.environment}"

  # Some Azure names must be unique in the world. This part is always the same
  # for one subscription and one name.
  unique = substr(sha1("${data.azurerm_client_config.current.subscription_id}/${local.name}"), 0, 8)

  regions = {
    primary   = { location = var.primary_region, cidr = var.primary_vnet_cidr, short = "pri" }
    secondary = { location = var.secondary_region, cidr = var.secondary_vnet_cidr, short = "sec" }
  }

  # Port and health path of the application container.
  app_port    = 3000
  health_path = "/health"

  origin_hosts = { for key, region in local.regions : key => "origin-${key}.${var.domain_name}" }

  # Record names are relative to the zone. "@" is the zone itself.
  site_record = var.domain_name == var.dns_zone_name ? "@" : trimsuffix(var.domain_name, ".${var.dns_zone_name}")
  sub_suffix  = local.site_record == "@" ? "" : ".${local.site_record}"

  tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
  }
}

# One resource group per region, so the loss of a region stays in its group,
# and one for the services that have no region.
resource "azurerm_resource_group" "region" {
  for_each = local.regions

  name     = "${local.name}-${each.key}"
  location = each.value.location
  tags     = local.tags
}

resource "azurerm_resource_group" "global" {
  name     = "${local.name}-global"
  location = var.primary_region
  tags     = local.tags
}

resource "azurerm_log_analytics_workspace" "region" {
  for_each = local.regions

  name                = "${local.name}-${each.key}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  retention_in_days   = var.log_retention_days
  tags                = local.tags
}

module "network" {
  source   = "./modules/network"
  for_each = local.regions

  name                = "${local.name}-${each.key}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  cidr                = each.value.cidr
  allowed_cidrs       = var.gateway_allowed_cidrs
  tags                = local.tags
}

# ---------------------------------------------------------------------------
# Container images: one registry with a copy in region 2
# ---------------------------------------------------------------------------

resource "azurerm_container_registry" "this" {
  name                    = "${var.project}${var.environment}${local.unique}"
  resource_group_name     = azurerm_resource_group.global.name
  location                = var.primary_region
  sku                     = "Premium" # needed for the copy in region 2
  admin_enabled           = false
  zone_redundancy_enabled = true
  tags                    = local.tags

  georeplications {
    location                        = var.secondary_region
    zone_redundancy_enabled         = true
    global_endpoint_routing_enabled = true
  }
}

# ---------------------------------------------------------------------------
# Key Vault per region: database password, Redis key, TLS certificate and the
# settings that the release scripts read
# ---------------------------------------------------------------------------

resource "azurerm_key_vault" "region" {
  for_each = local.regions

  name                       = "kv-${local.unique}-${each.value.short}"
  resource_group_name        = azurerm_resource_group.region[each.key].name
  location                   = each.value.location
  tenant_id                  = data.azurerm_client_config.current.tenant_id
  sku_name                   = "standard"
  rbac_authorization_enabled = true
  purge_protection_enabled   = true
  soft_delete_retention_days = 30
  tags                       = local.tags
}

# The identity of the containers. It may pull images and read secrets.
resource "azurerm_user_assigned_identity" "app" {
  for_each = local.regions

  name                = "${local.name}-${each.key}-app"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  tags                = local.tags
}

resource "azurerm_role_assignment" "app_pull" {
  for_each = local.regions

  scope                = azurerm_container_registry.this.id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.app[each.key].principal_id
  principal_type       = "ServicePrincipal"
}

resource "azurerm_role_assignment" "app_secrets" {
  for_each = local.regions

  scope                = azurerm_key_vault.region[each.key].id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.app[each.key].principal_id
  principal_type       = "ServicePrincipal"
}

# ---------------------------------------------------------------------------
# Database password
# It goes through ephemeral values and write-only arguments, so it is not in the
# Terraform state or in the plan.
# ---------------------------------------------------------------------------

ephemeral "random_password" "db" {
  length  = 32
  special = false
}

resource "azurerm_key_vault_secret" "db_password" {
  name             = "db-password"
  key_vault_id     = azurerm_key_vault.region["primary"].id
  value_wo         = ephemeral.random_password.db.result
  value_wo_version = var.db_password_version
}

# Read the stored password back, so a repeated apply after an error uses the
# same password everywhere.
ephemeral "azurerm_key_vault_secret" "db_password" {
  name         = azurerm_key_vault_secret.db_password.name
  key_vault_id = azurerm_key_vault_secret.db_password.key_vault_id
}

resource "azurerm_key_vault_secret" "db_password_secondary" {
  name             = "db-password"
  key_vault_id     = azurerm_key_vault.region["secondary"].id
  value_wo         = ephemeral.azurerm_key_vault_secret.db_password.value
  value_wo_version = var.db_password_version
}

module "database" {
  source = "./modules/database"

  name                     = "${local.name}-${local.unique}"
  database_name            = var.db_name
  admin_username           = var.db_admin_username
  admin_password           = ephemeral.azurerm_key_vault_secret.db_password.value
  admin_password_version   = var.db_password_version
  postgresql_version       = var.db_version
  sku_name                 = var.db_sku
  storage_mb               = var.db_storage_mb
  backup_retention_days    = var.db_backup_retention_days
  geo_redundant_backup     = var.db_geo_redundant_backup
  primary_resource_group   = azurerm_resource_group.region["primary"].name
  primary_location         = var.primary_region
  secondary_resource_group = azurerm_resource_group.region["secondary"].name
  secondary_location       = var.secondary_region
  tags                     = local.tags
  networks = {
    for key, region in local.regions : key => {
      resource_group = azurerm_resource_group.region[key].name
      location       = region.location
      subnet_id      = module.network[key].endpoints_subnet_id
      vnet_id        = module.network[key].vnet_id
    }
  }
}

# ---------------------------------------------------------------------------
# Redis cache, one per region
# ---------------------------------------------------------------------------

module "cache" {
  source   = "./modules/cache"
  for_each = local.regions

  name                = "${local.name}-${local.unique}-${each.value.short}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  sku_name            = var.cache_sku
  subnet_id           = module.network[each.key].endpoints_subnet_id
  vnet_id             = module.network[each.key].vnet_id
  key_vault_id        = azurerm_key_vault.region[each.key].id
  tags                = local.tags
}

# ---------------------------------------------------------------------------
# Certificate of the Application Gateways
# Front Door needs a certificate of a public authority on its origins. It makes
# the certificate of the public site name by itself.
# ---------------------------------------------------------------------------

resource "acme_registration" "this" {
  email_address = var.acme_email
}

resource "acme_certificate" "gateway" {
  account_key_pem           = acme_registration.this.account_key_pem
  common_name               = var.domain_name
  subject_alternative_names = values(local.origin_hosts)
  min_days_remaining        = 30

  dns_challenge {
    provider = "azuredns"

    config = {
      AZURE_AUTH_METHOD     = "cli" # the pipeline task has signed in the CLI
      AZURE_SUBSCRIPTION_ID = data.azurerm_client_config.current.subscription_id
      AZURE_RESOURCE_GROUP  = var.dns_zone_resource_group
      AZURE_ZONE_NAME       = var.dns_zone_name
    }
  }
}

resource "azurerm_key_vault_certificate" "gateway" {
  for_each = local.regions

  name         = "gateway"
  key_vault_id = azurerm_key_vault.region[each.key].id

  certificate {
    contents = acme_certificate.gateway.certificate_p12
    password = ""
  }
}

# ---------------------------------------------------------------------------
# Static pages, gateway and edge
# ---------------------------------------------------------------------------

module "site" {
  source   = "./modules/site"
  for_each = local.regions

  name                = "st${local.unique}${each.value.short}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  maintenance_page    = "${path.root}/../maintenance/index.html"
  error_page          = "${path.root}/../app/error.html"
  tags                = local.tags
}

resource "azurerm_cdn_frontdoor_profile" "this" {
  name                = local.name
  resource_group_name = azurerm_resource_group.global.name
  sku_name            = "Premium_AzureFrontDoor" # needed for the managed WAF rules
  tags                = local.tags
}

module "gateway" {
  source   = "./modules/gateway"
  for_each = local.regions

  name                = "${local.name}-${each.key}"
  resource_group_name = azurerm_resource_group.region[each.key].name
  location            = each.value.location
  subnet_id           = module.network[each.key].gateway_subnet_id
  key_vault_id        = azurerm_key_vault.region[each.key].id
  certificate_id      = azurerm_key_vault_certificate.gateway[each.key].versionless_secret_id
  front_door_id       = azurerm_cdn_frontdoor_profile.this.resource_guid
  max_capacity        = var.gateway_max_capacity
  backends            = local.backends[each.key]
  health_path         = local.health_path
  maintenance_host    = module.site[each.key].host
  error_page_url      = module.site[each.key].error_page_url
  log_analytics_id    = azurerm_log_analytics_workspace.region[each.key].id
  tags                = merge(local.tags, { compute-platform = var.compute_platform })
}

module "edge" {
  source = "./modules/edge"

  name                    = local.name
  resource_group_name     = azurerm_resource_group.global.name
  profile_id              = azurerm_cdn_frontdoor_profile.this.id
  endpoint_name           = "${local.name}-${local.unique}"
  domain_name             = var.domain_name
  dns_zone_id             = "/subscriptions/${data.azurerm_client_config.current.subscription_id}/resourceGroups/${var.dns_zone_resource_group}/providers/Microsoft.Network/dnsZones/${var.dns_zone_name}"
  dns_zone_name           = var.dns_zone_name
  dns_zone_resource_group = var.dns_zone_resource_group
  site_record             = local.site_record
  sub_suffix              = local.sub_suffix
  health_path             = local.health_path
  gateway_origins         = local.origin_hosts
  static_origins          = { for key, site in module.site : key => site.host }
  log_analytics_id        = azurerm_log_analytics_workspace.region["primary"].id
  tags                    = local.tags

  # The names of the gateways must exist before Front Door uses them.
  depends_on = [azurerm_dns_a_record.origin]
}

resource "azurerm_dns_a_record" "origin" {
  for_each = local.regions

  name                = "origin-${each.key}${local.sub_suffix}"
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group
  ttl                 = 300
  records             = [module.gateway[each.key].public_ip]
}
