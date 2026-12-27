---
name: infrastructure
description: "Infrastructure — Ansible, Justfile, Proxmox, OPNsense. Use when working on: ansible, playbook, role, inventory, opnsense, proxmox, pve, lxc, caddy, adguard, unbound, dhcp, firewall, vlan, protectli, justfile, just, provision, infrastructure, iac, keycloak, lldap, defguard, teleport, zot, semaphore, pangolin, vps, truenas."
---

# Infrastructure — Ansible, Justfile

> Trigger: ansible, playbook, role, inventory, opnsense, proxmox, pve, lxc, caddy, adguard, unbound, dhcp, firewall, vlan, protectli, justfile, just, provision, infrastructure, iac, keycloak, lldap, defguard, teleport, zot, semaphore, pangolin, vps, truenas
>
> There is no Terraform in this repo. Everything outside the Kubernetes cluster is Ansible in `infra/ansible/`,
> driven by `just ansible-*` recipes. `infra/ansible/README.md` is the detailed reference; read it before changing anything.
> For a new LXC app use the `lxc-app` skill. For the cluster itself see `talos-cluster` and `gitops`.

## Infrastructure Components

| Component | Tool | Path | Purpose |
|-----------|------|------|---------|
| Proxmox host (`pve`) | Ansible | `infra/ansible/` (`base`, `updates`, `pve_oidc`, `pve_crossplane`) | Baseline, updates, Keycloak OIDC login, Crossplane API token |
| LXC containers | Ansible | `vars/lxc.yaml` + `roles/proxmox_lxc` | Create-only; `ctid` is the key; apps installed by community-scripts |
| Talos control-plane VMs | Ansible | `vars/vm.yaml` + `roles/proxmox_vm` | Create-only (`just ansible-vm`); join with topf, see `talos-cluster` |
| OPNsense (Protectli Vault) | Ansible | `vars/{firewall,vlans,interfaces,dhcp,security,wireguard,ddclient,...}.yaml` | Firewall, VLANs, interfaces, dnsmasq DHCP, CrowdSec/Q-Feeds, DDNS |
| Caddy routes (on OPNsense) | Ansible | `vars/routes.yaml` + `roles/caddy_route` | Reverse-proxy sites in `caddy.d/*.conf`; optional per-route SSO |
| AdGuard Home / Unbound | Ansible | `vars/adguard.yaml`, `vars/unbound.yaml` | DNS settings, blocklists, rewrites, DoT upstreams |
| Identity | Ansible | `vars/identities.yaml`, `vars/keycloak.yaml` | LLDAP (users/groups) + Keycloak (OIDC realm `homelab`, clients) |
| Access / VPN | Ansible | `roles/defguard*`, `roles/teleport*` | Defguard Core/Edge/Gateway, Teleport auth + SSH agents |
| Registry, apps | Ansible | `roles/{zot,oauth2_proxy,homarr,media,jellyfin,netbox,ntfy,grafana,semaphore}` | App configuration inside LXCs |
| Observability agents | Ansible | `roles/alloy` | Grafana Alloy on pve, LXCs and OPNsense |
| Certificates | Ansible + TinyCA | `roles/{ca_trust,ssh_ca,certs_check}`, `infra/tinyca/` | Root CA trust, SSH CA, cert health check; see `pki-certificates` |
| Talos configs | topf + just | `infra/talos/` | Not Ansible; see `talos-cluster` |
| TrueNAS storage | — | — | **Not managed in this repo** (listed as "future" in `infra/README.md`). In-cluster storage is Piraeus/LINSTOR. |

`network/ansible/` (API-based VLANs/aliases/firewall rules, `just network-*` recipes) is legacy and is being replaced
by `infra/ansible`; do not extend it.

## Physical Hardware

| Device | Role | Notes |
|--------|------|-------|
| **Protectli Vault** | Firewall/router | Dedicated appliance running OPNsense (+ Caddy, AdGuard, Unbound, dnsmasq) |
| **Proxmox host (`pve`)** | Hypervisor | `192.168.30.50`; runs the LXC apps and the 3 Talos control-plane VMs |
| **TuringPi2** | Kubernetes workers | RK1 compute modules running Talos Linux |
| **Raspberry Pi (`rpi`)** | Certificate authority | TinyCA: step-ca + YubiKey, `192.168.10.37` |

