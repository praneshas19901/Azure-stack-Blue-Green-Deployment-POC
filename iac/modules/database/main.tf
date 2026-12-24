# PostgreSQL Flexible Server: a primary in region 1 with a standby in another
# zone, and a read replica in region 2.
#
# Both servers have a private endpoint in both networks. So each region reaches
# the primary, wherever it is, and the networks need no peering.

locals {
  zone_name = "privatelink.postgres.database.azure.com"

  servers = {
    primary   = azurerm_postgresql_flexible_server.primary
    secondary = azurerm_postgresql_flexible_server.replica
  }

  # "<network>-<server>"
  endpoints = {
    for pair in setproduct(["primary", "secondary"], ["primary", "secondary"]) :
    "${pair[0]}-${pair[1]}" => { network = pair[0], server = pair[1] }
  }
}

resource "azurerm_postgresql_flexible_server" "primary" {
  name                              = "${var.name}-pri"
  resource_group_name               = var.primary_resource_group
  location                          = var.primary_location
  version                           = var.postgresql_version
  sku_name                          = var.sku_name
  storage_mb                        = var.storage_mb
  auto_grow_enabled                 = true
  administrator_login               = var.admin_username
  administrator_password_wo         = var.admin_password
  administrator_password_wo_version = var.admin_password_version
  backup_retention_days             = var.backup_retention_days
  geo_redundant_backup_enabled      = var.geo_redundant_backup
  public_network_access_enabled     = false
  tags                              = var.tags

  # A commit waits for the standby in the other zone.
  high_availability {
    mode = "ZoneRedundant"
  }

  lifecycle {
    prevent_destroy = true
    # A promotion swaps the roles of the two servers and moves the standby.
    # scripts/db-failover.sh owns both. Terraform must not undo it.
    ignore_changes = [create_mode, high_availability, replication_role, source_server_id, zone]
  }
}

resource "azurerm_postgresql_flexible_server" "replica" {
  name                          = "${var.name}-sec"
  resource_group_name           = var.secondary_resource_group
  location                      = var.secondary_location
  create_mode                   = "Replica"
  source_server_id              = azurerm_postgresql_flexible_server.primary.id
  version                       = var.postgresql_version
  sku_name                      = var.sku_name
  storage_mb                    = var.storage_mb
  auto_grow_enabled             = true
  public_network_access_enabled = false
  tags                          = var.tags

  lifecycle {
    prevent_destroy = true
    ignore_changes = [
      administrator_login, backup_retention_days, create_mode, geo_redundant_backup_enabled,
      high_availability, replication_role, source_server_id, zone,
    ]
  }

  depends_on = [
    azurerm_postgresql_flexible_server_configuration.synchronous_commit,
    azurerm_postgresql_flexible_server_database.this,
  ]
}

resource "azurerm_postgresql_flexible_server_database" "this" {
  name      = var.database_name
  server_id = azurerm_postgresql_flexible_server.primary.id
  charset   = "UTF8"
  collation = "en_US.utf8"

  lifecycle {
    prevent_destroy = true
  }
}

resource "azurerm_postgresql_flexible_server_configuration" "synchronous_commit" {
  name      = "synchronous_commit"
  server_id = azurerm_postgresql_flexible_server.primary.id
  value     = "on"
}

# <name>.writer.postgres.database.azure.com always points at the primary. A
# promotion that swaps the roles needs it.
resource "azurerm_postgresql_flexible_server_virtual_endpoint" "this" {
  name              = var.name
  source_server_id  = azurerm_postgresql_flexible_server.primary.id
  replica_server_id = azurerm_postgresql_flexible_server.replica.id
  type              = "ReadWrite"

  lifecycle {
    ignore_changes = [source_server_id, replica_server_id]
  }
}

# ---------------------------------------------------------------------------
# Private endpoints. The DNS zone is separate in each region, so each network
# gets its own addresses.
# ---------------------------------------------------------------------------

resource "azurerm_private_dns_zone" "this" {
  for_each = var.networks

  name                = local.zone_name
  resource_group_name = each.value.resource_group
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "this" {
  for_each = var.networks

  name                = "postgres"
  private_dns_zone_id = azurerm_private_dns_zone.this[each.key].id
  virtual_network_id  = each.value.vnet_id
  tags                = var.tags
}

resource "azurerm_private_endpoint" "this" {
  for_each = local.endpoints

  name                = "${var.name}-${each.value.network}-to-${each.value.server}"
  resource_group_name = var.networks[each.value.network].resource_group
  location            = var.networks[each.value.network].location
  subnet_id           = var.networks[each.value.network].subnet_id
  tags                = var.tags

  private_service_connection {
    name                           = "postgres"
    private_connection_resource_id = local.servers[each.value.server].id
    subresource_names              = ["postgresqlServer"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "postgres"
    private_dns_zone_ids = [azurerm_private_dns_zone.this[each.value.network].id]
  }
}
