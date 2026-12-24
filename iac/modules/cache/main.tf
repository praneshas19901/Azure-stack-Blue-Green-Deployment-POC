# Azure Managed Redis. High availability keeps a copy of the data in another
# zone. The cache is not critical state: if it fails, the app reads PostgreSQL.
resource "azurerm_managed_redis" "this" {
  name                      = var.name
  resource_group_name       = var.resource_group_name
  location                  = var.location
  sku_name                  = var.sku_name
  high_availability_enabled = true
  public_network_access     = "Disabled"
  tags                      = var.tags

  default_database {
    client_protocol = "Encrypted"
    # One endpoint for every key. The small client in app/cache.js does not
    # follow cluster redirects.
    clustering_policy                  = "EnterpriseCluster"
    eviction_policy                    = "AllKeysLRU"
    access_keys_authentication_enabled = true
  }
}

resource "azurerm_key_vault_secret" "key" {
  name         = "redis-key"
  key_vault_id = var.key_vault_id
  value        = azurerm_managed_redis.this.default_database[0].primary_access_key
}

resource "azurerm_private_dns_zone" "this" {
  name                = "privatelink.redis.azure.net"
  resource_group_name = var.resource_group_name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "this" {
  name                = "redis"
  private_dns_zone_id = azurerm_private_dns_zone.this.id
  virtual_network_id  = var.vnet_id
  tags                = var.tags
}

resource "azurerm_private_endpoint" "this" {
  name                = "${var.name}-redis"
  resource_group_name = var.resource_group_name
  location            = var.location
  subnet_id           = var.subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "redis"
    private_connection_resource_id = azurerm_managed_redis.this.id
    subresource_names              = ["redisEnterprise"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "redis"
    private_dns_zone_ids = [azurerm_private_dns_zone.this.id]
  }
}
