variable "dns_zone_id" {
  type = string
}

variable "dns_zone_name" {
  type = string
}

variable "dns_zone_resource_group" {
  type = string
}

variable "domain_name" {
  type = string
}

variable "endpoint_name" {
  type = string
}

variable "gateway_origins" {
  description = "Host name of the gateway in each region."
  type        = object({ primary = string, secondary = string })
}

variable "health_path" {
  type = string
}

variable "log_analytics_id" {
  type = string
}

variable "name" {
  type = string
}

variable "profile_id" {
  type = string
}

variable "resource_group_name" {
  type = string
}

variable "site_record" {
  type = string
}

variable "static_origins" {
  description = "Host name of the static website in each region."
  type        = object({ primary = string, secondary = string })
}

variable "sub_suffix" {
  type = string
}

variable "tags" {
  type = map(string)
}
