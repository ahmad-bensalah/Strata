"""Write ansible/inventory/hosts.yml from the OpenTofu outputs of both stacks.

The Proxmox host is reached directly on the CloudStack network; the k3s VMs sit on the host's
private bridge and are reached with the host as SSH jump host.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
KEY = os.environ.get("STRATA_SSH_KEY", "~/.ssh/strata_ed25519")


def outputs(stack: str) -> dict:
    path = ROOT / "tofu" / stack
    if not (path / "terraform.tfstate").exists():
        return {}
    out = subprocess.run(
        ["tofu", "output", "-json"],
        cwd=path,
        check=True,
        capture_output=True,
        text=True,
    ).stdout
    return {k: v["value"] for k, v in json.loads(out).items()}


def main() -> int:
    cs = outputs("cloudstack")
    if not cs:
        print("no cloudstack state: run `make cloudstack` first", file=sys.stderr)
        return 1
    user = cs["admin_user"]
    common = {"ansible_user": user, "ansible_ssh_private_key_file": KEY}
    inv: dict = {
        "all": {
            "vars": common,
            "children": {
                "pve": {"hosts": {cs["pve_name"]: {"ansible_host": cs["pve_ip"]}}},
            },
        }
    }
    px = outputs("proxmox")
    if px:
        jump = f'-o ProxyCommand="ssh -i {KEY} -o StrictHostKeyChecking=accept-new -W %h:%p {user}@{cs["pve_ip"]}"'
        k3s = {"vars": {"ansible_ssh_common_args": jump}, "children": {}}
        for group in ("k3s_server", "k3s_agent"):
            k3s["children"][group] = {
                "hosts": {
                    n["name"]: {"ansible_host": n["ip"]}
                    for n in px["nodes"]
                    if n["role"] == group
                }
            }
        inv["all"]["children"]["k3s"] = k3s
    dest = ROOT / "ansible" / "inventory" / "hosts.yml"
    dest.parent.mkdir(parents=True, exist_ok=True)
    dest.write_text(
        "# Written by scripts/inventory.py from the OpenTofu outputs. Do not edit.\n"
        + json.dumps(inv, indent=2)
    )
    print(dest)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
