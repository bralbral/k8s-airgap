#!/usr/bin/env python3
"""Check offline wiring, rendered resources, image coverage and version pins."""
from pathlib import Path
import importlib.util
import json

import jinja2
import yaml

ROOT = Path(__file__).resolve().parents[2]

def read(path):
    return yaml.safe_load((ROOT / path).read_text())

versions = dict(line.split('=', 1) for line in (ROOT / 'config/versions.env').read_text().splitlines() if line and not line.startswith('#'))
values = read('deploy/ansible/inventory/group_vars/all.yml')
inventory = read('deploy/ansible/inventory/ha.example.yml')['all']
values.update(inventory['vars'])
for key, version in [('kube_version', 'KUBERNETES_VERSION'), ('cilium_chart_version', 'CILIUM_CHART_VERSION'), ('metallb_version', 'METALLB_VERSION'), ('argocd_chart_version', 'ARGO_CD_CHART_VERSION'), ('prometheus_stack_chart_version', 'PROMETHEUS_STACK_CHART_VERSION')]:
    assert str(values[key]) == versions[version], key
for example in ('ha.example.yml', 'private.example.yml'):
    groups = read(f'deploy/ansible/inventory/{example}')['all']['children']
    cp, workers = (groups[group]['hosts'] for group in ('control_plane', 'workers'))
    assert len(cp) == 3 and len(workers) == 2 and not set(cp) & set(workers), example
    assert len({host['ansible_host'] for host in (cp | workers).values()}) == len(cp) + len(workers)
# Render real deployment templates, fail on missing variables or malformed YAML.
env = jinja2.Environment(undefined=jinja2.StrictUndefined)
env.filters['bool'] = bool  # The test inventory uses typed YAML booleans.
env.filters['to_json'] = json.dumps
env.filters['to_nice_yaml'] = lambda data, **kwargs: yaml.safe_dump(data, **kwargs)
remote_write = [{'url': values['thanos_remote_write_url'], 'name': 'thanos'}]
monitoring = yaml.safe_load(env.from_string((ROOT / 'deploy/ansible/templates/monitoring-values.yaml.j2').read_text()).render(**(values | {'monitoring_remote_write': remote_write})))
agent = monitoring['prometheus']['prometheusSpec']
assert agent['remoteWrite'] == remote_write
assert agent['externalLabels'] == {'cluster': values['cluster_name']}
assert agent['storageSpec']['volumeClaimTemplate']['spec']['storageClassName'] == 'local-path'
stack = read('deploy/platform/charts/values/kube-prometheus-stack.yaml')
assert stack['prometheus']['agentMode'] and stack['crds']['enabled']
assert not stack['grafana']['enabled'] and not stack['alertmanager']['enabled']
assert stack['kube-state-metrics']['metricLabelsAllowlist'] == ['nodes=[topology.kubernetes.io/zone,placement.airgap.io/workload]']
join = yaml.safe_load(env.from_string((ROOT / 'deploy/ansible/templates/kubeadm-worker-join.yaml.j2').read_text()).render(
    control_plane_endpoint='api.cluster.example.internal:6443', inventory_hostname='worker-dc2-01',
    ansible_host='10.20.0.21', worker_node_ip='10.20.1.21', worker_bootstrap_token='abcdef.0123456789abcdef',
    worker_ca_hash='sha256:' + 'a' * 64,
    worker_taints=[{'key': 'dedicated', 'value': 'monitoring', 'effect': 'NoSchedule'}],
))
assert join['kind'] == 'JoinConfiguration' and 'controlPlane' not in join
assert join['nodeRegistration']['kubeletExtraArgs'] == [{'name': 'node-ip', 'value': '10.20.1.21'}]
assert join['nodeRegistration']['taints'] == [{'key': 'dedicated', 'value': 'monitoring', 'effect': 'NoSchedule'}]
service = yaml.safe_load(env.from_string((ROOT / 'deploy/ansible/templates/argocd-service.yaml.j2').read_text()).render(**values))
assert service['spec']['type'] == 'LoadBalancer'
assert service['spec']['allocateLoadBalancerNodePorts'] is False
assert service['spec']['loadBalancerIP'] == values['argocd_ip']
assert read('deploy/platform/charts/values/argo-cd.yaml')['server']['service']['type'] == 'ClusterIP'
for path in (ROOT / 'deploy/infrastructure').glob('*/compose.yaml'):
    compose = yaml.safe_load(path.read_text())
    for service in compose['services'].values():
        assert 'build' not in service, path
        assert ':' in service['image'] and not service['image'].endswith(':latest'), path
        for mount in service.get('volumes', []):
            if isinstance(mount, dict):
                assert mount['type'] == 'bind' and mount['read_only'] and not mount['bind']['create_host_path'], (path, mount)
            else:
                source = mount.split(':', 1)[0]
                assert (source.startswith('/stage/') or source.startswith('./')), (path, mount)
        assert not service.get('volumes_from'), path
