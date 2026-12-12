# Back up stacked etcd to external S3

Run this from a backup runner **outside Kubernetes**. Do not depend on a Pod, CronJob, or `kubectl exec` to take the backup. The runner needs SSH access to a healthy kubeadm control-plane node and access to external S3. The snapshot still requires a functioning etcd endpoint; it is a precaution, not a way to back up a failed etcd cluster. Take one snapshot per cluster per run, not one per member.

## Backup flow

1. Run [`deploy/scripts/etcd-snapshot.sh`](../deploy/scripts/etcd-snapshot.sh) as root on the selected control plane. It runs the matching `etcdctl snapshot save` and `etcdutl snapshot status` from the local kubeadm etcd container via `crictl`. It writes the snapshot to stdout and status to stderr. Its temporary file is root-only and removed on normal exit. Do not send stdout to a terminal, to a job log, or to an unencrypted shared directory.
2. Stream stdout over SSH with host-key verification and encrypt it on the runner before upload. For example, with an audited root-owned copy of the helper installed on the node and a recovery public key already imported on the runner. Verify its full fingerprint out of band before using this example:

   ```bash
   set -euo pipefail
   umask 077
   work=$(mktemp -d)
   trap 'rm -rf -- "$work"' EXIT
   ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes backup@cp-01 \
     sudo -n /usr/local/sbin/etcd-snapshot | \
     gpg --batch --trust-model always --recipient "$BACKUP_KEY_FINGERPRINT" --encrypt --output "$work/etcd.db.gpg"
   ```

   Restrict the SSH identity and sudo rule to the installed helper. Keep the recovery private key off the backup runner in production. The snapshot includes Kubernetes Secrets.
3. Upload the encrypted file to a separate bucket such as `etcd-backups`, under a cluster-specific prefix and a unique UTC timestamp. Do not use the Thanos bucket or Thanos credentials. Use a dedicated credential scoped to its own prefix; the uploader should not be able to delete backups. Verify uploads by retrieving the object and comparing its SHA-256 to the local encrypted file. Enable HTTPS and configure retention and, if needed, object lock or replication through a separate storage administrator.
4. Schedule the command with a host `systemd` timer. Alert on an unsuccessful run and when the newest verified object is older than the backup interval plus a reasonable margin. Take another snapshot before cluster upgrades. An hourly timer is a reasonable starting point. Use a runner that survives reboot and has a plan to reach another healthy control-plane node if the primary source is unavailable.
5. Test recovery by downloading and decrypting an object, checking it with `etcdutl snapshot status`, and restoring it to an isolated directory or test cluster. Never restore over the live etcd data directory during a drill. An isolated directory restore validates the artifact, not full Kubernetes disaster recovery. Back up kubeadm PKI and any encryption-at-rest keys separately and keep the recovery runbook outside the cluster.

ETCD snapshots protect Kubernetes API objects (including Argo CD state). They do not back up persistent-volume contents, external PostgreSQL databases, external Git, or S3 objects. Give those services their own backup and recovery plans.
EOF