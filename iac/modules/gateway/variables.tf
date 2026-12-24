variable "backends" {
  description = "Protocol, port and addresses of blue and green."
  type = object({
    protocol = string
    port     = number
    blue     = object({ fqdns = list(string), ips = list(string) })
    green    = object({ fqdns = list(string), ips = list(string) })
  })
}

variable "certificate_id" {
  type = string
}

variable "error_page_url" {
  type = string
}

variable "front_door_id" {
  type = string
}

variable "health_path" {
  type = string
}

variable "key_vault_id" {
  type = string
}

variable "location" {
  type = string
}

variable "log_analytics_id" {
  type = string
}

variable "maintenance_host" {
  type = string
}

variable "max_capacity" {
  type = number
}

variable "name" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "subnet_id" {
  type = string
}

variable "tags" {
  type = map(string)
}