## Identity, Reverse Proxy & SSO (Current)

| Component | Location | Role |
|-----------|----------|------|
| **Caddy** | OPNsense (Protectli Vault) | Reverse proxy for internal services, certs from step-ca via ACME; routes from `vars/routes.yaml` |
| **LLDAP** | LXC 109 | User/group directory, reconciled from `vars/identities.yaml` |
| **Keycloak** | LXC 113 | OIDC provider (realm `homelab`, LLDAP federation, clients from `vars/keycloak.yaml`) |
| **oauth2-proxy** | LXC 102 | Caddy forward-auth SSO for apps without native OIDC |
| **Defguard** | LXC 104 (Core), LXC 105 (Edge, DMZ) | VPN + public edge |
| **Teleport** | LXC 106 | Access plane (SSH/kube) |
| **Semaphore** | LXC 107 (+ runner LXC 116) | Runs scheduled Ansible jobs (identity reconcile, cert health check) |

Keycloak is **not** on the OPNsense box. Never add an Ansible-managed host in the Caddy GUI as well (duplicate site error).

## Public Access via Pangolin (Planned)

Not implemented. Today, public/remote access is Defguard Edge in the DMZ (LXC 105). If a VPS running Pangolin is added later
it would provide an outbound-tunnel entry point without port forwarding.

```
Internet → VPS (Pangolin) → WireGuard/Tunnel → OPNsense/Caddy → Cluster / LXC apps
```

### Design Notes
- **No port forwarding** — Pangolin would establish an outbound tunnel from the homelab to the VPS.
- Caddy stays on OPNsense; Pangolin would tunnel traffic to it.
- Public TLS termination strategy TBD (Caddy on VPS vs Caddy on OPNsense).
- No directory exists for it yet. When it is built, model it like the other hosts: an inventory group in
  `infra/ansible/inventory/hosts.yaml`, a role in `roles/`, a playbook in `playbooks/` and a `just ansible-*` recipe.

## Ansible Conventions

### Layout (`infra/ansible/`)
```
ansible.cfg            # inventory = inventory/hosts.yaml, roles_path = roles, community.sops vars plugin
requirements.yaml      # collections (`just ansible-deps`, installed to ./collections, gitignored)
inventory/
  hosts.yaml           # groups: linux (proxmox, debian_hosts, lxc), stepca, teleport_agents, firewalls
  group_vars/<group>/  # main.yaml + secrets.sops.yaml (SOPS-encrypted)
  host_vars/<host>/    # per-host vars + secrets.sops.yaml
vars/<topic>.yaml      # desired state per area: lxc, vm, firewall, vlans, dhcp, routes, identities, ...
roles/<snake_case>/    # tasks/main.yaml, defaults/main.yaml, templates/, handlers/
playbooks/<kebab>.yaml # one per area; site.yaml, bootstrap.yaml, maintenance.yaml are the generic ones
docs/                  # opnsense-bootstrap.md
```

### Rules
1. **Desired state lives in `vars/*.yaml`**; roles reconcile toward it. Change the vars file, not the role, for routine changes.
2. **Secrets** → `secrets.sops.yaml` in `group_vars/` or `host_vars/` (SOPS + age, decrypted at runtime). Never plaintext. Ad-hoc `ansible` commands need `SOPS_AGE_KEY_FILE=<repo>/key.txt.secret`; the `just` recipes set it.
3. **Connection user**: `ansible` (key via the KeePassXC SSH agent), created by `playbooks/bootstrap.yaml` (`just ansible-bootstrap <host>`). Private keys are never in the repo.
4. **LXC containers** are reached with `community.proxmox.proxmox_pct_remote` (SSH to pve, `sudo pct exec <vmid>`), no SSH inside. Each new container needs `vars/lxc.yaml`, an inventory entry with `proxmox_vmid`, and a dnsmasq static lease in `vars/dhcp.yaml`.
5. **Idempotency** — every task must be safe to run multiple times; `--check`/`--diff` should work.
6. **OPNsense changes are risky**: firewall/DHCP applies arm a timed `config.xml` auto-restore and verify over a new SSH connection before disarming (`roles/opnsense_rollback`). Always `--check` first; interface changes to WAN/management need `-e opnsense_legacy_force=true`.
7. **Vars/role pairs for OPNsense** use `opnsense_model` (MVC model fields over SSH) or `opnsense_legacy` (flat `config.xml` sections).
8. Read the header comment of each `vars/*.yaml` before editing: it states what the role will and won't do (e.g. `vars/vm.yaml` and `vars/lxc.yaml` are create-only, so changes to existing guests are applied by hand).

