output "pve_ip" {
  description = "Address of the Proxmox host on the CloudStack network."
  value       = cloudstack_instance.pve.ip_address
}

output "pve_name" {
  value = cloudstack_instance.pve.name
}

output "admin_user" {
  value = var.admin_user
}

output "template_id" {
  value = cloudstack_template.debian12.id
}
