---
components: [ansible, proxmox, lxc, opnsense, keycloak, lldap, defguard, zot]
status: current
updated: 2026-12-23
---
# Ansible

Manages homelab servers outside the Talos cluster:

- **Maintenance** — baseline config + package updates on Debian/Ubuntu/Proxmox hosts
- **LXC** — create Proxmox containers (`pct`) and manage them via `pct exec` (no SSH inside)
- **LLDAP** — user/group directory in LXC 109 (community-scripts install); people and groups reconciled from `vars/identities.yaml`
- **Keycloak** — OIDC provider in LXC 113 (community-scripts install): `homelab` realm, LLDAP federation, clients from `vars/keycloak.yaml`
- **oauth2-proxy** — Caddy forward_auth in LXC 102 (community-scripts install, config by Ansible)
- **Zot** — OCI registry + pull-through cache in LXC 103 (community-scripts install, config by Ansible)
- **Defguard** — VPN core 2.2.1 in LXC 104 (apt package + PostgreSQL; UI steps in `roles/defguard/defaults/main.yaml`)
- **Defguard Edge** — public Edge 2.2.1 + Caddy (Dynu DNS-01) in DMZ LXC 105 (apt package; Core steps in `roles/defguard_edge/defaults/main.yaml`)
- **Teleport** — access plane (auth + proxy + SSH, v19 CE) in LXC 106 behind Caddy (community-scripts install, config by Ansible; local users + passkeys)
- **Teleport agents** — install + join the SSH agent on hosts in the `teleport_agents` group (token minted per run, nothing stored)
- **Defguard config** — Core settings over its REST API: users and groups (from `vars/identities.yaml`), location, MFA flow, firewall ACLs, enterprise settings (`vars/defguard_config.yaml`)
- **Caddy routes** — add/remove reverse-proxy sites on OPNsense (`caddy.d/*.conf`)
- **AdGuard Home** — DNS settings, blocklists, rewrites and UI auth on OPNsense
- **OPNsense DHCP** — dnsmasq ranges + static hosts (replaced ISC); Unbound forwards local names to it
- **OPNsense firewall** — aliases, filter rules and outbound NAT, exclusive, with a timed auto-restore on every apply
- **OPNsense VLANs** — VLAN devices on the trunk (add/update only)
- **OPNsense interfaces** — interface assignments and addressing (guarded: WAN + management link)
- **OPNsense security** — CrowdSec, Q-Feeds settings, CrowdSec hub collections, plugin drift report
- **Unbound** — resolver behind AdGuard (DoT upstreams, DNSSEC, host overrides) on OPNsense

## Layout

```
ansible.cfg              # inventory, roles path, community.sops vars plugin
requirements.yaml        # collections
inventory/
  hosts.yaml             # groups: linux (proxmox, debian_hosts, lxc), teleport_agents, firewalls (opnsense)
  group_vars/all/        # main.yaml + secrets.sops.yaml (SOPS-encrypted)
  group_vars/proxmox.yaml
  group_vars/firewalls/  # secrets.sops.yaml (AdGuard admin, Q-Feeds API key, CrowdSec enroll key)
vars/
  lxc.yaml               # Proxmox containers (create-only, ctid = key)
  teleport.yaml          # Teleport cluster resources (roles, join tokens) applied with tctl create
  identities.yaml        # people, groups, service accounts: LLDAP (full reconcile), Defguard
  keycloak.yaml          # Keycloak OIDC clients (secrets → host_vars/keycloak SOPS)
  routes.yaml            # desired Caddy routes
  adguard.yaml           # AdGuard settings, upstreams, blocklists, per-VLAN Caddy answers
  dhcp.yaml              # dnsmasq settings, DHCP ranges, static hosts
  firewall.yaml          # OPNsense aliases, ordered filter rules, outbound NAT (exclusive)
  vlans.yaml             # OPNsense VLAN devices (parent, tag, device name)
  interfaces.yaml        # OPNsense interface assignments (exact per interface)
  security.yaml          # plugin list, CrowdSec settings + collections, Q-Feeds settings
  defguard_config.yaml   # Defguard groups (mirrored from identities.yaml), location, MFA flow, ACLs, enterprise settings
  unbound.yaml           # Unbound general settings, DoT forwarders, host overrides
roles/
  admin_user/            # ansible user, authorized keys, NOPASSWD sudo
  ca_trust/              # the one Homelab Root CA copy: fingerprint-checked, into Debian/FreeBSD trust (playbooks/certs-trust.yaml)
  step_cli/              # step CLI + bootstrap (trust comes from ca_trust)
  ssh_hardening/         # no password login, no root login (prohibit-password on Proxmox)
  base/                  # timezone, base packages, unattended security upgrades
  updates/               # apt dist-upgrade, autoremove, optional reboot
  proxmox_lxc/           # create missing containers from a template, start, wait for DHCP
  lldap/                 # LLDAP config, admin from SOPS, users/groups reconcile
  keycloak/              # Keycloak service, admin, homelab realm, LLDAP federation, OIDC clients
  oauth2_proxy/          # config.toml for the community-scripts oauth2-proxy install
  zot/                   # config.json for the community-scripts zot install (Trivy CVE scan, disk storage)
  defguard/              # Defguard Core 2.2.1 (apt repo, PostgreSQL, systemd)
  defguard_config/       # Defguard Core config via REST API (GET → compare → PUT on diff; ACL apply step)
  defguard_edge/         # public Defguard Edge 2.2.1 + Caddy with caddy-dns/dynu (apt repo, systemd)
  adguard/               # merge owned keys into AdGuardHome.yaml, validate, restart, verify, rollback
  opnsense_model/         # set OPNsense MVC model fields over SSH (GUI validation, config backup)
  opnsense_legacy/       # manage flat legacy config.xml sections over SSH (diff, guards, backup)
  opnsense_rollback/     # timed config.xml auto-restore (arm/disarm/restore) for risky applies
  teleport/              # teleport.yaml for the community-scripts install (v19 channel, multiplex behind Caddy, first admin invite)
  teleport_agent/        # Teleport apt repo + SSH agent joined with a per-run token from the auth host
  caddy_route/           # template site.conf.j2 into caddy.d, validate (rollback on error), reload
playbooks/
  bootstrap.yaml  site.yaml  maintenance.yaml  adguard.yaml  unbound.yaml  dhcp.yaml  firewall.yaml  vlans.yaml  interfaces.yaml  security.yaml  lxc.yaml  lldap.yaml  keycloak.yaml  routes.yaml  defguard.yaml  defguard-edge.yaml  teleport.yaml  teleport-agent.yaml  defguard-config.yaml
```

