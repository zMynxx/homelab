# AdGuard Home Setup

AdGuard Home v1.0.0 running as an OPNsense plugin, **managed by Ansible**:
`infra/ansible/vars/adguard.yaml` → `just ansible-adguard` (`--check` to preview).
Settings owned by Ansible (upstreams, blocklists, rules, rewrites, users, UI address,
theme, log retention) are reverted on the next run if changed in the UI — edit the
vars file instead.

## Access

| | |
|---|---|
| **Web UI** | `https://adguard.opnsense.internal` (Caddy → `127.0.0.1:3000`) |
| **Break-glass** | `ssh -L 3000:127.0.0.1:3000 ansible@192.168.30.1`, then `http://localhost:3000` |
| **DNS** | port 53 on each VLAN gateway (`192.168.1.1`, `192.168.10.1`, `192.168.30.1`) |
| **Credentials** | user `admin`; password in `infra/ansible/inventory/group_vars/firewalls/secrets.sops.yaml` (+ KeePassXC) |

> DNS (port 53) is intentionally accessible from all VLANs.
> The web UI only listens on localhost; Caddy restricts it to `192.168.0.0/16`.
> SSO (oauth2-proxy) for the UI is currently disabled in `vars/routes.yaml`.
>
> VLAN 30 hosts must use the VLAN gateway `192.168.30.1` as their resolver — `192.168.1.1`
> does not answer DNS from VLAN 30 (verified 2026-11-30 on Proxmox `192.168.30.50`).

## Internal DNS

- **Per-VLAN wildcard:** `*.opnsense.internal` (and the apex) answers with the OPNsense
  address of the client's own VLAN, via `$dnsrewrite` user rules with `client=<cidr>`
  (`adguard_vlans`). Caddy listens on all of them, so new Caddy routes need no DNS step.
  DMZ (VLAN 20) has no wildcard. Unknown names also resolve to the VLAN `.1`.
- **Exact records** (`adguard_records`, e.g. tinyca, turing) are legacy rewrites and take
  precedence over the wildcard.

## How Ansible applies changes

Merges the owned keys into `/usr/local/AdGuardHome/AdGuardHome.yaml` (compares parsed YAML,
since AdGuard reformats the file on start) → backup (`AdGuardHome.yaml.ansible-bak`) →
`AdGuardHome --check-config` → stop/start via `configctl adguardhome` → verifies the
wildcard from each VLAN address and upstream resolution → restores the backup on failure.
A few seconds of DNS downtime per applied change; no restart when nothing changed.

Schema v35 gotcha: `users` is a **top-level** key (not under `http`); misplaced keys are
silently dropped on start.

## Install Directory (OPNsense)

```
/usr/local/AdGuardHome/
├── AdGuardHome          # binary
├── AdGuardHome.yaml     # config
├── agh-backup/          # plugin-managed backup snapshot
└── data/
    ├── filters/         # cached filter lists (auto-redownloaded)
    ├── querylog.json    # query log (rolling)
    ├── sessions.db      # auth sessions
    └── stats.db         # statistics
```

## Filter Lists

Defined in `adguard_filters` (ids = HostlistsRegistry `filterId`):

| Name | Purpose |
|---|---|
| AdGuard DNS filter | Core ad/tracker blocking |
| HaGeZi's Pro Blocklist | Ads/trackers (broad, low false-positive) |
| HaGeZi's Threat Intelligence Feeds | Malware, phishing, C2 |
| Phishing URL Blocklist (PhishTank/OpenPhish) | Phishing |
| Dandelion Sprout's Anti-Malware List | Malware |
| Scam Blocklist by DurableNapkin | Scam sites |

Avoid stacking overlapping general lists (HaGeZi Pro/Pro++/Ultimate, OISD Big).

## Known Gaps

- **No TOTP/MFA** on the AdGuard login. Mitigated by localhost bind + Caddy CIDR guard;
  re-enabling SSO in `vars/routes.yaml` would add Kanidm in front.
- UI TLS cert comes from Caddy's local CA until TinyCA ACME is healthy again.
