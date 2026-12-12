# Air-gapped Kubernetes on Debian 12

Build a release on GitHub, import it into a private network, and deploy a kubeadm cluster with Ansible. The standard deployment uses your existing APT repository, Python package index, Harbor and Grafana. You can use pre-provisioned hosts; the libvirt and Docker Compose files are optional lab tooling.

```text
GitHub Actions → versioned GitHub Release → transfer across the air gap
                                         → private Harbor: images, Helm charts, optional release archive
                                         → Ansible controller: verified tools and playbooks
Private Python index → controller venv   → Ansible over SSH → Debian 12 nodes
Private APT          → Debian nodes (or install bundled .debs with no APT downloads)
Kubernetes → Prometheus Agent → Thanos Receive → S3
External Grafana → Thanos Query → Receive + Store Gateway (S3 history)
Argo CD → internal Git → application delivery
```

## Bundled versions

These are the versions pinned in this checkout for the next build, not necessarily the latest upstream releases. The primary source is [`config/versions.env`](config/versions.env); the Thanos image is pinned in its [Compose configuration](deploy/infrastructure/monitoring/compose.yaml).

| Component | Bundled version | What ships |
| --- | --- | --- |
| Kubernetes | `v1.36.8` | `kubeadm`, `kubelet`, `kubectl` and the images selected by `kubeadm` |
| containerd | `2.3.8` | Runtime, shim and `ctr` |
| runc | `v1.5.3` | OCI runtime binary |
| crictl | `v1.36.0` | CRI diagnostic CLI |
| CNI plugins | `v1.9.1` | Standard CNI binaries, separate from Cilium |
| Helm | `v4.3.3` | Chart build, import and deployment CLI |
| crane | `v0.22.1` | Container image import/export CLI |
| Cilium | `1.20.2` | Helm chart and its selected images |
| MetalLB | `0.16.1` | Helm chart and its selected images; installation is optional |
| Local Path Provisioner | `v0.0.36` | Manifest and images; helper uses BusyBox `1.37.0` |
| kube-prometheus-stack | `96.0.0` | Helm chart and images for Prometheus Operator, Agent and exporters |
| Thanos | `v0.39.2` | Image for external Receive, Query, Store Gateway and Compactor |
| Argo CD | `10.9.6` | Helm chart and its selected images; this is the chart version |
| Harbor | `v2.15.4` | Offline installer, only when `include_lab` is enabled |

## 1. Build and download a GitHub Release

Run **Build offline bundle** (`.github/workflows/build-bundle.yml`) manually on the desired committed ref. The workflow validates the checkout, downloads pinned upstream artifacts for **Debian 12 / linux/amd64**, and resolves Pod images from the pinned charts, including the config reloader injected by Prometheus Operator. It then verifies and splits the bundle into release assets, uploads them to a draft, and publishes the release only after upload succeeds. No images are built by this workflow. Leave `include_lab` off when you already have private infrastructure; Thanos is still bundled. Turn it on to also include the lab Harbor installer and additional Compose images.

| Assets | Content |
| --- | --- |
| `bootstrap.tar.zst` | Readme, inventory metadata, import scripts, image mapping and bundle checksums |
| `automation.tar.zst` | Ansible, Helm values, bundled manifests and GitOps example |
| `tools-linux-amd64.tar.zst` | kubeadm, kubelet, kubectl, containerd, runc, CNI plugins, crictl, Helm, crane |
| `packages-debian12-amd64.tar.zst` | Debian prerequisites and dependencies in a `.deb` archive |
| `charts-platform.tar.zst` | Cilium, MetalLB, kube-prometheus-stack and Argo CD |
| `images-<group>-NNN.tar.zst` | Kubernetes, networking, storage, platform and optional lab infrastructure images |
| `infrastructure.tar.zst` | Compose configurations; offline Harbor installer only when `include_lab` is enabled |
| `SHA256SUMS`, `bundle-manifest.yaml`, `unpack-release.sh` | Release transfer checksums, source commit and unpacker |

This guide uses `/srv/airgap` as a fixed base directory so the commands work from any working directory. `/srv` is a Linux convention for host-managed service data, **not** a GitHub or Ansible requirement. If you already unpacked the release elsewhere, you can keep it there and substitute your path consistently.

