# Strata

A small Kubernetes platform built in three layers, all from code: OpenTofu
creates a Proxmox VE host on Apache CloudStack, Ansible turns it into a
hypervisor, OpenTofu creates three VMs on it, and Ansible installs k3s.

```
CloudStack (KVM)  ->  strata-pve: Debian 12 + Proxmox VE 8   (OpenTofu + Ansible)
                         vmbr1 10.10.10.0/24, NAT
                         ├─ k3s-master    10.10.10.11  2 vCPU  4 GiB  15 GiB
                         ├─ k3s-worker-1  10.10.10.12  3 vCPU  6 GiB  20 GiB   (OpenTofu, bpg/proxmox)
                         └─ k3s-worker-2  10.10.10.13  3 vCPU  6 GiB  20 GiB
                       k3s v1.37.4+k3s1: 1 server + 2 agents                  (Ansible)
```

The whole setup fits a budget of 16 vCPU, 20 GiB of RAM and one 80 GiB disk
on the CloudStack side.

## Layers

| Step | Tool | What it does |
|---|---|---|
| `make cloudstack` | OpenTofu, `cloudstack/cloudstack` | Registers a pinned Debian 12 cloud image as a template and creates the `strata-pve` VM (custom offering, 16 vCPU, 20 GiB, 80 GiB) with cloud-init: one admin user, SSH key only. |
| `make pve` | Ansible, roles `pve_host` + `pve_access` | Checks nested virtualisation, installs Proxmox VE 8 on Debian 12 (the documented method), removes the Debian kernels, adds the NAT bridge `vmbr1`, and issues an API token for OpenTofu with a dedicated least-privilege role. |
| `make proxmox` | OpenTofu, `bpg/proxmox` | Proxmox downloads the same Debian image (SHA512 checked) and OpenTofu creates the three VMs from it, with static addresses and the SSH key through cloud-init. |
| `make k3s` | Ansible, roles `k3s_common`, `k3s_server`, `k3s_agent` | Base hardening, then the k3s server and the agents one at a time, at a pinned version. |

## Design choices

- **Encrypted state.** Both stacks use OpenTofu state and plan encryption
  (PBKDF2 + AES-GCM, `enforced = true`). The state holds API keys and
  addresses; it never sits on disk in clear text.
- **No secrets in the repository.** CloudStack keys, the state passphrase,
  the Proxmox token and the kubeconfig live in `~/.config/` files with mode
  0600. The Proxmox token is written there by Ansible with `no_log`.
- **Least privilege.** OpenTofu talks to Proxmox with an API token of the
  user `tofu@pve`, whose role lists only the privileges the provider needs.
- **Pinned inputs.** A dated Debian build with its SHA512, the Proxmox
  release key with its SHA512, and an explicit k3s version.
- **Private guests.** CloudStack routes only the host's address, so the k3s
  VMs sit on a private bridge with source NAT. They are reached through the
  Proxmox host as an SSH jump host, and the k3s API through an SSH tunnel.
- **A dedicated control plane.** The server is tainted
  `CriticalAddonsOnly=true:NoExecute`, so workloads run on the agents. The
  API server writes an audit log, secrets are encrypted in etcd, and etcd
  snapshots run every 6 hours.
- **Budget guards.** Variable validations refuse more than 16 vCPU, 20 GiB
  or 80 GiB for the host, and more than 16 GiB of RAM or 60 GiB of disk for
  the guests.

## Run it

Prerequisites: OpenTofu 1.8+, Ansible core 2.17+, a CloudStack account with
API keys, and network access to the CloudStack API and its guest network.

```bash
# secrets, outside the repository
cat ~/.config/cloudstack/dataplatform.env   # CLOUDSTACK_API_URL, CLOUDSTACK_API_KEY, CLOUDSTACK_SECRET_KEY
cat ~/.config/strata/env                    # TF_VAR_state_passphrase
ssh-keygen -t ed25519 -f ~/.ssh/strata_ed25519
cp tofu/cloudstack/site.tfvars.example tofu/cloudstack/site.auto.tfvars   # zone, network ID, offering

make all        # cloudstack, pve, proxmox, k3s, status
make tunnel     # in another terminal: k3s API on 127.0.0.1:6443
KUBECONFIG=~/.config/strata/kubeconfig kubectl get nodes
```

## Verification

```bash
make lint   # tofu fmt, ansible-lint (production profile), ruff
make test   # tofu validate on both stacks, playbook syntax check
```

CI runs the same checks, plus tflint and a gitleaks secret scan.

## Layout

| Path | Contents |
|---|---|
| [`tofu/cloudstack/`](tofu/cloudstack/) | Template and Proxmox host VM, cloud-init |
| [`tofu/proxmox/`](tofu/proxmox/) | Cloud image download and the three k3s VMs |
| [`ansible/roles/`](ansible/roles/) | `pve_host`, `pve_access`, `k3s_common`, `k3s_server`, `k3s_agent` |
| [`ansible/playbooks/`](ansible/playbooks/) | `pve.yml`, `k3s.yml` |
| [`scripts/inventory.py`](scripts/inventory.py) | Ansible inventory from the OpenTofu outputs |

## Limits

- One Proxmox host and one k3s server: the control plane is not highly
  available. etcd snapshots are local to the server.
- State is local and encrypted; there is no remote backend with locking.
- Proxmox runs nested in a CloudStack VM, which needs CPU passthrough on the
  hypervisor and costs some performance.
- The Proxmox web UI uses its self-signed certificate.

## License

[MIT](LICENSE).
