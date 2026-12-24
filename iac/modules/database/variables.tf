variable "admin_password" {
  description = "Not stored in the state."
  type        = string
  ephemeral   = true
  sensitive   = true
}

variable "admin_password_version" {
  type = number
}

variable "admin_username" {
  type = string
}

variable "backup_retention_days" {
  type = number
}

variable "database_name" {
  type = string
}

variable "geo_redundant_backup" {
  type = bool
}

variable "name" {
  type = string
}

variable "networks" {
  description = "Networks that get a private endpoint to both servers."
  type = map(object({
    resource_group = string
    location       = string
    subnet_id      = string
    vnet_id        = string
  }))
}

variable "postgresql_version" {
  type = string
}

variable "primary_location" {
  type = string
}

variable "primary_resource_group" {
  type = string
}

variable "secondary_location" {
  type = string
}

variable "secondary_resource_group" {
  type = string
}

variable "sku_name" {
  type = string
}

variable "storage_mb" {
  type = number
}

variable "tags" {
  type = map(string)
}