| Path | Purpose |
| --- | --- |
| `/srv/airgap/release/` | Original GitHub Release downloads (`.tar.zst`, `SHA256SUMS`, unpacker) |
| `/srv/airgap/data/` | Unpacked bundle (`tools/`, `deploy/`, package archives) |
| `/srv/airgap/.venv/` | Ansible controller's Python environment |

On the internet-connected machine, download **all** assets from one tag, including the manifest and unpacker. `gh` writes to `release/`, not `data/`:

```bash
sudo install -d -o "$(id -u)" -g "$(id -g)" -m 0750 /srv/airgap
tag='<exact release tag, e.g. airgap-v1.36.8-build.12.1>'
gh release download "$tag" --repo bralbral/k8s-airgap --dir /srv/airgap/release
(cd /srv/airgap/release && sha256sum --check SHA256SUMS)
```

Transfer the assets together through your approved channel. Check sums against a trusted copy of the published manifest; checksums alone do not authenticate whoever supplied the manifest. Kubernetes and Helm binaries are checked against upstream SHA256 files at build time. The other GitHub-hosted binary release assets and the monitoring chart are checked against their GitHub Release asset digests. See `config/versions.env` for pins.

## 2. Import into the private network

On the Linux amd64 import machine or Ansible controller, create `/srv/airgap` for your own account as shown above and transfer the downloaded assets into `/srv/airgap/release/`. With `bash`, `tar`, `zstd` and `sha256sum` installed:

```bash
(cd /srv/airgap/release && sha256sum --check SHA256SUMS)
DATA_DIR=/srv/airgap/data
bash /srv/airgap/release/unpack-release.sh /srv/airgap/release "$DATA_DIR"
bash "$DATA_DIR/deploy/scripts/verify-bundle.sh" "$DATA_DIR"
```

Use a fresh output directory for each release. Use the playbooks included in that same bundle, not a separately updated branch. The manifest records the source commit, and Ansible compares the release's pins before it connects to nodes.

### Harbor: cluster images and charts

Create Harbor projects `docker`, `ghcr`, `quay`, `k8s` and `charts`. The first four project names match the mappings in `config/registries.yaml` and Ansible `containerd_registry_mirrors`; keep both mappings in sync if you customize them. Project contents should be reachable only from the intended network. The default bootstrap assumes anonymous **pull** access from the nodes to the mirrored image and chart projects; the importer needs **push** access. Merely putting credentials into an application's `imagePullSecrets` does not authenticate kubeadm static Pods. If your Harbor policy forbids anonymous pulls, arrange node-level bootstrap authentication before using this flow; it is not configured by these playbooks.

If you already unpacked the release, start here; you do not need to unpack it again. `DATA_DIR` is the absolute path to the unpacked directory containing `tools/` and `deploy/`, not the directory containing the downloaded `.tar.zst` assets. Set it again if you opened a new shell. Set your Harbor address and import username before running the block. Change `DATA_DIR` only if you used a different unpack location:

```bash
DATA_DIR=/srv/airgap/data
HARBOR=harbor.example.internal  # host[:port], without https://
HARBOR_IMPORT_USER='<import identity>'

bash "$DATA_DIR/deploy/scripts/verify-bundle.sh" "$DATA_DIR"
# Continue only if verification succeeds. Use your approved secret mechanism,
# or enter the token at a hidden Bash prompt (not as a command argument).
if [[ -z ${HARBOR_IMPORT_TOKEN:-} ]]; then
  read -r -s -p 'Harbor import token: ' HARBOR_IMPORT_TOKEN
  printf '\n'
fi
printf '%s' "$HARBOR_IMPORT_TOKEN" | "$DATA_DIR/tools/crane" auth login "$HARBOR" \
  --username "$HARBOR_IMPORT_USER" --password-stdin
printf '%s' "$HARBOR_IMPORT_TOKEN" | "$DATA_DIR/tools/helm" registry login "$HARBOR" \
  --username "$HARBOR_IMPORT_USER" --password-stdin
unset HARBOR_IMPORT_TOKEN
bash "$DATA_DIR/deploy/scripts/import-images.sh" --registry "$HARBOR" "$DATA_DIR"
bash "$DATA_DIR/deploy/scripts/import-charts.sh" --registry "$HARBOR" --project charts "$DATA_DIR"
```

