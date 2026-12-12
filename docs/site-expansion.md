# Three local control planes, then remote workers

Use a bundle that includes `add-workers.yml` and matches the deployed Kubernetes version. Start with three stacked-etcd control-plane nodes and at least one worker in **DC1**, then add workers in **DC2** and **DC3**. All three etcd members and the API load balancer remain in DC1: the cluster tolerates one control-plane node failure, **not** the loss of DC1.

## 1. Bootstrap DC1

Start with [`private.example.yml`](../deploy/ansible/inventory/private.example.yml). Keep `cp-01`, `cp-02` and `cp-03` under `control_plane` and at least one local node under `workers`. Set `control_plane_endpoint` to a stable internal DNS name/VIP (for example `api.cluster.example.internal:6443`) reachable from all sites. Configure its TCP load balancer with all three DC1 control planes as backends.

Follow the [README deployment sequence](../README.md#4-deploy-in-stages): run `install-cluster.yml` and then `install-addons.yml`. Confirm that the nodes are `Ready` and Grafana can query their metrics through Thanos Query. Label the initial nodes explicitly after bootstrap (substitute your node names):

```bash
kubectl label node cp-01 cp-02 cp-03 worker-01 worker-02 topology.kubernetes.io/zone=dc1
kubectl label node worker-01 placement.airgap.io/workload=stateful
kubectl label node worker-02 placement.airgap.io/workload=stateless
```

The zone records physical location; the optional `placement.airgap.io/workload` label records the kind of workload you intend to place on a worker. Keep kubeadm's default control-plane taint. There is no required worker pool or monitoring taint.

## 2. Add remote workers to the inventory

New nodes need access to the API endpoint (`TCP 6443` in this example), Harbor, internal NTP/DNS, and the configured APT repository. The controller needs SSH access. For Cilium VXLAN, allow node-to-node `UDP 8472` over the private network and account for tunnel overhead in the path MTU. Control-plane nodes and the monitoring workload need access to kubelet (`TCP 10250`); the monitoring workload also needs to reach node-exporter (`TCP 9100`). Do not expose these ports publicly. Remote workers do not need direct S3 or etcd access.

In `hosts.yml`, add a child group per remote site under `all.children.workers.children`. Keep the existing local `hosts:` map in the `workers` group:

```yaml
workers:
  hosts:
    worker-01:
      ansible_host: 10.10.0.21
    worker-02:
      ansible_host: 10.10.0.22
  children:
    workers_dc2:
      vars:
        worker_zone: dc2
      hosts:
        worker-dc2-01:
          ansible_host: 10.20.0.21
          worker_labels:
            placement.airgap.io/workload: stateful
        worker-dc2-02:
          ansible_host: 10.20.0.22
          worker_labels:
            placement.airgap.io/workload: stateless
    workers_dc3:
      vars:
        worker_zone: dc3
      hosts:
        worker-dc3-01:
          ansible_host: 10.30.0.21
```

`worker_zone` sets `topology.kubernetes.io/zone`. `worker_labels` is an optional map of custom DNS-prefixed labels; quote values that YAML would interpret as numbers or booleans. Specify the complete map on each host if the labels differ: a host's map normally replaces the group map rather than merging with it. `worker_taints` is an optional list of `{key, value, effect: NoSchedule}` entries for nodes that must repel ordinary Pods from registration. Set `worker_node_ip` if the cluster should use a different IPv4 address from the SSH address (`ansible_host`).

In GitOps, use selectors to place applications. For example, this Pod template targets stateful workers in DC2; omit the zone selector if any site is acceptable:

```yaml
spec:
  template:
    spec:
      nodeSelector:
        topology.kubernetes.io/zone: dc2
        placement.airgap.io/workload: stateful
```

Both selectors must match. Labels do not reserve nodes: Pods without selectors or affinity may run on any eligible worker. If workloads must stay in DC1, set their zone selectors **before** joining remote workers. Use an optional taint and matching tolerations only when you need dedicated nodes, not just workload placement. Before moving stateful workloads, check PV topology and data availability: the bundled `local-path` storage is tied to one node and does not replicate across DCs.

## 3. Join one site at a time

On the controller, use the matching, verified bundle and its inventory. `--check` runs the read-only preflight (including SSH and API checks) without preparing or joining nodes:

```bash
source /srv/airgap/.venv/bin/activate
DATA_DIR=/srv/airgap/data
ANSIBLE_DIR="$DATA_DIR/deploy/ansible"
export ANSIBLE_CONFIG="$ANSIBLE_DIR/ansible.cfg"
INVENTORY="$ANSIBLE_DIR/inventory/hosts.yml"

ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/add-workers.yml" \
  -e "data_dir=$DATA_DIR" -e worker_target=workers_dc2 --check
ansible-playbook -i "$INVENTORY" "$ANSIBLE_DIR/playbooks/add-workers.yml" \
  -e "data_dir=$DATA_DIR" -e worker_target=workers_dc2
```

Repeat for `workers_dc3`. `worker_target` must be a nonempty `workers_<site>` group containing only workers; do not use `--limit` or rerun `install-cluster.yml`. The playbook verifies all candidates before changes, then prepares and joins new nodes in sequence. It requests a fresh 15-minute token on the first control plane for each new worker, joins with any configured taints already in place, applies the standard worker-role label, zone and optional custom labels after registration, and attempts to remove the temporary join file and revoke the token even on failure.

The playbook waits for `Ready`, Cilium and, when installed, node-exporter. Verified existing workers are not re-prepared or rejoined. The playbook can add missing labels but stops on conflicting label values or missing requested taints. It does not remove old labels or taints; change those deliberately on the node and update inventory to match.

## 4. Verify placement and metrics

```bash
kubectl get nodes -L topology.kubernetes.io/zone,placement.airgap.io/workload
kubectl get node worker-dc2-01 worker-dc3-01 -o custom-columns='NAME:.metadata.name,TAINTS:.spec.taints'
kubectl -n kube-system get pods -l k8s-app=cilium -o wide
kubectl -n monitoring get pods -l app.kubernetes.io/name=prometheus-node-exporter -o wide
```

Import [Air-gap Kubernetes / Node fleet](../deploy/infrastructure/monitoring/dashboards/nodes.json) into your external Grafana and select **Thanos Query**. Check readiness, zone, workload class and any configured taints. The dashboard shows only the zone and the example workload label, not every custom label. If the labels exist in Kubernetes but are blank in Grafana, rerun `install-monitoring.yml` from the updated bundle to update the kube-state-metrics allowlist. This does not require rejoining nodes.
