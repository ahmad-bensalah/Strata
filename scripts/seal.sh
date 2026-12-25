#!/usr/bin/env bash
# Seal the platform's secrets with the cluster's Sealed Secrets key and write
# them to platform/manifests/secrets, ready to commit. Plain values never
# reach the repository: they come from ~/.config/strata (0600) or are made
# here once and saved there.
set -euo pipefail
cd "$(dirname "$0")/.."
conf=~/.config/strata
out=platform/manifests/secrets
umask 077

kubectl -n kube-system rollout status deploy/sealed-secrets-controller --timeout=300s >/dev/null
kubeseal --fetch-cert > "$conf/sealed-secrets.crt"

# Keep a copy of the controller's private key: without it, a rebuilt cluster
# cannot decrypt anything in git.
kubectl -n kube-system get secret -l sealedsecrets.bitnami.com/sealed-secrets-key -o yaml \
  > "$conf/sealed-secrets-key.yaml"

[ -s "$conf/grafana.env" ] || printf 'GRAFANA_ADMIN_PASSWORD=%s\n' "$(openssl rand -base64 24 | tr -d '/+=')" > "$conf/grafana.env"
. "$conf/grafana.env"

seal() { # namespace name, then --from-literal / --from-file arguments
  local ns=$1 name=$2; shift 2
  kubectl create secret generic "$name" -n "$ns" --dry-run=client -o yaml "$@" \
    | kubeseal --cert "$conf/sealed-secrets.crt" -o yaml > "$out/$ns-$name.yaml"
  echo "sealed $ns/$name"
}

seal monitoring grafana-admin \
  --from-literal=admin-user=admin \
  --from-literal=admin-password="$GRAFANA_ADMIN_PASSWORD"

( . "$conf/s3-velero.env"
  seal velero velero-credentials --from-literal=cloud="$(printf '[default]\naws_access_key_id=%s\naws_secret_access_key=%s\n' "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY")" )

# The data bucket's key, for the data workload in the data namespace.
( . "$conf/s3-data.env"
  seal data s3-data \
    --from-literal=S3_ENDPOINT="$S3_ENDPOINT" --from-literal=S3_REGION="$S3_REGION" \
    --from-literal=S3_BUCKET="$S3_BUCKET" \
    --from-literal=AWS_ACCESS_KEY_ID="$AWS_ACCESS_KEY_ID" \
    --from-literal=AWS_SECRET_ACCESS_KEY="$AWS_SECRET_ACCESS_KEY" )
