# Strata

A small Kubernetes platform built in layers, all from code: OpenTofu
creates a Proxmox VE host on Apache CloudStack, Ansible turns it into a
hypervisor, OpenTofu creates three VMs on it, Ansible installs k3s, and
Argo CD runs the platform services from git: TLS, sealed secrets, policies,
metrics, logs and backups to an object store outside the cluster.

```
CloudStack (KVM)  ->  strata-pve: Debian 12 + Proxmox VE 8   (OpenTofu + Ansible)
                         vmbr1 10.10.10.0/24, NAT
                         ├─ k3s-master    10.10.10.11  2 vCPU  4 GiB  15 GiB
                         ├─ k3s-worker-1  10.10.10.12  3 vCPU  6 GiB  25 GiB   (OpenTofu, bpg/proxmox)
                         └─ k3s-worker-2  10.10.10.13  3 vCPU  6 GiB  25 GiB
                         Garage S3 on 10.10.10.1:3900 (backups, data bucket)  (Ansible)
                       k3s v1.37.4+k3s1: 1 server + 2 agents                  (Ansible)
                       platform/ synced by Argo CD                            (GitOps)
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
| `make pve` (again) | Ansible, role `object_store` | Garage, an S3-compatible store, on the Proxmox host: buckets `velero` and `data` with quotas and one key each. It listens on the guest bridge only. |
| `make platform` | Helm once, then Argo CD | Installs Argo CD and applies one root Application. From then on Argo CD syncs everything under [`platform/`](platform/) from `main`. |
| `make seal` | kubeseal | Seals the Grafana password and the S3 keys with the cluster's key, into files you commit. |

## The platform layer

Each part is an Argo CD Application in [`platform/apps/`](platform/apps/):
a pinned Helm chart with values from [`platform/values/`](platform/values/),
or a folder of manifests. Sync waves install them in order, and a health
check on Applications makes each wave wait for the one before it.

| Wave | Application | What it does |
|---|---|---|
| -3 | `platform-base` | StorageClass `strata-local` (local volumes, which Velero can back up), namespaces, the `data` namespace's quota and default limits |
| -2 | `cert-manager` v1.22.0, `sealed-secrets` 0.41.2 | Certificates, and secrets that are safe to commit |
| -1 | `platform-issuers`, `platform-secrets` | A private CA for `*.strata.internal`, and the sealed secrets |
| 0 | `argocd` v3.6.7 | Argo CD manages its own install |
| 0 | `monitoring` (kube-prometheus-stack), `loki` 3.7 | Prometheus (5 days, 4 GB), Alertmanager, Grafana with Loki as a data source |
| 1 | `alloy` | Reads every container's logs through the Kubernetes API and sends them to Loki |
| 1 | `velero` 1.18 | Daily backup of every namespace, volumes included (Kopia), to Garage; kept 7 days |
| 1 | `kyverno` 1.20 | Policy engine |
| 2 | `platform-policies` | In workload namespaces: no privileged pods, host namespaces, host paths or host ports; images need a tag other than `latest` |

**The backups live outside the cluster.** Garage runs on the Proxmox host,
not in a k3s VM, so losing the cluster does not lose its backups.
`make restore-test` proves a restore works: it writes 50 MB to a volume,
backs the namespace up, deletes it, restores it and compares checksums.

Measured after install, with `kubectl top`: the platform pods use about
2.5 GiB of memory, which leaves about 7.5 GiB of the workers' 12 GiB for
workloads. The `data` namespace is ready for one: see
[`docs/data-layer.md`](docs/data-layer.md), a step-by-step guide to a CDC
pipeline (Postgres, Debezium, Redpanda, Iceberg) on this platform.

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
  or 80 GiB for the host, and more than 16 GiB of RAM or 65 GiB of disk for
  the guests.

## Run it

Prerequisites: OpenTofu 1.8+, Ansible core 2.17+, Helm 3, kubectl, kubeseal
0.41, a CloudStack account with
API keys, and network access to the CloudStack API and its guest network.

```bash
# secrets, outside the repository
cat ~/.config/cloudstack/dataplatform.env   # CLOUDSTACK_API_URL, CLOUDSTACK_API_KEY, CLOUDSTACK_SECRET_KEY
cat ~/.config/strata/env                    # TF_VAR_state_passphrase
ssh-keygen -t ed25519 -f ~/.ssh/strata_ed25519
cp tofu/cloudstack/site.tfvars.example tofu/cloudstack/site.auto.tfvars   # zone, network ID, offering

