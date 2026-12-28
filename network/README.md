---
components: [opnsense, network, ansible, vlans, unifi]
status: current
updated: 2026-12-28
---
# Network

Index for `network/`: runbooks, design notes and encrypted device backups for the homelab
network (OPNsense firewall/router, UniFi switch, Ruckus AP).

## Where config lives now

**OPNsense configuration is owned by Ansible in [`infra/ansible/`](../infra/ansible/README.md).**
Do not hand-maintain copies of rules, VLANs or DNS settings in docs; read the vars files.

| Topic | Source of truth | Apply |
|-------|-----------------|-------|
| Firewall aliases, rules, outbound NAT | `infra/ansible/vars/firewall.yaml` | `just ansible-firewall` |
| VLAN devices (10 / 20 / 30 on `igc1`) | `infra/ansible/vars/vlans.yaml` | `just ansible-vlans` |
| Interface assignments and addressing | `infra/ansible/vars/interfaces.yaml` | `just ansible-interfaces` |
| DHCP (dnsmasq) ranges and static hosts | `infra/ansible/vars/dhcp.yaml` | `just ansible-dhcp` |
| AdGuard Home | `infra/ansible/vars/adguard.yaml` | `just ansible-adguard` |
| Unbound | `infra/ansible/vars/unbound.yaml` | `just ansible-unbound` |
| CrowdSec, Q-Feeds, plugin list | `infra/ansible/vars/security.yaml` | `just ansible-security` |
| Defguard VPN | `infra/ansible/vars/defguard_config.yaml`, `vars/wireguard.yaml` | `just ansible-defguard-config` |
| Caddy reverse-proxy routes | `infra/ansible/vars/routes.yaml` | `just ansible-routes` |

Use `--check` to preview any of them. One-time OPNsense access setup (the `ansible` user,
key and sudo) is in [`infra/ansible/docs/opnsense-bootstrap.md`](../infra/ansible/docs/opnsense-bootstrap.md).
Addresses of the Talos cluster are in `CLAUDE.md` ("Cluster Details").

`network/ansible/` and the `just network-*` recipes (`just/network.just`) are the **legacy**
API-based flow (aliases / rules / VLANs through the OPNsense REST API). Use `infra/ansible/`
instead; the legacy directory is kept for reference. `just unifi-backup` in the same file is
still current.

## Docs

| Doc | Status | What it is |
|-----|--------|------------|
| [ADGUARD_SETUP.md](./ADGUARD_SETUP.md) | current | AdGuard Home → Unbound → dnsmasq DNS chain and its Ansible vars |
| [DEFGUARD_VPN.md](./DEFGUARD_VPN.md) | current | Defguard remote-access VPN design, topology and ACL layers |
| [OPNSENSE_2FA_BEST_PRACTICES.md](./OPNSENSE_2FA_BEST_PRACTICES.md) | current | Safe TOTP 2FA rollout procedure for OPNsense |
| [OPNSENSE_2FA_RECOVERY.md](./OPNSENSE_2FA_RECOVERY.md) | historical | April 2026 2FA lockout and single-user-mode recovery (the recovery steps still apply) |
| [SERIAL_CONSOLE_RECOVERY_STEPS.md](./SERIAL_CONSOLE_RECOVERY_STEPS.md) | historical | Serial-console walkthrough used for that recovery |
| [UNIFI_MAIN_SWITCH_MIGRATION.md](./UNIFI_MAIN_SWITCH_MIGRATION.md) | historical | CUDY removal and UniFi adoption; still the reference for switch ports and controller adoption |
| [FIREWALL_RULES.md](./FIREWALL_RULES.md) | historical | April 2026 rule matrix; replaced by `vars/firewall.yaml` |
| [NETWORK_SETUP.md](./NETWORK_SETUP.md) | historical | Early network architecture write-up; replaced by the Ansible vars and the docs above |
| [MANAGEMENT_ACCESS_SECURITY.md](./MANAGEMENT_ACCESS_SECURITY.md) | historical | Management-VLAN isolation plan; rules now in `vars/firewall.yaml` |
| [OPNSENSE_SSH_SETUP.md](./OPNSENSE_SSH_SETUP.md) | historical | Manual root-key SSH setup; replaced by the `ansible` user bootstrap |
| [QFEEDS_IDS_SETUP.md](./QFEEDS_IDS_SETUP.md) | historical | Q-Feeds rules and Suricata rollout notes; rules now in `vars/firewall.yaml` |
| [VLAN_COMPLETION_GUIDE.md](./VLAN_COMPLETION_GUIDE.md), [VLAN_IMPLEMENTATION_SUMMARY.md](./VLAN_IMPLEMENTATION_SUMMARY.md), [VLAN_TEST_RESULTS.md](./VLAN_TEST_RESULTS.md) | historical | April 2026 VLAN rollout guide, summary and test results |

## Backups and secrets

Encrypted with SOPS + age (see `CLAUDE.md` for the key and decrypt command); only the encrypted
files are committed.

| Path | Contents |
|------|----------|
| `opnsense-backups/opnsense-config.sops.bin` | OPNsense `config.xml` export |
| `unifi-backups/unifi-config.sops.bin` | UniFi controller `.unf` backup; refresh with `just unifi-backup` |
| `ruckus-backups/ruckus-config.sops.bin` | Ruckus R720 AP configuration backup |
| `adguard-backups/` | AdGuard Home config snapshots (`AdGuardHome.sops.yaml` encrypted; `AdGuardHome.yaml` is a redacted copy with placeholder credentials) |
| `secrets.sops.yaml` | Credentials for the legacy `network/ansible/` flow |
| `images/unifi/` | Screenshots used by the UniFi migration doc |
