output "nodes" {
  description = "k3s nodes for the Ansible inventory."
  value = [
    for name, n in var.nodes : {
      name = name
      ip   = n.ip
      role = n.role
    }
  ]
}
