# Azure Front Door: CDN, TLS, WAF and the failover between the regions.
resource "azurerm_cdn_frontdoor_endpoint" "this" {
  name                     = var.endpoint_name
  cdn_frontdoor_profile_id = var.profile_id
  tags                     = var.tags
}

# Front Door sends every request, whatever its method, to the healthy origin
# with the lowest priority number:
#   1, 2  Application Gateway of region 1 and region 2
#   3, 4  static error page, when no gateway answers
resource "azurerm_cdn_frontdoor_origin_group" "this" {
  name                     = "regions"
  cdn_frontdoor_profile_id = var.profile_id
  session_affinity_enabled = false

  load_balancing {
    sample_size                 = 4
    successful_samples_required = 3
  }

  health_probe {
    interval_in_seconds = 30
    path                = var.health_path
    protocol            = "Https"
    request_type        = "GET"
  }
}

locals {
  origins = {
    primary          = { host = var.gateway_origins.primary, priority = 1 }
    secondary        = { host = var.gateway_origins.secondary, priority = 2 }
    static-secondary = { host = var.static_origins.secondary, priority = 3 }
    static-primary   = { host = var.static_origins.primary, priority = 4 }
  }
}

resource "azurerm_cdn_frontdoor_origin" "this" {
  for_each = local.origins

  name                           = each.key
  cdn_frontdoor_origin_group_id  = azurerm_cdn_frontdoor_origin_group.this.id
  host_name                      = each.value.host
  origin_host_header             = each.value.host
  certificate_name_check_enabled = true
  priority                       = each.value.priority
  weight                         = 1000
  enabled                        = true
}

# ---------------------------------------------------------------------------
# Site name. Front Door creates and renews its certificate.
# ---------------------------------------------------------------------------

resource "azurerm_cdn_frontdoor_custom_domain" "this" {
  name                     = replace(var.domain_name, ".", "-")
  cdn_frontdoor_profile_id = var.profile_id
  dns_zone_id              = var.dns_zone_id
  host_name                = var.domain_name

  tls {
    certificate_type = "ManagedCertificate"
    minimum_version  = "TLS12"
  }
}

resource "azurerm_dns_txt_record" "validation" {
  name                = "_dnsauth${var.sub_suffix}"
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group
  ttl                 = 3600

  record {
    value = azurerm_cdn_frontdoor_custom_domain.this.validation_token
  }
}

resource "azurerm_dns_a_record" "site" {
  name                = var.site_record
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group
  ttl                 = 300
  target_resource_id  = azurerm_cdn_frontdoor_endpoint.this.id

  depends_on = [azurerm_cdn_frontdoor_route.pages]
}

resource "azurerm_dns_aaaa_record" "site" {
  name                = var.site_record
  zone_name           = var.dns_zone_name
  resource_group_name = var.dns_zone_resource_group
  ttl                 = 300
  target_resource_id  = azurerm_cdn_frontdoor_endpoint.this.id

  depends_on = [azurerm_cdn_frontdoor_route.pages]
}

# ---------------------------------------------------------------------------
# Routes
# ---------------------------------------------------------------------------

# Front Door keeps a response only as long as its Cache-Control header allows.
resource "azurerm_cdn_frontdoor_route" "pages" {
  name                            = "pages"
  cdn_frontdoor_endpoint_id       = azurerm_cdn_frontdoor_endpoint.this.id
  cdn_frontdoor_origin_group_id   = azurerm_cdn_frontdoor_origin_group.this.id
  cdn_frontdoor_origin_ids        = [for origin in azurerm_cdn_frontdoor_origin.this : origin.id]
  cdn_frontdoor_custom_domain_ids = [azurerm_cdn_frontdoor_custom_domain.this.id]
  patterns_to_match               = ["/*"]
  supported_protocols             = ["Http", "Https"]
  https_redirect_enabled          = true
  forwarding_protocol             = "HttpsOnly"
  link_to_default_domain          = false

  cache {
    query_string_caching_behavior = "UseQueryString"
    compression_enabled           = true
    content_types_to_compress     = ["application/javascript", "application/json", "image/svg+xml", "text/css", "text/html", "text/plain"]
  }
}

resource "azurerm_cdn_frontdoor_route" "api" {
  name                            = "api"
  cdn_frontdoor_endpoint_id       = azurerm_cdn_frontdoor_endpoint.this.id
  cdn_frontdoor_origin_group_id   = azurerm_cdn_frontdoor_origin_group.this.id
  cdn_frontdoor_origin_ids        = [for origin in azurerm_cdn_frontdoor_origin.this : origin.id]
  cdn_frontdoor_custom_domain_ids = [azurerm_cdn_frontdoor_custom_domain.this.id]
  patterns_to_match               = ["/api/*"]
  supported_protocols             = ["Http", "Https"]
  https_redirect_enabled          = true
  forwarding_protocol             = "HttpsOnly"
  link_to_default_domain          = false
}

# ---------------------------------------------------------------------------
# WAF at the edge
# ---------------------------------------------------------------------------

resource "azurerm_cdn_frontdoor_firewall_policy" "this" {
  name                = "${replace(var.name, "-", "")}edge"
  resource_group_name = var.resource_group_name
  sku_name            = "Premium_AzureFrontDoor"
  enabled             = true
  mode                = "Prevention"
  tags                = var.tags

  custom_block_response_status_code = 403
  custom_block_response_body        = base64encode("<!DOCTYPE html><html lang=\"en\"><title>Request blocked</title><h1>Something went wrong</h1><p>The website could not accept this request.</p></html>")

  managed_rule {
    type    = "Microsoft_DefaultRuleSet"
    version = "2.1"
    action  = "Block"
  }

  managed_rule {
    type    = "Microsoft_BotManagerRuleSet"
    version = "1.1"
    action  = "Block"
  }
}

resource "azurerm_cdn_frontdoor_security_policy" "this" {
  name                     = "waf"
  cdn_frontdoor_profile_id = var.profile_id

  security_policies {
    firewall {
      cdn_frontdoor_firewall_policy_id = azurerm_cdn_frontdoor_firewall_policy.this.id

      association {
        patterns_to_match = ["/*"]

        domain {
          cdn_frontdoor_domain_id = azurerm_cdn_frontdoor_custom_domain.this.id
        }
      }
    }
  }
}

resource "azurerm_monitor_diagnostic_setting" "edge" {
  name                       = "logs"
  target_resource_id         = var.profile_id
  log_analytics_workspace_id = var.log_analytics_id

  enabled_log {
    category = "FrontDoorAccessLog"
  }

  enabled_log {
    category = "FrontDoorWebApplicationFirewallLog"
  }
}
