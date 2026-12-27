---
name: talos-cluster
description: "Talos Linux Cluster (Proxmox control planes + TuringPi2 RK1 workers). Use when working on: talos, talosctl, topf, machine config, cluster, node, upgrade, turing, rk1, controlplane, worker, kubelet."
---

# Talos Linux Cluster

> Trigger: talos, talosctl, topf, machine config, cluster, node, upgrade, turing, rk1, controlplane, worker, kubelet
>
> The Talos section of `CLAUDE.md` is authoritative for versions, node IPs, upgrade procedure and pitfalls. Read it first.
> Do not copy versions or IPs into this skill; they live in `infra/talos/topf.yaml` and `CLAUDE.md`.

## Tooling

Machine configs live in `infra/talos/` and are managed with **topf** (not talhelper, not Ansible roles):

```
infra/talos/
├── topf.yaml              # cluster + nodes (host, ip, role, classes, per-node data), Talos/Kubernetes versions
├── schematic.yaml.tpl     # Image Factory schematic: VMs (qemu-guest-agent) vs. class rk1 (turingrk1 overlay + extensions)
├── talsecret.sops.yaml    # cluster secrets bundle (SOPS + age)
├── all/                   # patches for every node (hostname, network, labels, sysctls, registries/Spegel, ...)
├── control-plane/         # install disk, VIP, API server, etcd member args, etcd encryption, no CNI
├── worker/                # worker-only patches
├── class/rk1/             # RK1 workers: install disk, Piraeus NVMe RawVolumeConfig, DRBD modules, gVisor
└── README.md              # recipe table and patch merge order
```

Use the `just talos-*` recipes (`just/talos.just`): `talos-generate`, `talos-diff`, `talos-apply`, `talos-upgrade`,
`talos-nodes`, `talos-talosconfig`, `talos-kubeconfig`, `talos-health`, `talos-etcd-defrag`. Never run
`topf apply/upgrade` or `talosctl apply-config/upgrade/reset` without the user's confirmation.

`infra/talos/roles/`, `inventory/` and `collections/` are the old Ansible provisioning (pre-topf). They are superseded; do not extend them.

## Environment

- **Control planes**: `talos-cp-1..3` are Proxmox VMs on `pve`, created by `just ansible-vm` (`infra/ansible/vars/vm.yaml`), joined with topf. They are tainted; workloads run on the workers. A pve reboot takes the whole control plane down.
- **Workers**: RK1 modules on the TuringPi2 (`turingpi-1/3/4`), class `rk1`.
- **API endpoint**: VIP held by the control-plane VMs (`control-plane/05-vip.yaml`); no kube-vip.
- **Load balancer**: Cilium LB IPAM + L2 announcements (`gitops/infrastructure/cilium/lb-ipam-pool.yaml`); no MetalLB.
- **RK1 disks**: boot from eMMC (`/dev/mmcblk*`); `/dev/nvme0n1` is a raw partition (`RawVolumeConfig` `piraeus`) backing the Piraeus/LINSTOR `thinpool`.
- **IPs, versions, schematic IDs**: `infra/talos/topf.yaml` and `CLAUDE.md` ("Talos Version Tracking", "Cluster Details").

## Key Constraints

- **No SSH**: Talos is API-only. All operations go through `talosctl` or the Kubernetes API. From the LAN only the K8s API VIP is reachable (not apid `:50000`); tunnel through pve (see `CLAUDE.md`).
- **Immutable OS**: No package manager, no shell. System config is declarative via machine configs.
- **Firmware**: `https://firmware.turingpi.com/turing-rk1/talos/`, flashed via the BMC UI (`infra/talos/README.md`).
- **Cluster PKI**: secrets bundle is `infra/talos/talsecret.sops.yaml`. See the `pki-certificates` skill for how certificates are issued; never run `talosctl gen config` against the live cluster.
- **Every extension service needs its config** (`ExtensionServiceConfig`), or boot never completes and nodes reboot/revert (`CLAUDE.md`).

## Machine Config Structure

1. **Never edit generated output** (`infra/talos/output/`, gitignored, contains plaintext secrets). Edit the patch files and run `just talos-generate`.
2. **Patches merge in file-name order**: `all/` → role (`control-plane/` or `worker/`) → `class/<name>/` → `node/<host>/`. `.tpl` files are Go templates fed by `topf.yaml` data.
3. **Validate** with `just talos-generate` (runs `talosctl validate`), then `just talos-diff` before any apply.
4. **VIP config** is in `control-plane/05-vip.yaml`.
5. **NVMe for Piraeus** is a `RawVolumeConfig` named `piraeus` (`infra/talos/class/rk1/10-nvme-storage.yaml`), not a mounted filesystem. DRBD needs the `siderolabs/drbd` extension in the RK1 schematic plus kernel modules in `class/rk1/20-drbd.yaml` (`drbd` with `usermode_helper=disabled`, `drbd_transport_tcp`, `dm_thin_pool`, `dm_snapshot`).
6. **Spegel / registries**: `all/10-all-nodes.yaml` (mirror for `zot.opnsense.internal`) and `all/20-spegel-containerd.yaml` (`discard_unpacked_layers = false`).
7. **Talos 1.14/1.15 defaults** for new clusters are neutralised in `all/90-keep-upgraded-defaults.yaml` and `worker/90-keep-upgraded-defaults.yaml`.

## Common Operations

```bash
just talos-nodes                       # running version + schematic per node (read-only)
just talos-diff [filter]               # what apply would change (read-only)
just talos-apply [filter]              # diff + confirm; control planes one at a time, then workers
just talos-upgrade '^talos-cp-1$'      # one node at a time; bump talosVersion in topf.yaml first
just talos-health                      # Talos + Kubernetes + etcd

# Verify the client cert BEFORE any talosctl-based action
talosctl config info
```

`filter` is a regex on the node name. Kubernetes upgrades go one minor at a time (`talosctl upgrade-k8s --to <ver>`, `--dry-run` first).

## When Working on Talos Configs

- Machine config is strict: unknown fields cause rejection.
- Follow the post-upgrade checklist in `CLAUDE.md` (uncordon, `linstor resource list` all `UpToDate`).
- The cluster uses Piraeus/LINSTOR (DRBD) for storage, which requires the NVMe `RawVolumeConfig`. Never remove the disk config without migrating storage first.
- Drain a node before rebooting or upgrading it: an unclean reboot risks DRBD split-brain/XFS problems; check `linstor resource list` between nodes.
