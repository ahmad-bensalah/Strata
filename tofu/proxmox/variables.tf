variable "state_passphrase" {
  description = "Passphrase for state and plan encryption (TF_VAR_state_passphrase)."
  type        = string
  sensitive   = true
}

variable "pve_node" {
  description = "Proxmox node name (the CloudStack VM's hostname)."
  type        = string
  default     = "strata-pve"
}

variable "datastore" {
  description = "Proxmox storage for disks, the cloud image and cloud-init drives."
  type        = string
  default     = "local"
}

variable "bridge" {
  description = "Private bridge with NAT, set up by the pve_host role."
  type        = string
  default     = "vmbr1"
}

variable "gateway" {
  type    = string
  default = "10.10.10.1"
}

variable "dns_servers" {
  type    = list(string)
  default = ["8.8.8.8", "1.1.1.1"]
}

variable "image_url" {
  description = "Debian 12 generic cloud image for the k3s nodes."
  type        = string
  default     = "https://saimei.ftp.acc.umu.se/images/cloud/bookworm/20261217-2695/debian-12-genericcloud-amd64-20261217-2695.qcow2"
}

variable "image_sha512" {
  description = "SHA512 of the image, from the build's SHA512SUMS."
  type        = string
  default     = "13fdbdd402156a8ba32e985c5fdf25288d6be4e0adb24a99ae3201335d0ccc960cdb484dcb9378ed7706cf56f3294bba74a4e81e2def278f3e7881abbd16d368"
}

variable "admin_user" {
  type    = string
  default = "strata"
}

variable "ssh_public_key_file" {
  type    = string
  default = "~/.ssh/strata_ed25519.pub"
}

variable "nodes" {
  description = "k3s nodes. Total CPU and memory must leave room for Proxmox itself (16 vCPU / 20 GiB host)."
  type = map(object({
    vm_id     = number
    role      = string
    ip        = string
    cores     = number
    memory    = number
    disk_size = number
  }))
  default = {
    k3s-master   = { vm_id = 201, role = "k3s_server", ip = "10.10.10.11", cores = 2, memory = 4096, disk_size = 15 }
    k3s-worker-1 = { vm_id = 211, role = "k3s_agent", ip = "10.10.10.12", cores = 3, memory = 6144, disk_size = 25 }
    k3s-worker-2 = { vm_id = 212, role = "k3s_agent", ip = "10.10.10.13", cores = 3, memory = 6144, disk_size = 25 }
  }

  validation {
    condition     = length([for n in values(var.nodes) : n if n.role == "k3s_server"]) == 1
    error_message = "Exactly one k3s_server node."
  }

  validation {
    condition     = sum([for n in values(var.nodes) : n.memory]) <= 16384
    error_message = "Guests may use at most 16 GiB, leaving 4 GiB of the 20 GiB host to Proxmox."
  }

  validation {
    condition     = sum([for n in values(var.nodes) : n.disk_size]) <= 65
    error_message = "Guest disks may use at most 65 GiB of the host's 80 GiB."
  }
}
