#!/usr/bin/env bash
set -Eeuo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
source "${repo_root}/config/versions.env"
include_lab="${INCLUDE_LAB:-false}"
[[ ${include_lab} == true || ${include_lab} == false ]] || { echo 'INCLUDE_LAB must be true or false' >&2; exit 2; }
out_dir="${1:-${repo_root}/dist/k8s-airgap-${KUBERNETES_VERSION}-debian12-amd64}"
[[ ! -e "${out_dir}" ]] || { echo "Use a new output directory: ${out_dir}" >&2; exit 1; }
for tool in curl tar sha256sum docker gzip zstd python3 git; do
  command -v "${tool}" >/dev/null || { echo "Missing ${tool}" >&2; exit 1; }
done
mkdir -p "${out_dir}"
out_dir="$(cd "${out_dir}" && pwd)"
tools_dir="${out_dir}/tools"
registry="${out_dir}/repositories/registry"
images_dir="${registry}/images/archives"
groups="${registry}/images/groups"
charts="${registry}/charts/archives"
manifests="${out_dir}/deploy/platform/manifests"
mkdir -p "${tools_dir}" "${images_dir}" "${groups}" "${charts}" "${manifests}" "${out_dir}/packages"
mkdir -p "${out_dir}/deploy"
# Local VM source images are supplied separately, not copied into the bundle.
# Package only files tracked by Git, not local credentials, images or inventory.
git -C "${repo_root}" ls-files -z -- deploy config docs README.md | \
  tar -C "${repo_root}" --null -T - -cf - | tar -C "${out_dir}" -xf -
cp "${repo_root}/config/versions.env" "${out_dir}/manifest.env"
cp "${repo_root}/config/registries.yaml" "${registry}/mapping.yaml"
cp -R "${repo_root}/deploy/platform/charts/values" "${registry}/charts/values"
github_asset() { bash "${repo_root}/.github/scripts/fetch-github-asset.sh" "$@"; }
github_asset google/go-containerregistry "${CRANE_VERSION}" go-containerregistry_Linux_x86_64.tar.gz "${tools_dir}/crane.tgz"
tar -xzf "${tools_dir}/crane.tgz" -C "${tools_dir}" crane
rm "${tools_dir}/crane.tgz"
crane_bin="${tools_dir}/crane"
# Thanos is always included. The remaining lab dependencies are opt-in.
compose_mode=--thanos-compose-dir
[[ ${include_lab} == false ]] || compose_mode=--compose-dir
python3 "${repo_root}/.github/scripts/collect-images.py" \
  "${compose_mode}" "${repo_root}/deploy/infrastructure" > "${groups}/infrastructure.txt"
# Check availability before downloading large release assets.
while read -r image; do
  "${crane_bin}" manifest "${image}" >/dev/null || {
    echo "Infrastructure image unavailable: ${image}. Select an accessible, approved image source before building." >&2
    exit 1
  }
done < "${groups}/infrastructure.txt"
fetch() {
  curl --fail --location --retry 4 --retry-all-errors --connect-timeout 20 \
    --max-time 1800 --proto '=https' --tlsv1.2 --output "$2.part" "$1"
  mv "$2.part" "$2"
}
fetch_checked() {
  fetch "$1" "$2"
  fetch "$3" "$2.sha256"
  local expected
  expected="$(awk 'NR == 1 {print $1}' "$2.sha256")"
  [[ "${expected}" =~ ^[a-fA-F0-9]{64}$ ]] || { echo "Invalid upstream SHA256: $3" >&2; exit 1; }
  printf '%s  %s\n' "${expected}" "$2" | sha256sum -c -
  rm "$2.sha256"
}
for binary in kubeadm kubelet kubectl; do
  url="https://dl.k8s.io/release/${KUBERNETES_VERSION}/bin/linux/amd64/${binary}"
  fetch_checked "${url}" "${tools_dir}/${binary}" "${url}.sha256"
done
fetch_checked "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz" \
  "${tools_dir}/helm.tgz" "https://get.helm.sh/helm-${HELM_VERSION}-linux-amd64.tar.gz.sha256sum"
tar -xzf "${tools_dir}/helm.tgz" -C "${tools_dir}" linux-amd64/helm
mv "${tools_dir}/linux-amd64/helm" "${tools_dir}/helm"
rm -r "${tools_dir}/linux-amd64" "${tools_dir}/helm.tgz"
github_asset kubernetes-sigs/cri-tools "${CRICTL_VERSION}" "crictl-${CRICTL_VERSION}-linux-amd64.tar.gz" "${tools_dir}/crictl.tgz"
tar -xzf "${tools_dir}/crictl.tgz" -C "${tools_dir}" crictl
rm "${tools_dir}/crictl.tgz"
github_asset containernetworking/plugins "${CNI_PLUGINS_VERSION}" "cni-plugins-linux-amd64-${CNI_PLUGINS_VERSION}.tgz" "${tools_dir}/cni-plugins.tgz"
github_asset containerd/containerd "v${CONTAINERD_VERSION}" "containerd-${CONTAINERD_VERSION}-linux-amd64.tar.gz" "${tools_dir}/containerd.tar.gz"
github_asset opencontainers/runc "${RUNC_VERSION}" runc.amd64 "${tools_dir}/runc"
chmod 0755 "${tools_dir}/"{kubeadm,kubelet,kubectl,crictl,runc,helm,crane}
if [[ ${include_lab} == true ]]; then
  github_asset goharbor/harbor "${HARBOR_VERSION}" "harbor-offline-installer-${HARBOR_VERSION}.tgz" \
    "${out_dir}/deploy/infrastructure/harbor/harbor-offline-installer-${HARBOR_VERSION}.tgz"
