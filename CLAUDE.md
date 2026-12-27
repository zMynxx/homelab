# Homelab — Claude Context

## Project Overview
Declarative homelab on TuringPi 2 (3x RK1 ARM64). Talos Linux cluster, Cilium CNI, Istio Ambient mesh, cert-manager PKI backed by offline YubiKey Root CA (TinyCA on Raspberry Pi).

## Key Commands
```bash
just talos-cilium         # Bootstrap-only: install Cilium before ArgoCD (version + values from gitops/infrastructure/cilium/)
just talos-generate       # Render + validate Talos machine configs with topf into infra/talos/output (gitignored, plaintext secrets)
just talos-diff           # Show what talos-apply would change on the running nodes (read-only)
just talos-apply          # Apply configs via topf (diff + confirm; control planes one at a time, then workers)
just talos-bootstrap      # Bootstrap etcd (once per cluster lifetime)
just talos-kubeconfig     # Merge a short-lived admin kubeconfig (context admin@turingpi)
just talos-upgrade        # Rolling Talos OS upgrade to talosVersion/schematic in infra/talos/topf.yaml (only differing nodes, one at a time)
```

## Talos Version Tracking

**Target version**: Talos v1.15.0, Kubernetes v1.38.0  
**RK1 schematic** (target, from `infra/talos/schematic.yaml.tpl`): `33d0b178…` (drbd, fuse3, gvisor, iscsi-tools, nfs-utils, nvme-cli, rockchip-rknn, util-linux-tools; gvisor added in #189). Get the full ID with `just talos-schematic-ids`; verify running nodes with `talosctl get extensions` / `just talos-nodes` (not confirmed from the repo that the workers have been upgraded to it; the previous ID was `dfa8408d…`, without gvisor).

| Node | IP | Role | Where | Status as of 2026-12-25 |
|---|---|---|---|---|
| talos-cp-1 | 192.168.30.110 | control plane | Proxmox VM 110 (pve) | v1.15.0 |
| talos-cp-2 | 192.168.30.111 | control plane | Proxmox VM 111 (pve) | v1.15.0 |
| talos-cp-3 | 192.168.30.112 | control plane | Proxmox VM 112 (pve) | v1.15.0 |
| turingpi-1 | 192.168.30.103 | worker | TuringPi slot 1 | v1.15.0 |
| turingpi-3 | 192.168.30.104 | worker | TuringPi slot 4 | v1.15.0 |
| turingpi-4 | 192.168.30.105 | worker | TuringPi slot 3 | v1.15.0 |

Control planes moved from the RK1s to Proxmox VMs on 2026-12-08 (etcd + API server on SSD-backed
`local-zfs`). The VMs are created by `just ansible-vm` (`infra/ansible/vars/vm.yaml`) and use their own
Image Factory build (amd64 + `qemu-guest-agent`). **A pve reboot takes the whole control plane down**:
schedule `just ansible-update --limit pve` (workloads keep running, nothing new is scheduled meanwhile).
Workers show `ROLES=worker` via `just talos-label-workers` (the kubelet cannot set `node-role.kubernetes.io/*`); re-run it after a worker is reset and rejoins.

BMC: `192.168.30.102` (`turingpi.local`). Hostnames do not match physical slots (turingpi-3 is in slot 4, turingpi-4 in slot 3).

**Upgrade pitfalls (2026-11-30)**:
- `just talos-upgrade` (topf) upgrades one node at a time, only nodes whose running version/schematic differ, with a readiness pre-check, drain and 30s stabilization — but it does not know about etcd size or DRBD replicas: defrag etcd first and pass a node filter (`just talos-upgrade '^talos-cp-1$'`), verifying etcd + storage (`kubectl -n piraeus-datastore exec deploy/linstor-controller -- linstor resource list`) between nodes.
- Defrag etcd first (`talosctl -n <ip> etcd defrag`, leader last). On eMMC an 880 MB DB caused "slow disk" leader timeouts that failed the drain.
- CrowdSec on OPNsense banned a node (`pf-scan-multi_ports`), killing DNS/NTP → 1970 clock → etcd TLS failure → quorum loss. VLAN 30 is now allowlisted (`homelab-internal`).
- From the LAN or Defguard only the K8s API VIP (`192.168.30.99:6443`) is reachable, not apid (`:50000`). Tunnel through pve and use a control plane that isn't being upgraded as the endpoint:
  `ssh -f -N -L 50010:192.168.30.110:50000 -L 50011:192.168.30.111:50000 ansible@192.168.30.50`, then `talosctl -e 127.0.0.1:50011 -n <ip> …`.
- Kubernetes upgrades go one minor at a time (`upgrade-k8s --to 1.37.x`, then `--to 1.38.x`); `--dry-run` first.
- A worker reboot leaves dead `ContainerStatusUnknown` (NodeShutdown) DaemonSet pods; ztunnel's DS then counts 5/6 ready and Argo shows `istio` Progressing until they are cleaned up.

**Every extension service needs its config** (fixed 2026-12-24): the RK1 schematic shipped `nut-client` with no
`ExtensionServiceConfig`. `ext-nut-client` waited forever, the `startAllServices` boot task never finished, and after
Talos' `BootTimeout` (70 min) every worker rebooted, for weeks. The boot was never marked good, so reboots could fall
back to the previous A/B slot: the real cause of most "node reverted to an older Talos" incidents. Check with
`talosctl -n <ip> services` (nothing stuck `Waiting`) and `talosctl -n <ip> logs machined | grep "boot sequence"`
(`boot sequence: done`). Re-add `nut-client` only together with its `ExtensionServiceConfig`.

**Why nodes keep reverting to v1.13.6** (older cause):
- The talosctl client certificate in `~/.talos/config` (and `infra/talos/talosconfig`, from `just talos-talosconfig`) expires annually.
- When the cert is expired, `talosctl upgrade --wait` fails mid-poll with i/o timeout. The node may have already rebooted into the new version, but the user sees the command fail and retries — overwriting the upgrade with a different version (downgrade).
- Cert expired: 2026-08-23. Regenerated: 2026-09-02. Next expiry: 2027-09-02.
- topf (`just talos-diff/apply/upgrade`) is not affected: it signs a fresh client certificate from the secrets bundle on every run, and `topf upgrade` skips nodes already at target.
- **Before any talosctl-based action** (bootstrap, health, defrag, reset): verify the cert with `talosctl config info` → "Certificate expires"; `just talos-talosconfig` issues a new one.

**Upgrade command** (bump `talosVersion` in `infra/talos/topf.yaml` first; topf only touches nodes that differ from it, so re-running is safe):
```bash
just talos-nodes                       # running version + schematic per node (read-only)
just talos-upgrade '^talos-cp-1$'      # one node; no argument = all differing nodes, control planes first
```
Verify after: `talosctl -n 192.168.30.110,192.168.30.111,192.168.30.112,192.168.30.103,192.168.30.104,192.168.30.105 version | grep -E "NODE|Tag"`

**If a node reverts to an older version again**:
0. Check the boot completed: `talosctl -n <node-ip> logs machined | grep "boot sequence"` must say `done`, not `failed`
1. Check cert: `talosctl config info` — if expired, regenerate first
2. Check dmesg: `talosctl -n <node-ip> dmesg | grep -iE "rollback|upgrade"` — A/B rollback messages indicate the new version failed to boot
3. Check extension versions: `talosctl -n <node-ip> get extensions` — `rockchip-rknn` version must match Talos version
4. Check if upgrade completed before retrying: `talosctl -n <node-ip> version` — if already at target, do NOT re-run upgrade

**After every upgrade — mandatory post-upgrade checklist**:
1. Uncordon nodes: `kubectl get nodes -o custom-columns=NAME:.metadata.name,UNSCHEDULABLE:.spec.unschedulable` — if `true`, run `kubectl uncordon <node>`
   - A failed drain leaves nodes cordoned even after reboot.
2. Verify storage: `kubectl -n piraeus-datastore exec deploy/linstor-controller -- linstor resource list` — all resources `UpToDate` (or `TieBreaker`/`Diskless`) before touching the next node. See pitfall #6.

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
  (`kyverno`, `istio-system`, `istio-ingress`, `spegel`, `piraeus-datastore`; `kube-system` by name). Non-core apps live in their own namespaces (`kiali`, `hubble`).
- Nodes reach zot through the Talos mirror for `zot.opnsense.internal` (Spegel, then `http://192.168.30.63:5000`); Argo CD's
  repo-server pulls Helm charts as `oci://zot.opnsense.internal/<registry>/<path>` through Caddy (it trusts Caddy's local CA).
- New upstream registry → add it to `zot_sync_upstreams` (Ansible) **and** the `upstreams` list in `zot-image-rewrite.yaml`.
- Spegel needs `discard_unpacked_layers = false` (`infra/talos/all/20-spegel-containerd.yaml`); otherwise pulls fail with `BLOB_UNKNOWN`.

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

### 6. Piraeus/LINSTOR storage on Talos (replaced Longhorn, 2026-12)
Piraeus Operator v2.12.1 (`gitops/infrastructure/wave-0/piraeus/`, namespace `piraeus-datastore`) provides replicated DRBD storage on the RK1 workers. StorageClass `piraeus` (default): 2 replicas + diskless tie-breaker, `WaitForFirstConsumer`.
- **Disk**: `/dev/nvme0n1` is a raw partition via a Talos `RawVolumeConfig` named `piraeus` (partlabel `r-piraeus`, see `infra/talos/class/rk1/10-nvme-storage.yaml`). LINSTOR pool `thinpool` is LVM_THIN on it. No filesystem, no kubelet `extraMounts`.
- **Talos**: RK1 Image Factory schematic needs the `siderolabs/drbd` extension, plus kernel modules `drbd` (`usermode_helper=disabled`), `drbd_transport_tcp`, `dm_thin_pool`, `dm_snapshot`. Changing extensions requires a Talos upgrade to the new installer image.
- **Satellite**: the Talos override `LinstorSatelliteConfiguration` `talos-loader-override` drops the `drbd-module-loader` (Talos loads the modules) and `drbd-shutdown-guard`.
- **Drain before reboot/upgrade**: without the shutdown guard, an unclean reboot can cause DRBD split-brain or XFS problems (piraeus-operator #860). Always `kubectl drain` first, and check `linstor resource list` before moving to the next node.
- Inspect: `kubectl -n piraeus-datastore exec deploy/linstor-controller -- linstor {node,storage-pool,resource} list`
- The `piraeus-datastore` namespace is privileged (PSA), Kyverno-exempt and excluded from Istio Ambient. There is no storage UI.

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
- Talos config managed with `topf` from `infra/talos/topf.yaml` (+ `all/`, `control-plane/`, `worker/`, `class/rk1/` patch folders; `just talos-*` recipes, see `infra/talos/README.md`)

## Secrets Management
- SOPS + age key at `key.txt.secret`
- Root CA exported from TinyCA: `infra/tinyca/pki/pki-export/pki-export.sops.yaml`
- Talos cluster secrets: `infra/talos/talsecret.sops.yaml` (topf `secretsPath`; also source of the etcd secretbox key via the just recipes)
- Decrypt: `SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt <file>`

## Full Documentation
See `infra/docs/CILIUM_ISTIO_AMBIENT_SETUP.md` for detailed setup guide and troubleshooting.

## Agent skills

### Issue tracker

Issues and specs for this repo live as GitHub issues, tracked via the `gh` CLI. See `docs/agents/issue-tracker.md`.

### Domain docs

No `CONTEXT.md` or `docs/adr/` exists yet; decisions and designs live in `docs/plans/` (dated `YYYY-MM-DD-<topic>.md`), cluster runbooks in this file and `infra/docs/`. See `docs/agents/domain.md` for how skills consume domain docs (missing files are skipped silently).