Use a trusted internal HTTPS certificate. The scripts' HTTP/insecure flags are for the lab only. Workloads keep their upstream image names; containerd resolves the mapped registries through Harbor. Enforce the actual air gap at the network boundary, including for registries not in the mapping. The `infrastructure` image group is for external Compose services; the cluster import script intentionally does not push it.

### Harbor: optional storage for the entire release, including binaries

To stage and retrieve **all** assets through Harbor, store the original, verified release files as a generic OCI artifact in a separate project (for example `bundles`). Use ORAS from your approved internal tooling on both sides of this hop. This is separate from importing runnable images and charts so Kubernetes never has to extract binaries from an OCI artifact.

```bash
# On the import machine, after verifying /srv/airgap/release/SHA256SUMS:
# Authenticate ORAS to Harbor first using your approved secret mechanism.
HARBOR=harbor.example.internal
tag='<exact release tag, e.g. airgap-v1.36.8-build.12.1>'
ref="$HARBOR/bundles/k8s-airgap:$tag"
(
  cd /srv/airgap/release
  oras push --artifact-type application/vnd.k8s-airgap.release.v1 "$ref" \
    SHA256SUMS bundle-manifest.yaml unpack-release.sh ./*.tar.zst
)
```

Record the manifest digest printed by ORAS. To hydrate an Ansible controller that did not receive the files directly:

```bash
HARBOR=harbor.example.internal
oras pull "$HARBOR/bundles/k8s-airgap@sha256:<recorded-digest>" --output /srv/airgap/release
(cd /srv/airgap/release && sha256sum --check SHA256SUMS)
bash /srv/airgap/release/unpack-release.sh /srv/airgap/release /srv/airgap/data
```

Do not mix assets from different releases. Check the registry quota before uploading both the archive and the unpacked images. ORAS is not needed when the controller receives the files directly.

### Private APT and Python index

- **Controller:** install Python 3, its venv module, OpenSSH and `zstd` from your private APT mirror or base image. Point pip at your approved internal index (no public `extra-index-url`). Ensure the index already has `ansible-core` and its transitive wheels for the controller's Python. If the controller cannot reach even the private index, stage a wheelhouse and install with `pip --no-index --find-links ...`.
- **Nodes:** start from clean Debian 12 amd64 hosts with a reachable SSH account, Python 3 and sudo. For a private HTTPS mirror/Harbor with a non-public CA, preinstall `ca-certificates` and trust the CA on the controller; the playbook can install the CA on nodes via `internal_ca_file`.
- **Default `node_package_source: bundle`:** Ansible copies and installs the transported `.deb` files without consulting any APT repository for that transaction. It copies Kubernetes binaries, containerd, runc and CNI separately over SSH; these are **not** Debian packages. You do not need to publish those binaries to APT.
- **`node_package_source: apt`:** Ansible installs the prerequisite names from `config/packages.txt` using the nodes' configured APT sources. Your private repository must supply those packages and their signed dependency set. If you want to ingest the bundled packages into it, unpack `data/packages/debian12-amd64.tar.gz` and import the `.deb` files through your repository's normal signed publishing pipeline. Do not enable a public source to fill a dependency gap. The bundle still supplies the Kubernetes/runtime binaries.

Install Ansible on the controller:

```bash
python3 -m venv /srv/airgap/.venv
/srv/airgap/.venv/bin/pip install --index-url https://pypi.example.internal/simple 'ansible-core>=2.18,<2.20'
source /srv/airgap/.venv/bin/activate
```

Use local pip configuration and a trusted CA for authentication and TLS. The GitHub workflow does not contact or provision your private APT or Python servers.

## 3. Configure Ansible and HA

On the Ansible controller, from any working directory:

```bash
DATA_DIR=/srv/airgap/data
ANSIBLE_DIR="$DATA_DIR/deploy/ansible"
export ANSIBLE_CONFIG="$ANSIBLE_DIR/ansible.cfg"
INVENTORY="$ANSIBLE_DIR/inventory/hosts.yml"
cp -n "$ANSIBLE_DIR/inventory/private.example.yml" "$INVENTORY"
# Edit hosts.yml before doing anything else.
```