# Upstream images plus the user-selected MinIO image.
allowed = ('cturra/ntp@sha256:', 'amazon/aws-cli:', 'nginx:', 'cr.yandex/mirror/minio/minio:', 'haproxy:', 'quay.io/thanos/', 'postgres:', 'grafana/grafana:')
for path in (ROOT / 'deploy/infrastructure').glob('*/compose.yaml'):
    for service in yaml.safe_load(path.read_text())['services'].values():
        assert service['image'].startswith(allowed), service['image']
# The registry must never fall back to an upstream server.
mirror = (ROOT / 'deploy/ansible/templates/registry-hosts.toml.j2').read_text()
assert 'server = "{{ endpoint }}"' in mirror and 'override_path = true' in mirror
for use_http, skip_tls in ((True, False), (True, True), (False, False), (False, True)):
    rendered = env.from_string(mirror).render(harbor_plain_http=use_http, harbor_skip_tls_verify=skip_tls,
                                             harbor_registry='harbor.example', registry_mirror={'project': 'k8s'})
    assert ('skip_verify = true' in rendered) == (not use_http and skip_tls)
    assert ('http://harbor.example/v2/k8s' in rendered) == use_http
spec = importlib.util.spec_from_file_location('collect_images', ROOT / '.github/scripts/collect-images.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
minio = read('deploy/infrastructure/minio/compose.yaml')['services']['minio']
assert minio['image'] == 'cr.yandex/mirror/minio/minio:RELEASE.2023-08-09T23-30-22Z'
ci_images = set(module.compose_images(ROOT / 'deploy/infrastructure'))
assert module.normalize(minio['image']) in ci_images
assert 'docker.io/amazon/aws-cli:2.31.18' in ci_images
assert 'docker.io/library/nginx:1.28.0-alpine' in ci_images
assert len(ci_images) == 8, ci_images
assert set(module.compose_images(ROOT / 'deploy/infrastructure', include_lab=False)) == {'quay.io/thanos/thanos:v0.39.2'}
assert module.normalize('busybox:1.37.0') == 'docker.io/library/busybox:1.37.0'
assert module.normalize('quay.io/cilium/cilium:v1@sha256:abc') == 'quay.io/cilium/cilium:v1@sha256:abc'
for bad in ('busybox', 'nginx:latest'):
    try:
        module.normalize(bad)
    except ValueError:
        pass
    else:
        raise AssertionError('Unpinned image accepted')
reloader = 'quay.io/prometheus-operator/prometheus-config-reloader:v0.95.2'
assert set(module.walk({'args': ['--prometheus-config-reloader=' + reloader]})) == {reloader}
assert yaml.load('enum: [=]', Loader=module.ManifestLoader)['enum'] == ['=']
for path in (ROOT / 'deploy/infrastructure/monitoring/dashboards').glob('*.json'):
    json.loads(path.read_text())
fleet = json.loads((ROOT / 'deploy/infrastructure/monitoring/dashboards/nodes.json').read_text())
assert fleet['uid'] == 'airgap-node-fleet'
assert {v['name'] for v in fleet['templating']['list']} == {'datasource', 'cluster', 'node'}
fleet_queries = ' '.join(panel['targets'][0]['expr'] for panel in fleet['panels'])
for required in ('kube_node_spec_taint', 'kube_node_status_condition', 'kube_node_spec_unschedulable', 'label_topology_kubernetes_io_zone', 'label_placement_airgap_io_workload'):
    assert required in fleet_queries, required
print('Configuration and offline wiring: OK')
