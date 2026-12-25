variable "state_passphrase" {
  description = "Passphrase for state and plan encryption (TF_VAR_state_passphrase, at least 16 characters)."
  type        = string
  sensitive   = true

  validation {
    condition     = length(var.state_passphrase) >= 16
    error_message = "Use at least 16 characters."
  }
}

variable "zone" {
  description = "CloudStack zone name (site.auto.tfvars)."
  type        = string
}

variable "network_id" {
  description = "ID of the guest network the Proxmox host joins (site.auto.tfvars); deployVirtualMachine takes IDs only."
  type        = string
}

variable "service_offering" {
  description = "Custom (size-at-deploy) service offering for the Proxmox host (site.auto.tfvars)."
  type        = string
}

variable "host_name" {
  description = "Name of the Proxmox host VM."
  type        = string
  default     = "strata-pve"
}

variable "cpu" {
  description = "vCPUs of the Proxmox host."
  type        = number
  default     = 16

  validation {
    condition     = var.cpu >= 4 && var.cpu <= 16
    error_message = "The budget for this project is 4 to 16 vCPUs."
  }
}

variable "memory_mib" {
  description = "Memory of the Proxmox host in MiB."
  type        = number
  default     = 20480

  validation {
    condition     = var.memory_mib >= 8192 && var.memory_mib <= 20480
    error_message = "The budget for this project is 8 to 20 GiB."
  }
}

variable "cpu_speed_mhz" {
  description = "CPU speed CloudStack records for the custom offering."
  type        = number
  default     = 2000
}

variable "root_disk_gib" {
  description = "Root disk of the Proxmox host; the k3s VM disks live on it."
  type        = number
  default     = 80

  validation {
    condition     = var.root_disk_gib >= 40 && var.root_disk_gib <= 80
    error_message = "The budget for this project is 40 to 80 GiB."
  }
}

variable "debian_image_url" {
  description = "Debian 12 generic cloud image (qcow2), a pinned build on a Debian mirror: CloudStack does not follow the redirects of cloud.debian.org."
  type        = string
  default     = "https://saimei.ftp.acc.umu.se/images/cloud/bookworm/20261217-2695/debian-12-genericcloud-amd64-20261217-2695.qcow2"
}

variable "ssh_public_key_file" {
  description = "Public key cloud-init installs for the admin user."
  type        = string
  default     = "~/.ssh/strata_ed25519.pub"
}

variable "admin_user" {
  description = "Admin user created by cloud-init."
  type        = string
  default     = "strata"
}