Keep the inventory next to `inventory/group_vars/`, or copy that directory alongside a separately managed inventory. Put site overrides in your inventory and use the shipped `ansible.cfg`, which makes inline inventory settings override the packaged defaults. Keep the shipped version pins and chart values paired with the release. These settings matter most:

| Inventory setting | What to set |
| --- | --- |
| `control_plane` and `workers` | One control plane for a non-HA install; normally **three** or **five** for stacked-etcd HA, plus at least one worker. Use distinct IPv4 `ansible_host` values and stable Kubernetes-compatible inventory names; Ansible sets the node hostnames to those names. The first listed control plane bootstraps the cluster, then the others join one at a time. |
| `control_plane_endpoint` | Stable `DNS-name:6443` or `VIP:6443` reachable from controller and nodes. For HA, configure an external TCP load balancer **before** running kubeadm, with every control-plane address on `:6443` as backend and health checks removing unavailable backends. For a single control plane, the node address may be used directly. Do not use MetalLB for this endpoint. |
| `ansible_user`, `ansible_become`, `ansible_python_interpreter` | Set your SSH identity, privilege escalation and node Python. Load SSH keys into your agent and verify host keys beforehand. Use `--ask-become-pass` if required. |
| `cluster_name`, `pod_subnet`, `service_subnet` | Use a distinct cluster name (also sent as a metrics label). Pick non-overlapping Pod and Service CIDRs that do not overlap with node or other routed networks. Ensure node-to-node routing and the chosen Cilium data path work on these hosts. |
| `harbor_registry`, `harbor_chart_project`, `internal_ca_file` | Set `host[:port]` (no scheme), the imported Helm OCI project, and optionally a controller path to a PEM root CA. Keep `harbor_plain_http` and `harbor_skip_tls_verify` false for HTTPS. |
| `ntp_server` | Your reachable internal time source (hostname or IP); configure it before bootstrapping certificates. |
| `node_package_source`, `apt_manage_sources` | Pick `bundle` or `apt`. Default `apt_manage_sources: false` leaves existing APT configuration alone. If set to `true`, the playbook backs up and replaces existing sources with the configured `apt_main_repo_url`, `apt_security_repo_url` and `apt_archive_keyring`. For a differently structured internal repository, preconfigure the nodes and leave this false. |
| `cilium_operator_replicas` | Set `2` if there are enough eligible nodes; the global default is `1`. |
| `thanos_remote_write_url`, `monitoring_storage_class`, `monitoring_wal_size` | Set the reachable Receive URL including `/api/v1/receive`, and the agent WAL volume class/size. To carry auth/TLS references, override `monitoring_remote_write` with a complete Prometheus Operator `remoteWrite` list whose first entry targets that Receive endpoint. Pre-create any referenced Secret in `monitoring`; no S3 keys are needed in Kubernetes. |
| `metallb_ip_address_pool`, `argocd_publish_loadbalancer`, `argocd_ip` | MetalLB is optional for this workflow. For L2 mode, reserve unused addresses on the node L2 network, outside DHCP. Keep Argo CD as ClusterIP unless a LoadBalancer is required. If enabling it, reserve `argocd_ip` in the pool. By default Argo CD serves TLS. |

The automated preflight checks the inventory and artifact pins. It cannot prove DNS, load-balancer health, firewall rules, or quorum. Test those separately. Block public egress at the network boundary, but keep the nodes' internal routing intact. With kube-proxy, locally generated traffic (for example Cilium reaching the Kubernetes API Service) still needs a routable Service CIDR or a default route toward an internal gateway before the Service rules can translate it. Configure a reachable internal DNS resolver on every node; a resolver configuration with no `nameserver` entries prevents kubeadm's default CoreDNS forwarding configuration from starting. Three VMs on a single hypervisor are a lab, not infrastructure HA. To tolerate failure of a physical host, place control-plane members and the API load balancer across independent failure domains. The optional local-path storage is node-local and is not HA.

For recovery, see [Back up stacked etcd to external S3](docs/etcd-backups.md). These snapshots protect Kubernetes API state, not data on persistent volumes or external databases.

## 4. Deploy in stages

For three control planes in one site and later workers in other data centers, see the [site expansion runbook](docs/site-expansion.md). Use `add-workers.yml` with an explicit `worker_target=workers_<site>` rather than running the cluster bootstrap again.