## Justfile (Task Runner)

Entry point is `.justfile` (repo root); it imports `just/talos.just`, `just/observability.just`, `just/network.just`,
`just/ansible.just` and `just/ai.just`, and defines the `sops-*` recipes. The default recipe runs `just --choose`.

### Ansible recipes (`just/ansible.just`)
All run from `infra/ansible/` with `SOPS_AGE_KEY_FILE` set. Run `just --list` for the full set. Main groups:
- **Setup / hosts**: `ansible-deps`, `ansible-ping`, `ansible-bootstrap <host> [user]`, `ansible-update[-check]`, `ansible-ssh-ca`
- **Proxmox guests**: `ansible-lxc`, `ansible-vm`, `ansible-pve-oidc`, `ansible-pve-crossplane-token` / `-revoke`
- **Identity**: `ansible-lldap`, `ansible-keycloak`, `reconcile-identity`
- **OPNsense / network**: `ansible-routes`, `ansible-adguard`, `ansible-unbound`, `ansible-dhcp`, `ansible-firewall`, `ansible-vlans`, `ansible-interfaces`, `ansible-security`, `ansible-ddclient`, `ansible-wireguard`, `ansible-opnsense-oidc`
- **Apps**: `ansible-zot`, `ansible-oauth2-proxy`, `ansible-defguard*`, `ansible-teleport*`, `ansible-homarr`, `ansible-media`, `ansible-jellyfin`, `ansible-netbox[-sync]`, `ansible-ntfy`, `ansible-grafana`, `ansible-alloy`, `ansible-semaphore[-runner]`
- **Certificates**: `ansible-certs-trust`, `ansible-certs-check`, `ansible-certs-renew`

### Rules for New Recipes
1. Operational tasks belong in a `just/*.just` recipe, not ad-hoc scripts.
2. Ansible recipes follow the pattern in `just/ansible.just`: `ansible-<name> *ARGS:` → `cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/<name>.yaml --diff {{ARGS}}` so `--check` and `--limit` pass through.
3. Multi-line recipes use a `#!/usr/bin/env bash` shebang with `set -euo pipefail`, or `[script("bash")]`.
4. Add a comment line above each recipe describing what it does (it becomes the `just --list` text).
5. Destructive operations need an explicit confirmation step or a clear opt-in flag (e.g. `-e pve_crossplane_rotate=true`).

## Network Topology

VLANs on OPNsense (details in `network/README.md`, `vars/vlans.yaml`, `vars/dhcp.yaml`):

| VLAN | Purpose | Subnet |
|------|---------|--------|
| 10 | Management | `192.168.10.0/24` (`rpi`/TinyCA `.37`) |
| 20 | DMZ | `192.168.20.0/24` (Defguard Edge) |
| 30 | Internal apps | `192.168.30.0/24` (pve `.50`, zot `.63`) |

Cluster (VLAN 30): API VIP `192.168.30.99`, control planes `.110–.112` (Proxmox VMs), workers `.103–.105` (RK1),
Cilium LB IPAM pool `192.168.30.200–.215` (`gitops/infrastructure/cilium/lb-ipam-pool.yaml`). The VLAN 30 DHCP range ends at `.199`.
Internal DNS names are `*.opnsense.internal` (`homelab_domain` in `inventory/group_vars/all/main.yaml`).

When adding new infrastructure, check `vars/dhcp.yaml`, `vars/lxc.yaml` and `vars/vm.yaml` to avoid IP/MAC/ctid conflicts.
