#!/usr/bin/env bash
# End-to-end backup test: write data to a PVC, back the namespace up with
# Velero (file-system backup to Garage on the Proxmox host), delete the
# namespace, restore it, and compare the data's checksum. The namespace is
# not managed by Argo CD, so nothing but the restore can bring it back.
set -euo pipefail
ns=restore-test
id=restore-test-$(date +%Y%m%d-%H%M%S)

wait_phase() { # kind name -> waits until status.phase is Completed
  for _ in $(seq 1 120); do
    phase=$(kubectl -n velero get "$1" "$2" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    case "$phase" in
      Completed) echo "$1 $2: Completed"; return 0 ;;
      Failed|PartiallyFailed|FailedValidation) echo "$1 $2: $phase" >&2; return 1 ;;
    esac
    sleep 5
  done
  echo "$1 $2: timed out (phase '$phase')" >&2; return 1
}

kubectl create namespace "$ns" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl apply -n "$ns" -f - >/dev/null <<YAML
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data}
spec:
  storageClassName: strata-local
  accessModes: [ReadWriteOnce]
  resources: {requests: {storage: 1Gi}}
---
apiVersion: v1
kind: Pod
metadata: {name: writer}
spec:
  containers:
    - name: writer
      image: busybox:1.37
      command: [sh, -c, "[ -f /data/blob ] || head -c 50000000 /dev/urandom > /data/blob; sleep 1d"]
      resources:
        requests: {cpu: 10m, memory: 16Mi}
        limits: {memory: 64Mi}
      volumeMounts: [{name: data, mountPath: /data}]
  volumes:
    - name: data
      persistentVolumeClaim: {claimName: data}
YAML
kubectl -n "$ns" wait pod/writer --for=condition=Ready --timeout=180s >/dev/null
sleep 3
before=$(kubectl -n "$ns" exec writer -- sha256sum /data/blob | cut -d' ' -f1)
echo "written: 50 MB, sha256 $before"

kubectl apply -f - >/dev/null <<YAML
apiVersion: velero.io/v1
kind: Backup
metadata: {name: $id, namespace: velero}
spec:
  includedNamespaces: [$ns]
  defaultVolumesToFsBackup: true
  ttl: 24h0m0s
YAML
wait_phase backup "$id"

kubectl delete namespace "$ns" --wait=true --timeout=180s >/dev/null
echo "namespace $ns deleted"

kubectl apply -f - >/dev/null <<YAML
apiVersion: velero.io/v1
kind: Restore
metadata: {name: $id, namespace: velero}
spec:
  backupName: $id
YAML
wait_phase restore "$id"
kubectl -n "$ns" wait pod/writer --for=condition=Ready --timeout=180s >/dev/null
after=$(kubectl -n "$ns" exec writer -- sha256sum /data/blob | cut -d' ' -f1)
echo "restored: sha256 $after"

kubectl delete namespace "$ns" --wait=false >/dev/null
if [ "$before" = "$after" ]; then echo "PASS: restored data matches"; else echo "FAIL: checksums differ" >&2; exit 1; fi
