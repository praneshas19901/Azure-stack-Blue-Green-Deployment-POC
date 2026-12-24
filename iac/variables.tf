variable "project" {
  description = "Short project name used in resource names. Lower case letters and digits."
  type        = string
  default     = "webapp"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,11}$", var.project))
    error_message = "project must have 2 to 12 lower case letters or digits and start with a letter."
  }
}

variable "environment" {
  description = "Environment name (for example prod, staging)."
  type        = string
  default     = "prod"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,7}$", var.environment))
    error_message = "environment must have 2 to 8 lower case letters or digits and start with a letter."
  }
}

variable "primary_region" {
  description = "First Azure region. Needs availability zones."
  type        = string
  default     = "northeurope"
}

variable "secondary_region" {
  description = "Second Azure region. Needs availability zones."
  type        = string
  default     = "westeurope"

  validation {
    condition     = var.secondary_region != var.primary_region
    error_message = "secondary_region must differ from primary_region."
  }
}

variable "domain_name" {
  description = "Public domain of the website, for example www.example.com."
  type        = string

  validation {
    condition     = var.domain_name == var.dns_zone_name || endswith(var.domain_name, ".${var.dns_zone_name}")
    error_message = "domain_name must be dns_zone_name or a name below it."
  }
}

variable "dns_zone_name" {
  description = "Azure DNS zone that holds domain_name, for example example.com."
  type        = string
}

variable "dns_zone_resource_group" {
  description = "Resource group of the DNS zone."
  type        = string
}

variable "acme_email" {
  description = "Contact address of the Let's Encrypt account."
  type        = string
}

variable "acme_server_url" {
  description = "ACME directory of the certificate authority. Front Door refuses certificates of the Let's Encrypt staging directory."
  type        = string
  default     = "https://acme-v02.api.letsencrypt.org/directory"
}

variable "primary_vnet_cidr" {
  description = "Address space of the network in region 1. A /16."
  type        = string
  default     = "10.10.0.0/16"
}

variable "secondary_vnet_cidr" {
  description = "Address space of the network in region 2. A /16."
  type        = string
  default     = "10.20.0.0/16"
}

# ---------------------------------------------------------------------------
# Compute platform
# ---------------------------------------------------------------------------

variable "compute_platform" {
  description = "Where the containers run in both regions: aca (Azure Container Apps) or aks (Azure Kubernetes Service). It has no default on purpose. In the pipeline, scripts/choose-platform.sh sets it."
  type        = string

  validation {
    condition     = contains(["aca", "aks"], var.compute_platform)
    error_message = "compute_platform must be aca or aks."
  }
}

variable "min_replicas" {
  description = "Minimum containers per color and region. The requirement is 4 or more."
  type        = number
  default     = 4

  validation {
    condition     = var.min_replicas >= 4
    error_message = "min_replicas must be 4 or more."
  }
}

variable "max_replicas" {
  description = "Maximum containers per color and region."
  type        = number
  default     = 12

  validation {
    condition     = var.max_replicas >= var.min_replicas
    error_message = "max_replicas must be greater than or equal to min_replicas."
  }
}

variable "container_cpu" {
  description = "CPU cores per container. Memory is always 2 GiB per core, because Container Apps needs that ratio."
  type        = number
  default     = 0.5

  validation {
    condition     = contains([0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2], var.container_cpu)
    error_message = "container_cpu must be a multiple of 0.25 from 0.25 to 2."
  }
}

variable "cpu_target_utilization" {
  description = "Average CPU percent that triggers scale out."
  type        = number
  default     = 60
}

variable "aks_kubernetes_version" {
  description = "AKS only. Kubernetes minor version. Raise it one version at a time."
  type        = string
  default     = "1.36"
}

variable "aks_node_size" {
  description = "AKS only. Size of the virtual machines."
  type        = string
  default     = "Standard_D4ds_v5"
}

variable "aks_max_nodes" {
  description = "AKS only. Maximum nodes per region. The minimum is 3, one per zone."
  type        = number
  default     = 9
}

variable "aks_api_allowed_cidrs" {
  description = "AKS only. Networks that may reach the Kubernetes API. Empty means every network. Microsoft-hosted agents have changing addresses, so they need that. Microsoft Entra ID still checks every request."
  type        = list(string)
  default     = []
}

# ---------------------------------------------------------------------------
# Edge and gateway
# ---------------------------------------------------------------------------

variable "gateway_allowed_cidrs" {
  description = "Extra networks that may reach both gateway listeners directly, for example an office. They must also send the X-Azure-FDID header, see the README."
  type        = list(string)
  default     = []
}

variable "gateway_max_capacity" {
  description = "Maximum capacity units of each Application Gateway."
  type        = number
  default     = 10
}

# ---------------------------------------------------------------------------
# Database
# ---------------------------------------------------------------------------

variable "db_name" {
  description = "Database name."
  type        = string
  default     = "appdb"
}

variable "db_admin_username" {
  description = "Administrator login. The password is in Key Vault."
  type        = string
  default     = "appadmin"
}

variable "db_password_version" {
  description = "Raise this number to create and apply a new password."
  type        = number
  default     = 1
}

variable "db_version" {
  description = "PostgreSQL major version."
  type        = string
  default     = "17"
}

variable "db_sku" {
  description = "Server size. General Purpose (GP_) or Memory Optimized (MO_), because Burstable servers cannot have replicas. The replica always has the same size."
  type        = string
  default     = "GP_Standard_D2ds_v5"

  validation {
    condition     = can(regex("^(GP|MO)_", var.db_sku))
    error_message = "db_sku must start with GP_ or MO_."
  }
}

variable "db_storage_mb" {
  description = "Storage of each server in MB."
  type        = number
  default     = 131072
}

variable "db_backup_retention_days" {
  description = "Days that a point in time restore can go back."
  type        = number
  default     = 35
}

variable "db_geo_redundant_backup" {
  description = "Copy the backups to the paired region. Azure allows this choice only when the server is created."
  type        = bool
  default     = true
}

# ---------------------------------------------------------------------------
# Redis cache and logs
# ---------------------------------------------------------------------------

variable "cache_sku" {
  description = "Azure Managed Redis size. The number is about the memory in GB."
  type        = string
  default     = "Balanced_B1"
}

variable "cache_ttl_seconds" {
  description = "Default cache time to live for the application."
  type        = number
  default     = 30
}

variable "log_retention_days" {
  description = "Days that Log Analytics keeps the logs."
  type        = number
  default     = 30
}