fi
# Download .deb packages using an upstream Debian container; no image build.
docker run --rm --platform linux/amd64 \
  -v "${repo_root}/config:/config:ro" \
  -v "${repo_root}/.github/scripts/download-debs.sh:/download-debs.sh:ro" \
  -v "${out_dir}/packages:/output" \
  debian:12-slim bash /download-debs.sh
pull_chart() {
  "${tools_dir}/helm" pull "$1" --repo "$2" --version "$3" --destination "${charts}"
}
pull_chart cilium https://helm.cilium.io "${CILIUM_CHART_VERSION}"
pull_chart metallb https://metallb.github.io/metallb "${METALLB_VERSION}"
pull_chart argo-cd https://argoproj.github.io/argo-helm "${ARGO_CD_CHART_VERSION}"
monitor_chart="kube-prometheus-stack-${PROMETHEUS_STACK_CHART_VERSION}"
github_asset prometheus-community/helm-charts "${monitor_chart}" "${monitor_chart}.tgz" "${charts}/${monitor_chart}.tgz"
fetch "https://raw.githubusercontent.com/rancher/local-path-provisioner/${LOCAL_PATH_PROVISIONER_VERSION}/deploy/local-path-storage.yaml" "${manifests}/local-path-provisioner.yaml"
# The helper Pod image lives inside ConfigMap JSON and is missed by Pod scans.
python3 - "${manifests}/local-path-provisioner.yaml" "${BUSYBOX_VERSION}" <<'PY'
import json, sys, yaml
path, version = sys.argv[1:]
docs = list(yaml.safe_load_all(open(path)))
for doc in docs:
    if doc.get('kind') == 'ConfigMap' and 'helperPod.yaml' in doc.get('data', {}):
        helper = yaml.safe_load(doc['data']['helperPod.yaml'])
        for container in helper['spec']['containers']:
            container['image'] = 'docker.io/library/busybox:' + version
        doc['data']['helperPod.yaml'] = yaml.safe_dump(helper)
    if doc.get('kind') == 'Deployment':
        doc['spec']['template']['spec']['nodeSelector'] = {'node-role.kubernetes.io/worker': ''}
with open(path, 'w') as stream:
    yaml.safe_dump_all(docs, stream, sort_keys=False)
PY
"${tools_dir}/kubeadm" config images list --kubernetes-version "${KUBERNETES_VERSION}" > "${groups}/kubernetes.txt"
# Keep the sandbox image in containerd consistent with kubeadm's release.
expected_pause="$(sed -n 's/^pause_image: //p' "${repo_root}/deploy/ansible/inventory/group_vars/all.yml")"
grep -Fx "${expected_pause}" "${groups}/kubernetes.txt" >/dev/null || {
  echo "Update pause_image to match kubeadm ${KUBERNETES_VERSION}." >&2; exit 1;
}
for group in networking storage platform; do : > "${groups}/${group}.txt"; done
for chart_and_group in \
  "cilium ${CILIUM_CHART_VERSION} networking cilium kube-system" \
  "metallb ${METALLB_VERSION} networking metallb metallb-system" \
  "argo-cd ${ARGO_CD_CHART_VERSION} platform argocd argocd" \
  "kube-prometheus-stack ${PROMETHEUS_STACK_CHART_VERSION} platform monitoring monitoring"; do
  read -r chart version group release namespace <<< "${chart_and_group}"
  args=()
  [[ ! -f "${registry}/charts/values/${chart}.yaml" ]] || args+=(--values "${registry}/charts/values/${chart}.yaml")
  "${tools_dir}/helm" template "${release}" "${charts}/${chart}-${version}.tgz" \
    --namespace "${namespace}" --kube-version "${KUBERNETES_VERSION#v}" --include-crds "${args[@]}" |
    python3 "${repo_root}/.github/scripts/collect-images.py" >> "${groups}/${group}.txt"
done
python3 "${repo_root}/.github/scripts/collect-images.py" < "${manifests}/local-path-provisioner.yaml" > "${groups}/storage.txt"
printf 'docker.io/library/busybox:%s\n' "${BUSYBOX_VERSION}" >> "${groups}/storage.txt"
for group in kubernetes networking storage platform infrastructure; do sort -u -o "${groups}/${group}.txt" "${groups}/${group}.txt"; done
cat "${groups}/"{kubernetes,networking,storage,platform}.txt | sort -u > "${registry}/images/images.txt"
# Fail the build instead of discovering an unmapped cluster registry at import time.
python3 - "${registry}" <<'PY'
import pathlib, sys, yaml
root = pathlib.Path(sys.argv[1])
mapping = yaml.safe_load((root / 'mapping.yaml').read_text())['registries']
missing = {image.split('/', 1)[0] for image in (root / 'images/images.txt').read_text().splitlines()} - mapping.keys()
if missing:
    sys.exit(f'Unmapped cluster image registries: {", ".join(sorted(missing))}')
PY
cat "${registry}/images/images.txt" "${groups}/infrastructure.txt" | sort -u | while read -r image; do
  "${crane_bin}" pull --platform linux/amd64 "${image}" "${images_dir}/$(echo "${image}" | tr '/:@' '_').tar"
done
printf '%s\n' '---' 'schema_version: 2' 'target: debian12-amd64' \
  "source_commit: $(git -C "${repo_root}" rev-parse HEAD)" "include_lab: ${include_lab}" > "${out_dir}/manifest.yaml"
checksums="$(mktemp)"
(cd "${out_dir}"; find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > "${checksums}")
mv "${checksums}" "${out_dir}/SHA256SUMS"
"${repo_root}/deploy/scripts/verify-bundle.sh" "${out_dir}"
"${repo_root}/.github/scripts/package-release.sh" "${out_dir}" "${repo_root}/dist/release-${KUBERNETES_VERSION#v}-debian12-amd64"
