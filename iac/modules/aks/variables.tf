variable "api_allowed_cidrs" {
  type = list(string)
}

variable "deployer_object_id" {
  type = string
}

variable "kubernetes_version" {
  type = string
}

variable "location" {
  type = string
}

variable "log_analytics_id" {
  type = string
}

variable "max_nodes" {
  type = number
}

variable "name" {
  type = string
}

variable "node_size" {
  type = string
}

variable "registry_id" {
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

variable "tenant_id" {
  type = string
}

variable "vnet_id" {
  type = string
}
