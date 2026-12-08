# Homelab — Claude Context

## Project Overview
Declarative homelab on TuringPi 2 (3x RK1 ARM64). Talos Linux cluster, Cilium CNI, Istio Ambient mesh, cert-manager PKI backed by offline YubiKey Root CA (TinyCA on Raspberry Pi).

## Key Commands
```bash
just talos-cilium         # Install/upgrade Cilium (reads infra/k8s/cilium/values.yaml)
just talos-kyverno        # Install Kyverno + baseline policies
just talos-generate       # Regenerate Talos machine configs (decrypts SOPS)
just talos-apply          # Apply configs to nodes (maintenance mode only — NOT for upgrades)
just talos-bootstrap      # Bootstrap etcd (once per cluster lifetime)
just talos-kubeconfig     # Fetch and merge kubeconfig
just talos-spegel         # Install Spegel P2P image mirror
just talos-upgrade v1.x.y # Rolling Talos OS upgrade (one node at a time, --wait)
```

## Talos Version Tracking

**Target version**: v1.14.7  
**Schematic**: `2514fe5d294a5f96447ce4ea8ba0ff5cd2939607c4158c5806ade76bd1b076d7` (fuse3, iscsi-tools, nfs-utils, nut-client, nvme-cli, rockchip-rknn, util-linux-tools)

| Node | IP | Role | Where | Status as of 2026-12-08 |
|---|---|---|---|---|
| talos-cp-1 | 192.168.30.110 | control plane | Proxmox VM 110 (pve) | v1.14.7 |
| talos-cp-2 | 192.168.30.111 | control plane | Proxmox VM 111 (pve) | v1.14.7 |
| talos-cp-3 | 192.168.30.112 | control plane | Proxmox VM 112 (pve) | v1.14.7 |
| turingpi-1 | 192.168.30.103 | worker | TuringPi slot 1 | v1.14.7 |
| turingpi-3 | 192.168.30.104 | worker | TuringPi slot 4 | v1.14.7 |
| turingpi-4 | 192.168.30.105 | worker | TuringPi slot 3 | v1.14.7 |

Control planes moved from the RK1s to Proxmox VMs on 2026-12-08 (etcd + API server on SSD-backed
`local-zfs`). The VMs are created by `just ansible-vm` (`infra/ansible/vars/vm.yaml`) and use their own
Image Factory build (amd64 + `qemu-guest-agent`). **A pve reboot takes the whole control plane down**:
schedule `just ansible-update --limit pve` (workloads keep running, nothing new is scheduled meanwhile).
Workers show `ROLES=worker` via `just talos-label-workers` (the kubelet cannot set `node-role.kubernetes.io/*`); re-run it after a worker is reset and rejoins.

BMC: `192.168.30.102` (`turingpi.local`). Hostnames do not match physical slots (turingpi-3 is in slot 4, turingpi-4 in slot 3).

**Upgrade pitfalls (2026-11-30)**:
- `just talos-upgrade` loops all nodes without health checks — upgrade one node at a time and verify etcd/Longhorn between nodes.
- Defrag etcd first (`talosctl -n <ip> etcd defrag`, leader last). On eMMC an 880 MB DB caused "slow disk" leader timeouts that failed the drain.
- A faulted Longhorn volume whose replicas all sit on one node blocks that node's drain (`node-drain-policy: block-if-contains-last-replica`). Temporarily set `always-allow`, then revert.
- CrowdSec on OPNsense banned a node (`pf-scan-multi_ports`), killing DNS/NTP → 1970 clock → etcd TLS failure → quorum loss. VLAN 30 is now allowlisted (`homelab-internal`).

**Why nodes keep reverting to v1.13.6**:
- The talosctl client certificate in `~/.talos/config` (and `infra/talos/clusterconfig/talosconfig`) expires annually.
- When the cert is expired, `talosctl upgrade --wait` fails mid-poll with i/o timeout. The node may have already rebooted into the new version, but the user sees the command fail and retries — overwriting the upgrade with a different version (downgrade).
- Cert expired: 2026-08-23. Regenerated: 2026-09-02. Next expiry: 2027-09-02.
- **Before any upgrade**: verify cert is valid with `talosctl config info` → check "Certificate expires".

