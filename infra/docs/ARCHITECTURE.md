---
components: [architecture, talos, cilium, istio, argocd, piraeus, pki, ansible, proxmox]
status: current
updated: 2026-12-28
---
# Homelab Architecture

Concise overview of what exists today. Every statement points at the file that defines it; versions, IPs and
operational pitfalls live in `CLAUDE.md` ("Cluster Details" and "Critical Pitfalls" are authoritative). The 2026
design documents this replaced are kept as history: `infra/docs/2026-07-12-*.md`, `infra/docs/SETUP_COMPLETE.md`.

## Physical topology

```
ISP router ── OPNsense (igc0 WAN; igc1 802.1Q trunk, VLANs 10/20/30)      infra/ansible/vars/{interfaces,vlans}.yaml
                 └── UniFi USW-Flex-2.5G-5 (192.168.10.20)                 infra/ansible/vars/dhcp.yaml, network/NETWORK_SETUP.md
                       ├── TuringPi 2, access VLAN 30  (3 RK1 workers, BMC 192.168.30.102)
                       ├── Raspberry Pi "tinyca", VLAN 10 (192.168.10.37, step-ca + YubiKey)
                       └── Ruckus R720 access point (192.168.10.10)
Proxmox host "pve" (192.168.30.50, VLAN 30): Talos control-plane VMs + LXC containers   infra/ansible/inventory/hosts.yaml
```

| VLAN | Purpose | Subnet | Source |
|---|---|---|---|
| 10 | Management | `192.168.10.0/24` | `infra/ansible/vars/vlans.yaml`, `vars/dhcp.yaml` |
| 20 | DMZ | `192.168.20.0/24` (Defguard Edge, LXC 105) | same |
| 30 | Internal (cluster, LXCs, Proxmox) | `192.168.30.0/24` | same |

OPNsense is router, firewall (`infra/ansible/vars/firewall.yaml`), DHCP via dnsmasq (`vars/dhcp.yaml`), DNS
(AdGuard Home in front of Unbound: `vars/adguard.yaml`, `vars/unbound.yaml`) and the Caddy reverse proxy
(`vars/caddy.yaml`, `roles/caddy_route/`). Internal domain: `opnsense.internal`. VLAN 10 has no internet egress
(`infra/tinyca/README.md`). Network runbooks: `network/`.

## Kubernetes cluster

Talos Linux, cluster `turingpi`, API VIP `192.168.30.99:6443` (`infra/talos/topf.yaml`).

| Nodes | Where | Notes |
|---|---|---|
| `talos-cp-1..3` (`192.168.30.110–112`) | Proxmox VMs 110–112 on `pve` (`infra/ansible/vars/vm.yaml`; 2 vCPU, 5 GiB each) | control plane + etcd; VIP via `infra/talos/control-plane/05-vip.yaml`; not schedulable |
| `turingpi-1/3/4` (`192.168.30.103–105`) | Turing RK1 (arm64) on the TuringPi 2 | all workloads; class `rk1` (`infra/talos/class/rk1/`) |

Machine configuration is managed with **topf**: `infra/talos/topf.yaml` (nodes, versions, secrets path) plus patch folders
`all/`, `control-plane/`, `worker/`, `class/rk1/`; Image Factory schematics in `infra/talos/schematic.yaml.tpl`
(VMs: qemu-guest-agent; RK1: `turingrk1` overlay + drbd, gvisor, iscsi-tools, nvme-cli, …); cluster secrets in
`infra/talos/talsecret.sops.yaml`. Day-to-day commands are `just talos-*` (`just/talos.just`, `infra/talos/README.md`).
The control-plane VMs themselves are created by Ansible (`just ansible-vm`, `infra/ansible/playbooks/vm.yaml`).

### Networking

- **CNI: Cilium** with kube-proxy replacement (Talos has kube-proxy and Flannel disabled:
  `infra/talos/control-plane/10-controlplane.yaml`, `20-no-cni.yaml`), native routing, pod CIDR `10.244.0.0/16`.
- **Load balancers: Cilium LB IPAM + L2 announcements**, pool `192.168.30.200–.215`
  (`gitops/infrastructure/cilium/lb-ipam-pool.yaml`). The ingress gateway is `192.168.30.201`.
- **Mesh: Istio Ambient** (ztunnel + istio-cni, Helm charts) with workload certificates from cert-manager through
  istio-csr (`gitops/infrastructure/istio/`, `gitops/infrastructure/wave-1/cert-manager-istio-csr/`). New namespaces
  are enrolled by a Kyverno policy; mTLS is not yet enforced (no `PeerAuthentication`).
