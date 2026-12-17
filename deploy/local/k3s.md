# Local cluster on k3s (when kind cannot run)

kind runs Kubernetes nodes inside Docker containers. Some machines (locked-down VMs, CI sandboxes) cannot run
containers inside containers. There, run a single-node k3s directly on the machine instead:

```bash
# 1. Start k3s once with its own containerd, without the bundled ingress and load balancer.
sudo k3s server --disable traefik --disable servicelb --write-kubeconfig-mode 600 \
  --node-label topology.kubernetes.io/zone=rack-a &
# 2. Only if pods fail with "failed to update /proc/self/oom_score_adj: Permission denied":
#    stop k3s, copy /var/lib/rancher/k3s/agent/etc/containerd/config.toml to config-v3.toml.tmpl in the same folder,
#    add `restrict_oom_score_adj = true` under [plugins.'io.containerd.cri.v1.runtime'], start k3s again.
# 3. Deploy:
CLUSTER_TOOL=k3s deploy/local/up.sh
```

k3s enforces NetworkPolicy (kube-router), so the zero-trust rules are tested the same way as on kind.
One node means rack spreading is not exercised; use kind (3 workers, one per rack) for that.
