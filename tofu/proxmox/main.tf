locals {
  ssh_key = trimspace(file(pathexpand(var.ssh_public_key_file)))
}

# Downloaded by Proxmox itself into the "import" content of the datastore (Proxmox VE 8.4+).
resource "proxmox_download_file" "debian12" {
  node_name          = var.pve_node
  datastore_id       = var.datastore
  content_type       = "import"
  file_name          = "debian-12-genericcloud-amd64.qcow2"
  url                = var.image_url
  checksum           = var.image_sha512
  checksum_algorithm = "sha512"
  overwrite          = false
}

resource "proxmox_virtual_environment_vm" "node" {
  for_each = var.nodes

  name        = each.key
  description = "k3s ${each.value.role == "k3s_server" ? "server" : "agent"}, managed by OpenTofu (strata)"
  node_name   = var.pve_node
  vm_id       = each.value.vm_id
  tags        = ["strata", "k3s", replace(each.value.role, "_", "-")]
  on_boot     = true
  started     = true

  # Debian's generic cloud image has no guest agent; addresses are static, so none is needed.
  agent {
    enabled = false
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory
    floating  = 0
  }

  operating_system {
    type = "l26"
  }

  serial_device {}

  disk {
    datastore_id = var.datastore
    interface    = "virtio0"
    import_from  = proxmox_download_file.debian12.id
    file_format  = "qcow2"
    size         = each.value.disk_size
    discard      = "on"
    iothread     = true
  }

  network_device {
    bridge = var.bridge
    model  = "virtio"
  }

  initialization {
    datastore_id = var.datastore

    ip_config {
      ipv4 {
        address = "${each.value.ip}/24"
        gateway = var.gateway
      }
    }

    dns {
      servers = var.dns_servers
    }

    user_account {
      username = var.admin_user
      keys     = [local.ssh_key]
    }
  }

  lifecycle {
    ignore_changes = [initialization]
  }
}
