# Strata: CloudStack VM -> Proxmox VE -> k3s, with OpenTofu and Ansible.
# Secrets live outside the repo, in files only the user can read:
#   ~/.config/cloudstack/dataplatform.env  CLOUDSTACK_API_URL / _API_KEY / _SECRET_KEY
#   ~/.config/strata/env                   TF_VAR_state_passphrase
#   ~/.config/strata/proxmox.env           written by the pve_access role
SHELL := /bin/bash
.ONESHELL:
.SHELLFLAGS := -eu -o pipefail -c

CS_ENV  ?= $(HOME)/.config/cloudstack/dataplatform.env
ST_ENV  ?= $(HOME)/.config/strata/env
PX_ENV  ?= $(HOME)/.config/strata/proxmox.env
KUBECONFIG_FILE ?= $(HOME)/.config/strata/kubeconfig
LOAD    = set -a; . $(CS_ENV); . $(ST_ENV); [ -f $(PX_ENV) ] && . $(PX_ENV); set +a
ANSIBLE = cd ansible && ansible-playbook

.PHONY: help all cloudstack pve proxmox k3s inventory plan-cloudstack plan-proxmox tunnel status lint test destroy-proxmox destroy-cloudstack

help:            ## list targets
	@grep -E '^[a-z-]+:.*##' $(MAKEFILE_LIST) | sed 's/:.*##/\t/'

all: cloudstack pve proxmox k3s status  ## build everything, in order

plan-cloudstack: ## plan the template and the Proxmox host VM
	$(LOAD); cd tofu/cloudstack && tofu init -input=false >/dev/null && tofu plan -input=false

cloudstack:      ## Debian 12 template + Proxmox host VM on CloudStack
	$(LOAD); cd tofu/cloudstack && tofu init -input=false >/dev/null && tofu apply -input=false -auto-approve

inventory:       ## ansible/inventory/hosts.yml from the OpenTofu outputs
	$(LOAD); python3 scripts/inventory.py

pve: inventory   ## install Proxmox VE on the host, NAT bridge, API token
	$(ANSIBLE) playbooks/pve.yml

plan-proxmox:    ## plan the k3s VMs
	$(LOAD); cd tofu/proxmox && tofu init -input=false >/dev/null && tofu plan -input=false

proxmox:         ## three k3s VMs on Proxmox
	$(LOAD); cd tofu/proxmox && tofu init -input=false >/dev/null && tofu apply -input=false -auto-approve

k3s: inventory   ## k3s server + 2 agents
	$(ANSIBLE) playbooks/k3s.yml

tunnel:          ## forward the k3s API to 127.0.0.1:6443; reconnects after a network drop (Ctrl+C to stop)
	$(LOAD); pve=$$(cd tofu/cloudstack && tofu output -raw pve_ip)
	trap 'exit 0' INT TERM
	while true; do
	  echo "tunnel up: 127.0.0.1:6443 -> k3s-master:6443 via $$pve"
	  ssh -i ~/.ssh/strata_ed25519 -N -o BatchMode=yes -o ConnectTimeout=10 \
	    -o ServerAliveInterval=10 -o ServerAliveCountMax=3 -o ExitOnForwardFailure=yes \
	    -L 6443:10.10.10.11:6443 strata@$$pve || true
	  echo "tunnel down, reconnecting in 5 s"; sleep 5
	done

status:          ## nodes and system pods, read on the server
	cd ansible && ansible k3s_server -b -m command -a "k3s kubectl get nodes -o wide"
	ansible k3s_server -b -m command -a "k3s kubectl get pods -A"

lint:            ## formatting and static checks
	tofu fmt -check -recursive tofu
	(cd ansible && ansible-lint playbooks roles)
	ruff check scripts && ruff format --check scripts

test:            ## offline checks: validate both stacks and syntax-check the playbooks
	for s in cloudstack proxmox; do (cd tofu/$$s && tofu init -backend=false -input=false >/dev/null && TF_VAR_state_passphrase=offline-validate-only tofu validate); done
	(cd ansible && ansible-playbook --syntax-check -i localhost, playbooks/pve.yml playbooks/k3s.yml)

destroy-proxmox: ## delete the k3s VMs (the Proxmox host stays)
	$(LOAD); cd tofu/proxmox && tofu destroy -input=false

destroy-cloudstack: ## delete the Proxmox host VM and the template (only what this repo created)
	$(LOAD); cd tofu/cloudstack && tofu destroy -input=false
