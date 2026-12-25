"""Render every Argo CD Application in platform/apps to plain manifests.

Helm sources are templated with the pinned chart version and the values file
from git, exactly as Argo CD does; directory sources are copied. The output
goes to a folder that kubeconform (CI) or `kubectl apply --dry-run=server`
can check before a push to main deploys it.
"""

import shutil
import subprocess
import sys
import time
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
APPS = ROOT / "platform" / "apps"


def render(app: dict, out: Path) -> None:
    name = app["metadata"]["name"]
    ns = app["spec"]["destination"]["namespace"]
    sources = app["spec"].get("sources") or [app["spec"]["source"]]
    for src in sources:
        if "chart" in src:
            values = [
                ROOT / v.replace("$values/", "")
                for v in src.get("helm", {}).get("valueFiles", [])
            ]
            cmd = [
                "helm",
                "template",
                src["helm"].get("releaseName", name),
                src["chart"],
                "--repo",
                src["repoURL"],
                "--version",
                src["targetRevision"],
                "--namespace",
                ns,
                "--include-crds",
            ]
            for v in values:
                cmd += ["-f", str(v)]
            for _ in range(3):  # chart downloads sometimes reset
                done = subprocess.run(cmd, check=False, capture_output=True, text=True)
                if done.returncode == 0:
                    break
                time.sleep(3)
            else:
                sys.exit(f"{name}: {done.stderr.strip()}")
            text = done.stdout
            (out / f"{name}.yaml").write_text(text)
        elif "path" in src:
            for f in sorted((ROOT / src["path"]).glob("*.yaml")):
                shutil.copy(f, out / f"{name}--{f.name}")


def main() -> int:
    out = Path(sys.argv[1] if len(sys.argv) > 1 else ROOT / "build" / "platform")
    if out.exists():
        shutil.rmtree(out)
    out.mkdir(parents=True)
    for f in sorted(APPS.glob("*.yaml")):
        app = yaml.safe_load(f.read_text())
        render(app, out)
        print(f"rendered {app['metadata']['name']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
