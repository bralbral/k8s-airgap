#!/usr/bin/env bash
# Packaging round-trip with dummy artifacts. Does not download anything.
set -Eeuo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
test_root="$(mktemp -d /tmp/k8s-airgap-release-test.XXXXXX)"
trap 'rm -rf -- "${test_root}"' EXIT
stage="${test_root}/stage"
mkdir -p "${stage}/packages" \
  "${stage}/repositories/registry/"{images/archives,images/groups,charts/archives} "${stage}/tools"
mkdir -p "${stage}/deploy"
tar -C "${repo_root}/deploy" --exclude='./infrastructure/vms/vm' \
  --exclude='.env' --exclude='hosts.yml' --exclude='__pycache__' -cf - . | \
  tar -C "${stage}/deploy" -xf -
cp -R "${repo_root}/config" "${stage}/config"
cp "${repo_root}/README.md" "${stage}/README.md"
cp -R "${repo_root}/docs" "${stage}/docs"
cp "${repo_root}/config/versions.env" "${stage}/manifest.env"
cp "${repo_root}/config/registries.yaml" "${stage}/repositories/registry/mapping.yaml"
mkdir -p "${stage}/deploy/platform/manifests"
printf 'schema_version: 2\ninclude_lab: true\n' > "${stage}/manifest.yaml"
for file in \
  packages/debian12-amd64.tar.gz \
  deploy/platform/manifests/local-path-provisioner.yaml \
  deploy/infrastructure/harbor/harbor-offline-installer-test.tgz \
  tools/cni-plugins.tgz tools/containerd.tar.gz; do
  printf 'placeholder\n' > "${stage}/${file}"
done
for tool in kubeadm kubelet kubectl crictl helm crane runc; do
  printf '#!/bin/sh\nexit 0\n' > "${stage}/tools/${tool}"
  chmod 0755 "${stage}/tools/${tool}"
done
for chart in cilium metallb argo-cd kube-prometheus-stack; do
  printf 'placeholder\n' > "${stage}/repositories/registry/charts/archives/${chart}-test.tgz"
done
: > "${stage}/repositories/registry/images/images.txt"
for group in kubernetes networking storage platform infrastructure; do
  for n in 1 2; do
    image="registry.k8s.io/test-${group}:v${n}"
    printf '%s\n' "${image}" >> "${stage}/repositories/registry/images/groups/${group}.txt"
    if [[ "${group}" != infrastructure ]]; then
      printf '%s\n' "${image}" >> "${stage}/repositories/registry/images/images.txt"
    fi
    printf 'placeholder\n' > "${stage}/repositories/registry/images/archives/$(echo "${image}" | tr '/:@' '_').tar"
  done
done
(cd "${stage}"; find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > "${test_root}/checksums")
mv "${test_root}/checksums" "${stage}/SHA256SUMS"
IMAGE_ASSET_CHUNK_BYTES=12 "${repo_root}/.github/scripts/package-release.sh" "${stage}" "${test_root}/release"
[[ -s "${test_root}/release/images-kubernetes-002.tar.zst" ]]
[[ -s "${test_root}/release/images-infrastructure-002.tar.zst" ]]
bash "${test_root}/release/unpack-release.sh" "${test_root}/release" "${test_root}/data"
if command -v ansible-playbook >/dev/null; then
  # Exercise the actual controller preflight with different topologies and no SSH.
  for count in 1 2 3 5; do
    inventory="${test_root}/data/deploy/ansible/inventory/hosts.yml"
    python3 - "${inventory}" "${count}" <<'PY'
import pathlib, sys, yaml
path = pathlib.Path(sys.argv[1])
inventory = yaml.safe_load(path.with_name('private.example.yml').read_text())
inventory['all']['children']['control_plane']['hosts'] = {
    f'cp-{i:02d}': {'ansible_host': f'10.10.0.{10+i}'} for i in range(1, int(sys.argv[2]) + 1)
}
path.write_text(yaml.safe_dump(inventory))
PY
    if ANSIBLE_CONFIG="${test_root}/data/deploy/ansible/ansible.cfg" ansible-playbook \
      -i "${inventory}" "${test_root}/data/deploy/ansible/playbooks/verify-data.yml" \
      -e "data_dir=${test_root}/data" > "${test_root}/preflight.log" 2>&1; then
      [[ ${count} != 2 ]] || { echo 'Even control-plane topology was accepted' >&2; exit 1; }
    elif [[ ${count} != 2 ]] || ! grep -q 'Use one or an odd number' "${test_root}/preflight.log"; then
      tail -60 "${test_root}/preflight.log" >&2
      exit 1
    fi
  done
  echo 'Inventory preflight for 1/3/5 control-plane nodes and rejection of 2: OK'

  # Check real Ansible precedence, not just the example YAML values in isolation.
  ANSIBLE_CONFIG="${test_root}/data/deploy/ansible/ansible.cfg" ansible-inventory \
    -i "${test_root}/data/deploy/ansible/inventory/private.example.yml" --host cp-01 > "${test_root}/effective-inventory.json"
  python3 - "${test_root}/effective-inventory.json" <<'PY'