Check SSH and the release first:

```bash
ansible -i "$INVENTORY" 'control_plane:workers' -m ping
ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/verify-data.yml" -e "data_dir=$DATA_DIR"
```

The following are bootstrap playbooks for a **new** cluster, not an in-place Kubernetes upgrade procedure. Do not use `--limit` during initial bootstrap; the plays pass join credentials between the selected hosts.

```bash
run() {
  local playbook="$1"
  shift
  ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/$playbook.yml" -e "data_dir=$DATA_DIR" "$@"
}

run install-cluster       # verify → prepare → kubeadm init → join control planes → join workers
run configure-cilium      # install Pod networking and wait for every inventory node to be Ready
run install-storage       # optional if you already provide the WAL StorageClass
# run install-loadbalancer  # only when using a configured MetalLB pool
run install-monitoring   # CRDs + Operator + Agent + exporters, no in-cluster Grafana
run install-argocd       # final bootstrap stage
```

Alternatively, after `run install-cluster`, run `run install-addons` for the normal ordered add-ons. The aggregate play skips MetalLB when the pool is not set; use `run install-addons --skip-tags storage` if using an existing StorageClass. When adding application-specific values that change chart images, put them in the versioned chart values and rebuild so CI includes the new images.

To run the following `kubectl` checks from the controller, use your Kubernetes access workflow. For initial bootstrap only, the `admin.conf` on the first control plane contains cluster-admin credentials. If you retrieve it, store it in a private local directory with mode `0600`, point `KUBECONFIG` at it explicitly, and keep it out of Git and release artifacts.

### Metrics: external Grafana, Thanos and S3

Before installing monitoring, provision Thanos Receive, Query and Store Gateway, an S3/S3-compatible bucket and a single Compactor for that bucket. Use your existing service or the optional Compose example in `deploy/infrastructure/monitoring/`. The agent scrapes through ServiceMonitors and sends samples to **Receive** using Prometheus `remote_write`. Receive serves recent samples and uploads completed TSDB blocks to **S3**. Store Gateway serves historical blocks to **Query**. External Grafana uses the **Query** HTTP URL as a Prometheus data source, not the Receive URL or the bucket itself.

To run only Thanos from the supplied example, load the Thanos image on the monitoring host with `docker load -i "$DATA_DIR/repositories/registry/images/archives/quay.io_thanos_thanos_v0.39.2.tar"`, create a private object-store config from `objstore.example.yaml` (store it as `objstore.local.yaml` or set `THANOS_OBJSTORE_CONFIG`), then run the Compose file with an edited `.env`:

```bash
cd "$DATA_DIR/deploy/infrastructure/monitoring"
cp -n .env.example .env
cp -n objstore.example.yaml objstore.local.yaml
chmod 600 objstore.local.yaml
# Set the bucket, endpoint, credentials or identity, and internal listener address.
docker compose up -d --pull never receive store compact query
```

Allow Pods to reach Receive and Grafana to reach Query; for HTTPS URLs terminate TLS at your private gateway or use an existing secured Thanos deployment. The optional Compose example itself serves HTTP. For a custom TLS/auth gateway, use kube-prometheus-stack remote-write settings and Secret references. The agent's PVC buffers remote write outages; it is not long-term storage. With the example two-hour Receive block duration, S3 upload is **not immediate**.