**Upgrade command** (loops all nodes blindly — check each node's version first and prefer per-node `talosctl upgrade`):
```bash
just talos-upgrade v1.14.7
```
Verify after: `talosctl -n 192.168.30.110,192.168.30.111,192.168.30.112,192.168.30.103,192.168.30.104,192.168.30.105 version | grep -E "NODE|Tag"`

**If a node reverts to v1.13.6 again**:
1. Check cert: `talosctl config info` — if expired, regenerate first
2. Check dmesg: `talosctl -n <node-ip> dmesg | grep -iE "rollback|upgrade"` — A/B rollback messages indicate the new version failed to boot
3. Check extension versions: `talosctl -n <node-ip> get extensions` — `rockchip-rknn` version must match Talos version
4. Check if upgrade completed before retrying: `talosctl -n <node-ip> version` — if already at target, do NOT re-run upgrade

**After every upgrade — mandatory post-upgrade checklist**:
1. Uncordon nodes: `kubectl get nodes -o custom-columns=NAME:.metadata.name,UNSCHEDULABLE:.spec.unschedulable` — if `true`, run `kubectl uncordon <node>`
   - Drain failure (Longhorn rate limiter) leaves nodes cordoned even after reboot. Longhorn mirrors the cordon → `SCHEDULABLE: False` → instance-managers won't start → all volumes on that node fail to attach.
2. Verify engine binary on NVMe for each rebooted node via disk-mount pod:
   ```bash
   MOUNT_POD=$(kubectl get pod -n longhorn-mount --field-selector spec.nodeName=<node> -o jsonpath='{.items[0].metadata.name}')
   kubectl exec -n longhorn-mount $MOUNT_POD -- ls -lh /host/longhorn/engine-binaries/docker.io-longhornio-longhorn-engine-v1.12.1/longhorn
   ```
   Expected: `42M`. If missing, pipe it from the engine-image pod:
   ```bash
   TARGET="/host/longhorn/engine-binaries/docker.io-longhornio-longhorn-engine-v1.12.1"
   ENGINE=$(kubectl get pod -n longhorn-system -l longhorn.io/component=engine-image --field-selector spec.nodeName=<node> -o jsonpath='{.items[0].metadata.name}')
   kubectl exec -n longhorn-system $ENGINE -- cat /usr/local/bin/longhorn | \
     kubectl exec -i -n longhorn-mount $MOUNT_POD -- sh -c "mkdir -p $TARGET && cat > $TARGET/longhorn && chmod +x $TARGET/longhorn"
   ```
   Then delete errored instance-managers: `kubectl delete instancemanager -n longhorn-system <name>`

## Critical Pitfalls (learned the hard way)

### 1. Kyverno 1.20 only runs CEL policies
Kyverno 1.20 silently stopped executing legacy `kyverno.io/v1` ClusterPolicies (`READY False — policy is not enforced`).
All policies in `gitops/infrastructure/kyverno-policies/` are `policies.kyverno.io/v1` `ValidatingPolicy` / `MutatingPolicy` (CEL).
- Baseline validations (`baseline.yaml`) are in **Audit**; the system namespaces are exempted via `namespaceSelector`. Under Deny,
  missing exemptions block pod creation silently (ReplicaSet `DESIRED=1, CURRENT=0`, no `FailedCreate` events).
- YAML anchors don't span `---` documents: an alias in another document makes the CLI/Argo drop that policy silently.
- Background scans may not apply `namespaceSelector`; guard label-based exclusions in the CEL expression (`namespaceObject`).
- Test with the Kyverno CLI (`kyverno apply … --values-file`) and `kubectl apply --dry-run=server -k`.

### 1a. Images and Helm charts go through Zot (LXC 103)
- `zot-image-rewrite` (MutatingPolicy) rewrites pod images to `zot.opnsense.internal/<registry>/<repo>`; pods only, so Argo sees no drift.
  `require-zot-images` reports (Audit) anything else.
- Core infrastructure opts out with the namespace label `registry.homelab.internal/rewrite: disabled`
  (`kyverno`, `istio-system`, `istio-ingress`, `spegel`, `longhorn-system`; `kube-system` by name). Non-core apps live in their own namespaces (`kiali`, `hubble`).
- Nodes reach zot through the Talos mirror for `zot.opnsense.internal` (Spegel, then `http://192.168.30.63:5000`); Argo CD's
  repo-server pulls Helm charts as `oci://zot.opnsense.internal/<registry>/<path>` through Caddy (it trusts Caddy's local CA).
- New upstream registry → add it to `zot_sync_upstreams` (Ansible) **and** the `upstreams` list in `zot-image-rewrite.yaml`.
- Spegel needs `discard_unpacked_layers = false` (`infra/talos/patches/spegel-containerd.yaml`); otherwise pulls fail with `BLOB_UNKNOWN`.

### 2. Cilium kubeProxyReplacement must be true
Talos disables kube-proxy via `cluster.proxy.disabled: true`. If Cilium also has `kubeProxyReplacement: false`, nothing handles service routing. Must be `true`.

### 3. bpf.masquerade must be false for Istio Ambient
BPF masquerade rewrites ztunnel's TPROXY mark and breaks Ambient health checks. Use `bpf.masquerade: false` + `enableIPv4Masquerade: true` (iptables SNAT).

### 4. istiod Certificate must use ClusterIssuer, not Issuer
The `istiod` Certificate lives in `istio-system` namespace. A namespace-scoped `Issuer` in `cert-manager` namespace cannot sign it. Must reference `Kind: ClusterIssuer`.
If `istiod-tls` Secret never gets created, check: `kubectl get certificate istiod -n istio-system -o jsonpath='{.spec.issuerRef}'`

### 5. ztunnel `tcp connect error` to istiod:15012
Root cause chain: `istiod-tls` Secret missing → istiod reads empty optional mount → `could not decode pem` → istiod never starts gRPC TLS on :15012 → ztunnel can't connect.
Not a networking or Cilium issue.

## Bootstrap Order
1. Cilium (nodes need CNI to become Ready)
2. Kyverno (must be before cert-manager — policies must be in place)
3. cert-manager
4. Create PKI Secrets (`istio-ca` TLS in cert-manager ns, `istio-root-ca` in cert-manager ns)
5. cert-manager-istio-csr
6. Istio Ambient — ArgoCD app `istio` (`gitops/infrastructure/istio`, Helm charts from blob.istio.io; bump one minor at a time, then `kubectl -n istio-ingress rollout restart deploy/istio-ingressgateway`)

## Cluster Details
- Control planes: talos-cp-1..3 (192.168.30.110–112, Proxmox VMs); workers: turingpi-1/3/4 (192.168.30.103–105, RK1)
- VIP: 192.168.30.99 (held by a control-plane VM)
- Pod CIDR: 10.244.0.0/16
- Service CIDR: 10.96.0.0/12
- Control planes are tainted (`allowSchedulingOnControlPlanes: false`); workloads run on the RK1 workers
- Talos config generated via `talhelper` from `infra/talos/talconfig.yaml`

## Secrets Management
- SOPS + age key at `key.txt.secret`
- Root CA exported from TinyCA: `infra/tinyca/pki/pki-export/pki-export.sops.yaml`
- Talos cluster secrets: `infra/talos/talsecret.sops.yaml`
- Decrypt: `SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt <file>`

## Full Documentation
See `infra/docs/CILIUM_ISTIO_AMBIENT_SETUP.md` for detailed setup guide and troubleshooting.

### 6. Longhorn storage path — UserVolumeConfig on NVMe (Talos v1.13+)
All nodes have `/dev/nvme0n1` provisioned via `UserVolumeConfig` (see `infra/talos/patches/nvme-storage.yaml`) and mounted at `/var/mnt/longhorn`. The mount is propagated into kubelet via `extraMounts` with `rshared`.
- Longhorn `defaultDataPath` is `/var/mnt/longhorn` (see `infra/k8s/longhorn/values.yaml`)
- This resolves the split-namespace problem that previously caused engine binaries to be invisible to the instance-manager when using `/var/lib/longhorn`
- On Longhorn version upgrade: no special action needed — UserVolumeConfig handles the mount correctly
- Do NOT revert to `/var/lib/longhorn` — that path is the SD card in kubelet's namespace, not the NVMe

## Agent skills

### Issue tracker

Issues and specs for this repo live as GitHub issues, tracked via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Domain docs

Single-context: one `CONTEXT.md` + `docs/adr/` at the repo root. See `docs/agents/domain.md`.
