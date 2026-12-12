#!/usr/bin/env bash
# Stream a verified snapshot from a kubeadm stacked-etcd node. Run as root.
# WARNING: stdout contains cluster data, including Kubernetes Secrets.
set -Eeuo pipefail
umask 077
[[ ${EUID} == 0 && $# == 0 ]] || { echo 'Run as root on a kubeadm control-plane node; redirect stdout to a protected destination.' >&2; exit 2; }
[[ ! -t 1 ]] || { echo 'Refusing to write an etcd snapshot to a terminal.' >&2; exit 2; }

etcd_id=$(crictl ps --name '^etcd$' -q)
[[ ${etcd_id} =~ ^[a-f0-9]+$ ]] || { echo 'Expected exactly one running local etcd container.' >&2; exit 1; }
work=$(mktemp -d /var/lib/etcd/.snapshot.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
snapshot="$work/snapshot.db"
pki=/etc/kubernetes/pki/etcd

crictl exec "$etcd_id" etcdctl \
  --endpoints=https://127.0.0.1:2379 \
  --cacert="$pki/ca.crt" --cert="$pki/healthcheck-client.crt" --key="$pki/healthcheck-client.key" \
  snapshot save "$snapshot" >&2
crictl exec "$etcd_id" etcdutl snapshot status "$snapshot" --write-out=table >&2
[[ -s $snapshot ]]
cat -- "$snapshot"