After deployment, check `kubectl -n monitoring get prometheusagents,pods,pvc`, then test Grafana (or Query's UI) with `up{cluster="private-k8s"}` and `count(kube_node_info{cluster="private-k8s"})`. Confirm that the bucket receives blocks after the first block interval and that Query can read history through Store Gateway. Agent mode does not evaluate recording/alerting rules; use Grafana alerting or a separate rules service if needed.

**Grafana node fleet dashboard.** Import [`nodes.json`](deploy/infrastructure/monitoring/dashboards/nodes.json) using **Dashboards → New → Import** in your external Grafana. In the dashboard, select your **Thanos Query** Prometheus data source, then a cluster or specific nodes. It shows node inventory (zone, optional workload class, IP, versions), readiness, cordoned-node count, taints, warning conditions, and host CPU/memory. If you already installed monitoring from an earlier bundle, run `install-monitoring.yml` from the updated bundle to export the zone and `placement.airgap.io/workload` labels via kube-state-metrics. Only those two node labels are explicitly allowlisted. Values update on the scrape/remote-write cycle; use `kubectl get nodes` for the immediate API state.

### Argo CD: hand off to internal Git

By default the service is internal. Use an approved internal ingress or a local port-forward for first access:

```bash
kubectl -n argocd port-forward svc/argocd-server 8443:443
```

Create an Argo CD Project and Application for your **internal** Git endpoint, install the repo CA/credentials as appropriate, and make sure application images and OCI dependencies are imported before sync. `deploy/argocd/airgap-demo.yaml` is a public-Git lab example, **not** applied by the playbooks. Rewrite both its project allowlist and `repoURL` before using it in a private network. Manage workloads with Argo CD after bootstrap.

### Airflow 3.4.1 through Argo CD

This is an optional application, not part of cluster bootstrap. The [Airflow example values](deploy/argocd/apps/airflow/values.yaml) pin **Airflow 3.4.1**, and the [wrapper chart](deploy/argocd/apps/airflow/Chart.yaml) pins the official **Helm chart 1.22.0**. The API/UI, scheduler, DAG processor, triggerer, migration jobs and task Pods run **inside Kubernetes**. The **metadata PostgreSQL database runs outside the cluster**. `KubernetesExecutor` starts a Pod for each task; `KubernetesPodOperator` can launch a separate workload Pod from that task. There is no in-cluster PostgreSQL, Redis, PgBouncer or Celery worker fleet.

#### 1. Prepare the chart and images

On a connected machine, from a checkout of this repository, download the pinned chart and the amd64 Airflow image:

```bash
app=deploy/argocd/apps/airflow
mkdir -p "$app/charts"
helm pull airflow --repo https://airflow.apache.org --version 1.22.0 \
  --destination "$app/charts"
crane pull --platform linux/amd64 docker.io/apache/airflow:3.4.1 airflow-3.4.1-amd64.tar
```

Transfer the artifacts into the private network. In the **internal Git checkout that Argo CD reads**, put `airflow-1.22.0.tgz` under `deploy/argocd/apps/airflow/charts/` and add it with `git add -f deploy/argocd/apps/airflow/charts/airflow-1.22.0.tgz` (chart archives are ignored by default). Commit and push the example and vendored dependency to internal Git. Do not rely on Argo CD fetching Helm dependencies from the public chart repository.

After logging in to Harbor as in [the import steps](#harbor-cluster-images-and-charts), push the image into the `docker` mirror project:

```bash
"$DATA_DIR/tools/crane" push airflow-3.4.1-amd64.tar \
  "$HARBOR/docker/apache/airflow:3.4.1"
```

The example keeps the upstream image name in Helm values and uses the nodes' Harbor mirror configuration. The smoke DAG also uses `docker.io/library/busybox:1.37.0`, already present in the standard bundle's image import. Mirror any additional images before referencing them in DAGs. For an HTTP-only lab registry pass `--insecure` to `crane push`; do not use it with a production HTTPS registry.

#### 2. Connect the external database and create Secrets

Provision a dedicated PostgreSQL database and a non-superuser login that owns it and can run Airflow migrations. Allow Airflow Pods to reach that database over the private network. Use TLS with server verification and the database CA in production. The smoke deployment was tested against an external PostgreSQL 17 instance. Before upgrading, back up the database: Argo runs the migration Job during sync.

The following creates the namespace and the three Secrets expected by the chart. Enter the full SQLAlchemy URL, for example `postgresql://airflow:<url-encoded-password>@postgres.example.internal:5432/airflow`; add your site's TLS options. The command assumes a fresh install; reuse existing keys on subsequent syncs, and never commit these values to Git.

```bash
(
set -e
umask 077
kubectl create namespace airflow
secret_dir=$(mktemp -d)
trap 'rm -rf -- "$secret_dir"' EXIT
python3 - "$secret_dir" <<'PY'
import base64, getpass, pathlib, secrets, sys
root = pathlib.Path(sys.argv[1])
values = {
    'connection': getpass.getpass('Airflow metadata database URL: '),
    'fernet-key': base64.urlsafe_b64encode(secrets.token_bytes(32)).decode(),
    'jwt-secret': secrets.token_hex(32),
    'api-secret-key': secrets.token_hex(32),
    'admin-password': getpass.getpass('Initial Airflow admin password: '),
}
if not values['connection'] or not values['admin-password']:
    raise SystemExit('The database URL and admin password are required.')
for name, value in values.items():
    (root / name).write_text(value)
PY
kubectl -n airflow create secret generic airflow-metadata --from-file="$secret_dir/connection"
kubectl -n airflow create secret generic airflow-crypto \
  --from-file="$secret_dir/fernet-key" --from-file="$secret_dir/jwt-secret" \
  --from-file="$secret_dir/api-secret-key"
kubectl -n airflow create secret generic airflow-admin --from-file="$secret_dir/admin-password"
)
```

For an existing secret-management system, provision the same Secret names and keys through that system instead. The chart's initial-user Job creates the `admin` login once; changing the bootstrap Secret does not reset an existing account's password.

#### 3. Sync and verify

Copy [`airflow.example.yaml`](deploy/argocd/airflow.example.yaml) to `airflow-site.yaml`, set `spec.source.repoURL` to your internal Git repository, and set its revision and Argo CD project. Make sure Argo has Git access and the project allows the `airflow` namespace. The example places Airflow on nodes labeled `node-role.kubernetes.io/worker`. If you skipped `install-storage.yml`, label the intended bootstrap workers yourself or change `airflow.nodeSelector` in the example values.

```bash
kubectl apply -f airflow-site.yaml
kubectl -n argocd get application airflow
kubectl -n airflow get jobs,pods
kubectl -n airflow port-forward svc/airflow-api-server 18088:8080
```

Open <http://127.0.0.1:18088> and sign in as `admin` with the initial password. In Argo CD, verify **Synced / Healthy**, a completed database migration Job and a completed initial-user Job. Trigger `airgap_kpo_smoke` from the Airflow UI; a successful run creates both an executor task Pod and a separate BusyBox Pod that prints `airflow-kubernetes-pod-operator-ok`.

This is a smoke-test configuration: the DAG comes from a ConfigMap and the example keeps completed task Pods for inspection. Before running normal workloads, replace the sample with your DAG delivery mechanism, enable task Pod cleanup, and configure durable task logs. The example exposes only a `ClusterIP`; use a private TLS ingress if you need shared UI access.

## 5. Optional local lab and repository checks

`deploy/infrastructure/vms/config.json` and `create-vms.yml` describe a local libvirt lab. Supply a verified Debian 12 genericcloud amd64 qcow2 separately (it is not shipped). Use `create-vms.yml --check` first. The lab uses NAT, optional Harbor, an APT proxy that **requires internet access**, NTP, HAProxy, MinIO and the external monitoring Compose profile. See `deploy/ansible/inventory/ha.example.yml` for lab settings. For the optional Compose Grafana/PostgreSQL pair set the two passwords and run with `--profile lab-grafana`. Do not use the lab HTTP settings in a private production deployment.

For the offline lab NTP service, load its pinned archive from the bundle, then use the Compose override (the Docker archive restores a synthetic tag rather than the registry digest):

```bash
ntp_dir="$DATA_DIR/deploy/infrastructure/ntp"
ntp_ref=$(awk '/^docker\.io\/cturra\/ntp@sha256:/ {print; exit}' \
  "$DATA_DIR/repositories/registry/images/groups/infrastructure.txt")
test -n "$ntp_ref"  # Requires include_lab=true.
docker load -i "$DATA_DIR/repositories/registry/images/archives/$(printf '%s' "$ntp_ref" | tr '/:@' '_').tar"
BIND_ADDRESS=10.10.0.1 docker compose -f "$ntp_dir/compose.yaml" \
  -f "$ntp_dir/compose.offline.yaml" up -d --pull never
```

With `ansible-core`, PyYAML, Jinja2, `yamllint`, `shellcheck`, `zstd` and optionally Docker Compose available:

```bash
bash .github/scripts/validate.sh
```

This checks shell/YAML, inventory topology, the offline wiring, Compose and the packaging/verification round trip with fixture assets. It does not replace a fresh end-to-end deployment with public egress denied.