import json, pathlib, sys
settings = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert settings['ntp_server'] == 'ntp.example.internal'
assert settings['cluster_name'] == 'private-k8s'
assert settings['cilium_operator_replicas'] == 2
assert settings['thanos_remote_write_url'] == 'https://receive.metrics.example.internal/api/v1/receive'
assert settings['kube_version'].startswith('v')  # Defaults still fill absent keys.
PY
  echo 'Inline site settings override packaged Ansible defaults: OK'

  # The expansion dry run exercises live-read tasks with a fake API. Never invoke
  # the real kubectl or kubeadm, or install packages on the test host.
  mkdir "${test_root}/bin"
  printf '%s\n' '#!/usr/bin/env bash' \
    'if [[ " $* " == *" get daemonset cilium "* ]]; then echo daemonset.apps/cilium; exit 0; fi' \
    'if [[ " $* " == *" get node worker-dc2-01 "* ]]; then exit 0; fi' \
    'exit 9' > "${test_root}/bin/kubectl"
  # shellcheck disable=SC2016 # The generated script expands this at runtime.
  printf '%s\n' '#!/usr/bin/env bash' 'echo invoked > "$TEST_KUBEADM_LOG"; exit 9' > "${test_root}/bin/kubeadm"
  chmod +x "${test_root}/bin/"*
  python3 - "${inventory}" <<'PY'
import pathlib, sys, yaml
path = pathlib.Path(sys.argv[1])
inv = yaml.safe_load(path.read_text())
inv['all']['vars'].update(ansible_connection='local', ansible_become=False, ansible_python_interpreter=sys.executable)
inv['all']['children']['workers']['children'] = {'workers_dc2': {
    'vars': {'worker_zone': 'dc2'},
    'hosts': {'worker-dc2-01': {'ansible_host': '10.20.0.21',
                               'worker_labels': {'placement.airgap.io/workload': 'stateful'}}},
}}
path.write_text(yaml.safe_dump(inv))
PY
  expansion_check() {
    PATH="${test_root}/bin:${PATH}" TEST_KUBEADM_LOG="${test_root}/kubeadm.log" \
    ANSIBLE_CONFIG="${test_root}/data/deploy/ansible/ansible.cfg" ansible-playbook \
      -i "${inventory}" "${test_root}/data/deploy/ansible/playbooks/add-workers.yml" \
      -e "data_dir=${test_root}/data" -e "worker_target=$1" --check "${@:2}"
  }
  expansion_check workers_dc2 > "${test_root}/expansion.log" 2>&1 || {
    tail -80 "${test_root}/expansion.log" >&2; exit 1;
  }
  grep -q 'Prepare and join new worker worker-dc2-01 in dc2' "${test_root}/expansion.log"
  grep -Fq 'node-role.kubernetes.io/worker' "${test_root}/expansion.log"
  grep -Fq 'placement.airgap.io/workload' "${test_root}/expansion.log"
  grep -q 'stateful' "${test_root}/expansion.log"
  if expansion_check workers_dc2 -e '{"worker_labels":{"topology.kubernetes.io/zone":"dc3"}}' > "${test_root}/expansion.log" 2>&1 ||
     ! grep -q 'Set the standard zone via worker_zone' "${test_root}/expansion.log"; then
    tail -80 "${test_root}/expansion.log" >&2; exit 1
  fi
  if expansion_check control_plane > "${test_root}/expansion.log" 2>&1 ||
     ! grep -q 'Set worker_target to a nonempty workers_' "${test_root}/expansion.log"; then
    tail -80 "${test_root}/expansion.log" >&2; exit 1
  fi
  [[ ! -e "${test_root}/kubeadm.log" ]]
  echo 'Worker expansion dry run with custom labels and reserved-label/control-plane target rejection: OK'
fi
# A corrupt transfer must be rejected.
printf 'corrupt\n' >> "${test_root}/data/tools/kubeadm"
if "${repo_root}/deploy/scripts/verify-bundle.sh" "${test_root}/data" >/dev/null 2>&1; then
  echo 'Corrupted data was accepted' >&2; exit 1
fi
echo 'Release round-trip and corruption rejection: OK'
