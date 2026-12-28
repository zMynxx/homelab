---
components: [talos, topf, turingpi]
status: current
updated: 2026-12-26
---
# Talos Linux
----

Setup:
1. Download latest firmware (https://firmware.turingpi.com/turing-rk1/talos/)[https://firmware.turingpi.com/turing-rk1/talos/]
2. Use the BMC UI to flash the nodes (https://turingpi/)[https://turingpi/]
3. Follow the officail Talos docs [https://www.talos.dev/v1.10/talos-guides/install/single-board-computers/turing_rk1/#booting-from-emmc](https://www.talos.dev/v1.10/talos-guides/install/single-board-computers/turing_rk1/#booting-from-emmc)


## Machine configs (topf)

Machine configs are managed with [topf](https://github.com/postfinance/topf) (replaced talhelper). Everything is
driven by `just` recipes (`just/talos.just`), which supply the SOPS age key and the etcd encryption key.

```
topf.yaml              # cluster + nodes (host, ip, role, classes, per-node data), Talos/Kubernetes versions
schematic.yaml.tpl     # image factory schematic: VMs (qemu-guest-agent) vs. class rk1 (turingrk1 overlay + extensions)
talsecret.sops.yaml    # cluster secrets bundle (SOPS + age); same file the running cluster was built from
all/                   # patches for every node (hostname, network, labels, sysctls, registries, ...)
control-plane/         # control-plane patches (install disk, VIP, API server, etcd member args, etcd encryption, no Flannel)
worker/                # worker-only patches (keeps the running trustd behaviour, see 90-keep-upgraded-defaults.yaml)
class/rk1/             # RK1 workers: install disk, Piraeus NVMe RawVolumeConfig, DRBD modules, gVisor sysctl
```

Patches in a folder are merged in file-name order: `all/` → role → `class/<name>/` → `node/<host>/`. `.tpl` files are
Go templates (`.Node.Data.zone` etc. come from `topf.yaml`).

| Task | Recipe |
| --- | --- |
| Render + `talosctl validate` into `output/` (gitignored, plaintext secrets) | `just talos-generate` |
| What would change on the running nodes | `just talos-diff [filter]` |
| Apply (control planes one at a time, then workers) | `just talos-apply [filter]` |
| Upgrade Talos to the version/schematic in `topf.yaml` (only nodes that differ) | `just talos-upgrade [filter]` |
| Schematic IDs / register with the image factory | `just talos-schematic-ids` / `just talos-register-schematics` |
| talosctl client config / kubeconfig | `just talos-talosconfig` / `just talos-kubeconfig` |

`all/90-keep-upgraded-defaults.yaml` and `worker/90-keep-upgraded-defaults.yaml` drop or neutralise the defaults Talos
1.14/1.15 generate for *new* clusters only (SecurityProfileConfig, EPHEMERAL `nosuid`, DiskSMARTConfig,
WorkloadResourceConfig, KubePrism readiness check, worker trustd EKU check), so the migration changes no running
behaviour. Delete a block to opt in. Talos 1.15 keeps etcd settings in `EtcdMemberConfig` (not `cluster.etcd`).

`filter` is a regex on the node name (`'^turingpi-1$'`). Never commit `output/`, `talosconfig` or `kubeconfig`.