- **Ingress**: Istio gateway `main` for `*.opnsense.internal` with a wildcard certificate
  (`gitops/infrastructure/wave-0/istio-ingress/`); SSO via oauth2-proxy (LXC 102) as ext-authz.
- Details and troubleshooting: `infra/docs/CILIUM_ISTIO_AMBIENT_SETUP.md`.

### Storage

**Piraeus / LINSTOR** (DRBD) on the RK1 NVMe drives (`gitops/infrastructure/wave-0/piraeus/`): StorageClass `piraeus`
(default; 2 replicas + diskless tie-breaker, `WaitForFirstConsumer`), LVM thin pool `thinpool` on a Talos
`RawVolumeConfig` (`infra/talos/class/rk1/10-nvme-storage.yaml`, kernel modules in `20-drbd.yaml`). S3 object storage is
SeaweedFS on top (`gitops/platform/wave-1/seaweedfs/`). Bulk file storage (SMB/NFS) is the Proxmox `dpool` array
served by LXC 100 (`infra/ansible/vars/lxc.yaml`). Operations: `CLAUDE.md` pitfall #6.

### Container images

Pod images are rewritten by Kyverno to the Zot registry/pull-through cache in LXC 103
(`gitops/infrastructure/kyverno-policies/zot-image-rewrite.yaml`); nodes reach Zot through Spegel
(`gitops/infrastructure/wave-0/spegel/`) and the registry mirrors in `infra/talos/all/10-all-nodes.yaml`; Helm charts are
pulled from Zot as OCI (e.g. `gitops/infrastructure/cilium/kustomization.yaml`). Core infrastructure namespaces opt out
(`CLAUDE.md` pitfall #1a).

## PKI

Offline root of trust, outside the cluster (`infra/tinyca/README.md`):

```
Homelab Root CA (EC P-384, YubiKey PIV slot 9a, on the Raspberry Pi)
  └── Homelab Intermediate CA (slot 9c) ── step-ca :8443 (ACME, Keycloak OIDC, SSH CA)
        ├── Caddy on OPNsense: ACME certificates for *.opnsense.internal
        ├── cert-manager ClusterIssuer step-ca-issuer (ACME)           gitops/infrastructure/wave-0/cert-manager/step-issuer.yaml
        └── "istio-ca" intermediate (secret created by hand, not in Git)
              └── cert-manager ClusterIssuer istio-ca → istio-csr (mesh certs), istiod, ingress wildcard, Argo CD Dex
```

Recovery material (root/intermediate export) is SOPS-encrypted in `infra/tinyca/pki/pki-export/pki-export.sops.yaml`;
rebuild procedure in `infra/tinyca/REBUILD.md`. The Talos nodes do not need the root CA (images come from Zot over HTTP,
`infra/talos/all/10-all-nodes.yaml`).

## Identity and access

- **LLDAP** (LXC 109) holds users and groups; **Keycloak** (LXC 113, realm `homelab`) federates them and is the OIDC provider
  (`infra/ansible/vars/identities.yaml`, `vars/keycloak.yaml`). Clients include Argo CD, Proxmox, OPNsense, Zot, Grafana,
  Homarr, Semaphore, NetBox, Defguard and step-ca.
- **Argo CD** logs in through Keycloak (`gitops/bootstrap/argocd/oidc/`, `values.yaml`).
- **Defguard** (LXC 104, edge in DMZ LXC 105) is the VPN; **Teleport** (LXC 106) is the access plane.
- SSH to `pve` and the CA host uses step-ca SSH certificates issued after a Keycloak login (`infra/tinyca/README.md`).

## GitOps

Argo CD is self-managed (`gitops/bootstrap/argocd/`). One root Application (`gitops/bootstrap/root.yaml`, applied once)
points at `gitops/apps/`, which holds:

- single Applications: `argocd`, `cilium`, `istio`, `kyverno-policies`;
- ApplicationSets that create one Application per `wave-N/<app>` directory and map the wave number to the Argo CD
  sync-wave: `infrastructure` (`gitops/infrastructure/wave-*`), `platform` (`gitops/platform/wave-*`),
  `ai-infrastructure` (`gitops/ai-infrastructure/wave-*`);
- `bootstrap` (Dragonfly cache, Argo CD OIDC and RBAC).

Apps are mostly Kustomize `helmCharts`; policy is `automated` with `selfHeal: true` and `prune: false`. Layout and the
SOPS workflow: `gitops/README.md`. `main` is what Argo CD syncs.

Wave contents: infrastructure wave 0 (cert-manager, Kyverno, Istio ingress, Piraeus, Spegel, CNPG, Crossplane, ExternalDNS,
sops-secrets-operator, metrics-server, Reloader), wave 1 (istio-csr, Hubble UI, Crossview, Crossplane Proxmox provider);
platform wave 0 (VictoriaMetrics, databases), wave 1 (Kiali, OTel Collector, Tempo, VictoriaLogs, SeaweedFS, Teleport
kube agent). The AI stack is described in `gitops/ai-infrastructure/README.md`.

Cluster bootstrap is the only imperative part: topf/`talosctl`, then Cilium via `just talos-cilium`, then Argo CD and the root
app (`infra/docs/CILIUM_ISTIO_AMBIENT_SETUP.md`, "Bootstrap order").

## Secrets

SOPS with an age key: rules in `.sops.yaml`, private key `key.txt.secret` (gitignored). Only `*.sops.yaml` / `*.sops.bin`
are committed; Kubernetes Secrets live next to the app as SOPS files (e.g. `gitops/bootstrap/argocd/oidc/argocd-oidc-keycloak.sops.yaml`) and
are decrypted in-cluster by the sops-secrets-operator (`gitops/infrastructure/wave-0/sops-secrets-operator/`). Talos secrets:
`infra/talos/talsecret.sops.yaml`.

## Policy and security

Kyverno 1.20 with CEL policies only (`gitops/infrastructure/wave-0/kyverno/`, `gitops/infrastructure/kyverno-policies/`);
baseline checks are in Audit. Talos PodSecurity admission defaults to `baseline` enforce with a short exemption list
(`infra/talos/control-plane/10-controlplane.yaml`). etcd secrets are encrypted at rest
(`infra/talos/control-plane/30-etcd-encryption.yaml.tpl`). gVisor on the RK1s for sandboxed workloads
(`infra/talos/class/rk1/30-gvisor.yaml`).

## What runs where

| In Proxmox LXC / VM / on OPNsense (Ansible, `infra/ansible/`) | In the cluster (Argo CD, `gitops/`) |
|---|---|
| Keycloak, LLDAP, oauth2-proxy, Zot, Defguard (+Edge), Teleport, Semaphore (+runner), Homarr, NetBox, ntfy, Grafana, Cockpit, Jellyfin and the media stack (`infra/ansible/vars/lxc.yaml`) | cert-manager, istio-csr, Cilium, Istio, Kyverno, Piraeus, Spegel, Argo CD |
| OPNsense: firewall, DHCP, AdGuard, Unbound, Caddy, WireGuard | Metrics/logs/traces (VictoriaMetrics, VictoriaLogs, Tempo, OTel Collector), Kiali, Hubble UI |
| step-ca on the Raspberry Pi (`infra/tinyca/`, not touched by Ansible patching) | AI stack, SeaweedFS, databases (CNPG) |
| Proxmox host `pve`, Talos control-plane VMs | Crossplane (observes the Proxmox guests: `gitops/infrastructure/wave-1/crossplane-proxmox/`) |

Services that must outlive or bootstrap the cluster (CA, identity, registry, DNS, VPN) deliberately stay outside it.

## Key decisions (still in force)

- **step-ca on a Raspberry Pi with a YubiKey root**, not in the cluster: a cluster rebuild never takes the root of trust
  with it (`infra/tinyca/README.md`, `docs/plans/2026-12-09-stepca-oidc-ssh-mtls.md`).
- **SOPS + age**, no secret store that needs the cluster: Git plus the age key is a full restore.
- **Cilium for L3/L4 and LB IPAM, Istio Ambient for mTLS/L7**, no CNI chaining; `bpf.masquerade: false` for Ambient
  (`CLAUDE.md` pitfalls #2–#3).
- **Cilium LB IPAM + L2 announcements** for LoadBalancer addresses; no separate load-balancer controller.
- **topf** (replaced talhelper, #187) for Talos configs, driven from `just` recipes.
- **Control planes on Proxmox VMs** (since 2026-12): etcd and the API server on SSD-backed storage instead of RK1 eMMC;
  workers are the RK1s only. A `pve` reboot takes the control plane down (`CLAUDE.md`).
- **Piraeus/LINSTOR replaced Longhorn** (#157, #160): in-kernel DRBD replication, lighter satellites, NVMe as a raw Talos volume.
- **Keycloak + LLDAP replaced Kanidm** (#105) as the identity stack.
- **Images and charts through Zot**, enforced by Kyverno, with core namespaces opting out so they never depend on it.
- **Kyverno CEL policies** (Kyverno 1.20 no longer runs legacy `ClusterPolicy`).
- **GitOps first**: Argo CD syncs `main`; imperative steps are limited to bootstrap and are called out where they exist.
