# Address plan of a /16:
#   x.x.0.0/24  Application Gateway
#   x.x.1.0/24  private endpoints (PostgreSQL, Redis)
#   x.x.2.0/28  internal load balancer addresses of AKS
#   x.x.4.0/23  Container Apps environment
#   x.x.8.0/22  AKS nodes
locals {
  gateway_cidr = cidrsubnet(var.cidr, 8, 0)
  ingress_cidr = cidrsubnet(var.cidr, 12, 32)
}

resource "azurerm_virtual_network" "this" {
  name                = var.name
  resource_group_name = var.resource_group_name
  location            = var.location
  address_space       = [var.cidr]
  tags                = var.tags
}

resource "azurerm_subnet" "gateway" {
  name                 = "gateway"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [local.gateway_cidr]
}

resource "azurerm_subnet" "endpoints" {
  name                 = "endpoints"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [cidrsubnet(var.cidr, 8, 1)]
}

resource "azurerm_subnet" "ingress" {
  name                 = "aks-ingress"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [local.ingress_cidr]
}

resource "azurerm_subnet" "aca" {
  name                 = "container-apps"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [cidrsubnet(var.cidr, 7, 2)]

  delegation {
    name = "container-apps"

    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_subnet" "aks" {
  name                 = "aks-nodes"
  resource_group_name  = var.resource_group_name
  virtual_network_name = azurerm_virtual_network.this.name
  address_prefixes     = [cidrsubnet(var.cidr, 6, 2)]
}

# ---------------------------------------------------------------------------
# Who can reach the gateway. Rules are separate resources, so Terraform does not
# remove the short lived rule that a release job adds for its agent.
# ---------------------------------------------------------------------------

resource "azurerm_network_security_group" "gateway" {
  name                = "${var.name}-gateway"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = var.tags
}

locals {
  rules = {
    front-door = { priority = 100, access = "Allow", source = "AzureFrontDoor.Backend", port = "443" }
    # Azure needs these two for the gateway itself.
    gateway-manager = { priority = 110, access = "Allow", source = "GatewayManager", port = "65200-65535" }
    load-balancer   = { priority = 120, access = "Allow", source = "AzureLoadBalancer", port = "*" }
    deny-internet   = { priority = 4000, access = "Deny", source = "Internet", port = "*" }
  }
}

resource "azurerm_network_security_rule" "gateway" {
  for_each = local.rules

  name                        = each.key
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.gateway.name
  priority                    = each.value.priority
  direction                   = "Inbound"
  access                      = each.value.access
  protocol                    = each.key == "load-balancer" || each.key == "deny-internet" ? "*" : "Tcp"
  source_address_prefix       = each.value.source
  source_port_range           = "*"
  destination_address_prefix  = "*"
  destination_port_range      = each.value.port
}

resource "azurerm_network_security_rule" "allowed" {
  count = length(var.allowed_cidrs) > 0 ? 1 : 0

  name                        = "allowed-networks"
  resource_group_name         = var.resource_group_name
  network_security_group_name = azurerm_network_security_group.gateway.name
  priority                    = 130
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_address_prefixes     = var.allowed_cidrs
  source_port_range           = "*"
  destination_address_prefix  = "*"
  destination_port_ranges     = ["443", "8443"]
}

resource "azurerm_subnet_network_security_group_association" "gateway" {
  subnet_id                 = azurerm_subnet.gateway.id
  network_security_group_id = azurerm_network_security_group.gateway.id

  # The group without these rules would cut off a running gateway.
  depends_on = [azurerm_network_security_rule.gateway]
}
