output "cluster_name" {
  value = azurerm_kubernetes_cluster.this.name

  depends_on = [
    azurerm_role_assignment.deployer,
    azurerm_role_assignment.pull,
  ]
}