## Setup

```bash
brew install ansible
just ansible-deps            # ansible-galaxy collection install -r requirements.yaml
```

Hosts live in `inventory/hosts.yaml`. Secrets go in SOPS files next to
the vars they belong to (`inventory/host_vars/<host>/secrets.sops.yaml` or
`inventory/group_vars/<group>/secrets.sops.yaml`); the `just` recipes set
`SOPS_AGE_KEY_FILE` to the repo-root `key.txt.secret`.

## Bootstrap (once per host)

1. Add your public key to `admin_authorized_keys` in `inventory/group_vars/all/main.yaml`.
2. SSH to the host once so its host key is in `~/.ssh/known_hosts`.
3. `just ansible-bootstrap <host>` (prompts for that host's root password), or
   `just ansible-bootstrap <host> <user>` for a sudo user (also prompts for the sudo password).

It creates the `ansible` user, trusts TinyCA, checks that key login + sudo work,
and only then disables password/root SSH login. OPNsense is excluded — follow
[docs/opnsense-bootstrap.md](docs/opnsense-bootstrap.md) (GUI).

## Usage

```bash
just ansible-ping
just ansible-update-check                         # dry run
just ansible-update --limit debian_hosts
just ansible-update -e updates_allow_reboot=true  # reboot if /var/run/reboot-required
just ansible-lxc
just ansible-lldap --check                       # preview LLDAP users/groups
just ansible-keycloak
just ansible-oauth2-proxy
just ansible-zot
just ansible-routes
just ansible-defguard-config --check              # preview Defguard Core config changes
just ansible-adguard --check                      # preview AdGuard changes
just ansible-adguard
just ansible-dhcp --check                         # preview DHCP/dnsmasq changes
just ansible-firewall --check                     # preview alias/rule changes
just ansible-vlans --check                        # preview VLAN device changes
just ansible-interfaces --check                   # preview interface changes
just ansible-security --check                     # preview CrowdSec / Q-Feeds changes
just ansible-unbound --check                      # preview Unbound changes
just ansible-unbound
```

## Status

- Maintenance, Caddy routes, AdGuard, Unbound, OPNsense DHCP, firewall, VLANs, interfaces + security plugins: working
- `network/ansible` (API-based VLANs/aliases/firewall rules) is legacy, kept until fully ported
- ISC DHCP removed (plugin uninstalled via `opnsense_plugins_absent`, config section deleted)

Firewall applies: `playbooks/firewall.yaml` saves a copy of `config.xml` and arms a 3-minute
auto-restore on the box before writing, reloads pf, then verifies over a **new** SSH connection
plus DNS and only then disarms. A failed check restores immediately; a lost connection is
restored by the timer. `-e firewall_expect_identical_ruleset=true` also requires the compiled
pf NAT + filter ruleset to be unchanged per interface (for refactors). (routes: firewall, ntop, argocd, adguard)
- LXC + LLDAP + Keycloak + oauth2-proxy: working (CT 100 cockpit, CT 102 oauth2-proxy, CT 103 zot, CT 109 lldap, CT 113 keycloak)
  Containers with `community_script:` in `vars/lxc.yaml` are created by that community-scripts
  script (unattended); the role pins its storage in `/usr/local/community-scripts/default.vars`.

Containers (`lxc` group) connect with `community.proxmox.proxmox_pct_remote`: SSH to pve as
`ansible`, `sudo pct exec <vmid>`. Each new container needs an entry in `vars/lxc.yaml`, the
inventory (`proxmox_vmid`) and a dnsmasq static lease for its MAC (`vars/dhcp.yaml`).

AdGuard details: [network/ADGUARD_SETUP.md](../../network/ADGUARD_SETUP.md).
Ad-hoc `ansible` commands need `SOPS_AGE_KEY_FILE=<repo>/key.txt.secret` (the `just`
recipes set it) because `group_vars/firewalls/` holds a SOPS file.

DNS: `just ansible-routes` also gives each route a per-VLAN AdGuard answer (the client's
own VLAN `.1`), so new Caddy routes need no DNS step. Never add an Ansible-managed host in
the caddy-os GUI too (duplicate site error).
