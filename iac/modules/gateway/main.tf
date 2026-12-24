resource "azurerm_public_ip" "this" {
  name                = "${var.name}-gateway"
  resource_group_name = var.resource_group_name
  location            = var.location
  allocation_method   = "Static"
  sku                 = "Standard"
  zones               = ["1", "2", "3"]
  tags                = var.tags
}

# The gateway reads its certificate from Key Vault and looks for a new version
# by itself every few hours.
resource "azurerm_user_assigned_identity" "this" {
  name                = "${var.name}-gateway"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = var.tags
}

resource "azurerm_role_assignment" "certificate" {
  scope                = var.key_vault_id
  role_definition_name = "Key Vault Secrets User"
  principal_id         = azurerm_user_assigned_identity.this.principal_id
  principal_type       = "ServicePrincipal"
}

# ---------------------------------------------------------------------------
# WAF
# The network rules allow Front Door, but that is every Front Door in Azure. The
# first two rules allow only ours. The health path is open, because the health
# checks of Front Door may not send the header.
# ---------------------------------------------------------------------------

resource "azurerm_web_application_firewall_policy" "this" {
  name                = "${var.name}-waf"
  resource_group_name = var.resource_group_name
  location            = var.location
  tags                = var.tags

  policy_settings {
    enabled = true
    mode    = "Prevention"
  }

  custom_rules {
    name      = "NoFrontDoorHeader"
    priority  = 1
    rule_type = "MatchRule"
    action    = "Block"

    match_conditions {
      match_variables {
        variable_name = "RequestHeaders"
        selector      = "X-Azure-FDID"
      }
      operator           = "Any"
      negation_condition = true
    }

    match_conditions {
      match_variables {
        variable_name = "RequestUri"
      }
      operator           = "Equal"
      negation_condition = true
      match_values       = [var.health_path]
    }
  }

  custom_rules {
    name      = "OtherFrontDoor"
    priority  = 2
    rule_type = "MatchRule"
    action    = "Block"

    match_conditions {
      match_variables {
        variable_name = "RequestHeaders"
        selector      = "X-Azure-FDID"
      }
      operator           = "Equal"
      negation_condition = true
      match_values       = [var.front_door_id]
    }

    match_conditions {
      match_variables {
        variable_name = "RequestUri"
      }
      operator           = "Equal"
      negation_condition = true
      match_values       = [var.health_path]
    }
  }

  managed_rules {
    managed_rule_set {
      type    = "Microsoft_DefaultRuleSet"
      version = "2.1"
    }
  }
}

# ---------------------------------------------------------------------------
# Gateway
#   443   production listener -> live color, or the maintenance page
#   8443  test listener       -> standby color
#
# Terraform creates it with blue live and green standby. From then on the
# scripts own the two routing rules, so an apply never moves traffic. The Azure
# provider sends only changed parts of a gateway, so the ignored rules stay as
# they are.
# ---------------------------------------------------------------------------

resource "azurerm_application_gateway" "this" {
  name                = "${var.name}-gateway"
  resource_group_name = var.resource_group_name
  location            = var.location
  zones               = ["1", "2", "3"]
  http2_enabled       = true
  firewall_policy_id  = azurerm_web_application_firewall_policy.this.id
  tags                = var.tags

  sku {
    name = "WAF_v2"
    tier = "WAF_v2"
  }

  autoscale_configuration {
    min_capacity = 2
    max_capacity = var.max_capacity
  }

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.this.id]
  }

  gateway_ip_configuration {
    name      = "gateway"
    subnet_id = var.subnet_id
  }

  frontend_ip_configuration {
    name                 = "public"
    public_ip_address_id = azurerm_public_ip.this.id
  }

  frontend_port {
    name = "prod"
    port = 443
  }

  frontend_port {
    name = "test"
    port = 8443
  }

  ssl_certificate {
    name                = "gateway"
    key_vault_secret_id = var.certificate_id
  }

  ssl_policy {
    policy_type = "Predefined"
    policy_name = "AppGwSslPolicy20220101S"
  }

  dynamic "http_listener" {
    for_each = ["prod", "test"]

    content {
      name                           = http_listener.value
      frontend_ip_configuration_name = "public"
      frontend_port_name             = http_listener.value
      protocol                       = "Https"
      ssl_certificate_name           = "gateway"
    }
  }

  backend_address_pool {
    name         = "blue"
    fqdns        = var.backends.blue.fqdns
    ip_addresses = var.backends.blue.ips
  }

  backend_address_pool {
    name         = "green"
    fqdns        = var.backends.green.fqdns
    ip_addresses = var.backends.green.ips
  }

  backend_address_pool {
    name  = "maintenance"
    fqdns = [var.maintenance_host]
  }

  backend_http_settings {
    name                                = "app"
    protocol                            = var.backends.protocol
    port                                = var.backends.port
    cookie_based_affinity               = "Disabled"
    request_timeout                     = 30
    pick_host_name_from_backend_address = true
    probe_name                          = "app"

    connection_draining {
      enabled           = true
      drain_timeout_sec = 30
    }
  }

  backend_http_settings {
    name                                = "maintenance"
    protocol                            = "Https"
    port                                = 443
    cookie_based_affinity               = "Disabled"
    request_timeout                     = 20
    pick_host_name_from_backend_address = true
    probe_name                          = "maintenance"
  }

  probe {
    name                                      = "app"
    protocol                                  = var.backends.protocol
    path                                      = var.health_path
    interval                                  = 10
    timeout                                   = 5
    unhealthy_threshold                       = 3
    pick_host_name_from_backend_http_settings = true

    match {
      status_code = ["200"]
    }
  }

  probe {
    name                                      = "maintenance"
    protocol                                  = "Https"
    path                                      = "/maintenance.html"
    interval                                  = 30
    timeout                                   = 10
    unhealthy_threshold                       = 3
    pick_host_name_from_backend_http_settings = true

    match {
      status_code = ["200"]
    }
  }

  # Every path shows the same page.
  rewrite_rule_set {
    name = "maintenance"

    rewrite_rule {
      name          = "one-page"
      rule_sequence = 100

      url {
        path    = "/maintenance.html"
        reroute = false
      }
    }
  }

  request_routing_rule {
    name                       = "prod"
    priority                   = 100
    rule_type                  = "Basic"
    http_listener_name         = "prod"
    backend_address_pool_name  = "blue"
    backend_http_settings_name = "app"
  }

  request_routing_rule {
    name                       = "test"
    priority                   = 110
    rule_type                  = "Basic"
    http_listener_name         = "test"
    backend_address_pool_name  = "green"
    backend_http_settings_name = "app"
  }

  # Errors that the gateway makes itself. The application redirects its own.
  dynamic "custom_error_configuration" {
    for_each = [400, 403, 405, 408, 500, 502, 503, 504]

    content {
      status_code           = "HttpStatus${custom_error_configuration.value}"
      custom_error_page_url = var.error_page_url
    }
  }

  lifecycle {
    ignore_changes = [
      request_routing_rule,
      tags["release-previous"], # the scripts remember the old release here
    ]
  }

  depends_on = [azurerm_role_assignment.certificate]
}

resource "azurerm_monitor_diagnostic_setting" "gateway" {
  name                       = "logs"
  target_resource_id         = azurerm_application_gateway.this.id
  log_analytics_workspace_id = var.log_analytics_id

  enabled_log {
    category = "ApplicationGatewayAccessLog"
  }

  enabled_log {
    category = "ApplicationGatewayFirewallLog"
  }
}
