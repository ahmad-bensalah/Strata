locals {
  tags = {
    project    = "strata"
    managed-by = "opentofu"
  }
}

# Proxmox VE installs on Debian 12, and the zone has no Debian template: register the official cloud image.
resource "cloudstack_template" "debian12" {
  name                    = "strata-debian-12"
  display_text            = "Debian 12 generic cloud image (strata)"
  format                  = "QCOW2"
  hypervisor              = "KVM"
  os_type                 = "Debian GNU/Linux 12 (64-bit)"
  url                     = var.debian_image_url
  zone                    = var.zone
  is_extractable          = false
  is_featured             = false
  is_public               = false
  password_enabled        = false
  is_dynamically_scalable = false
  is_ready_timeout        = 1800
  tags                    = local.tags

  lifecycle {
    # The provider reads template tags back empty and then fails to re-add them (v0.7.0).
    ignore_changes = [tags]
  }
}

resource "cloudstack_instance" "pve" {
  name             = var.host_name
  display_name     = var.host_name
  zone             = var.zone
  service_offering = var.service_offering
  template         = cloudstack_template.debian12.id
  network_id       = var.network_id
  root_disk_size   = var.root_disk_gib
  expunge          = true
  tags             = local.tags

  details = {
    cpuNumber = tostring(var.cpu)
    cpuSpeed  = tostring(var.cpu_speed_mhz)
    memory    = tostring(var.memory_mib)
  }

  user_data = base64encode(templatefile("${path.module}/cloud-init.yaml.tftpl", {
    hostname   = var.host_name
    admin_user = var.admin_user
    ssh_key    = trimspace(file(pathexpand(var.ssh_public_key_file)))
  }))

  lifecycle {
    # cloud-init runs once; a changed file must not recreate a configured host.
    ignore_changes = [user_data]
  }
}