make all        # cloudstack, pve, proxmox, k3s, status
make tunnel     # in another terminal: k3s API on 127.0.0.1:6443, HTTPS ingress on 127.0.0.1:8443
export KUBECONFIG=~/.config/strata/kubeconfig
kubectl get nodes

make platform   # Argo CD, then everything in platform/ from git
make seal       # then commit platform/manifests/secrets and push
make restore-test
```

To open the web UIs, point the names at the tunnel and save the private CA,
so your browser or `curl --cacert` can trust it:

```bash
echo '127.0.0.1 grafana.strata.internal argocd.strata.internal' | sudo tee -a /etc/hosts
kubectl -n cert-manager get secret strata-ca -o jsonpath='{.data.ca\.crt}' | base64 -d > ~/.config/strata/strata-ca.crt
```

| Service | URL | Login |
|---|---|---|
| Grafana | https://grafana.strata.internal:8443 | `admin`, password in `~/.config/strata/grafana.env` |
| Argo CD | https://argocd.strata.internal:8443 | `admin`, `kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' \| base64 -d` |

```bash
make status     # nodes and system pods, read on the server
```

## Verification

```bash
make lint   # tofu fmt, ansible-lint (production profile), ruff
make test   # tofu validate on both stacks, playbook syntax check
```

`make validate` renders every Argo CD Application with its pinned chart and
values, then checks the result with kubeconform. CI runs the same checks,
plus tflint and a gitleaks secret scan. A push to `main` deploys, so run
`make validate` before pushing.

## Layout

| Path | Contents |
|---|---|
| [`tofu/cloudstack/`](tofu/cloudstack/) | Template and Proxmox host VM, cloud-init |
| [`tofu/proxmox/`](tofu/proxmox/) | Cloud image download and the three k3s VMs |
| [`ansible/roles/`](ansible/roles/) | `pve_host`, `pve_access`, `k3s_common`, `k3s_server`, `k3s_agent` |
| [`ansible/playbooks/`](ansible/playbooks/) | `pve.yml`, `k3s.yml` |
| [`scripts/inventory.py`](scripts/inventory.py) | Ansible inventory from the OpenTofu outputs |
| [`platform/`](platform/) | Argo CD root app, Applications, Helm values, manifests, sealed secrets, policies |
| [`scripts/render.py`](scripts/render.py), [`seal.sh`](scripts/seal.sh), [`restore-test.sh`](scripts/restore-test.sh) | Render and validate the platform, seal secrets, test a restore |
| [`docs/data-layer.md`](docs/data-layer.md) | Guide to building a CDC pipeline on the platform |

## Limits

- One Proxmox host and one k3s server: the control plane is not highly
  available. etcd snapshots are local to the server.
- State is local and encrypted; there is no remote backend with locking.
- Proxmox runs nested in a CloudStack VM, which needs CPU passthrough on the
  hypervisor and costs some performance.
- The Proxmox web UI uses its self-signed certificate.
- Every platform service runs one replica. A worker loss interrupts
  whatever was on it until Kubernetes reschedules it.
- Guest disks are thin and Garage shares the host disk: the guests (65 GiB)
  plus the bucket quotas (16 GiB) can exceed the 80 GiB host disk if they
  all fill. The quotas are kept small for that reason.
- Garage publishes no checksum file; the role pins the SHA256 of the binary
  as first downloaded.
- The backups and the cluster share one Proxmox host and one CloudStack
  volume: they survive the loss of the cluster, not the loss of the host.

## License

[MIT](LICENSE).
