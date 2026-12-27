---
components: [adguard, dns, unbound, opnsense]
status: current
updated: 2026-12-13
---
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

Follows the AdGuard + Unbound layout from
[windgate.net](https://windgate.net/setup-adguard-home-opnsense-adblocker/):
clients → AdGuard (:53, filtering) → Unbound (`127.0.0.1:5353`: DNSSEC, DNS-over-TLS to
Quad9/Cloudflare) → dnsmasq (`127.0.0.1:53053`, DHCP leases + static hosts, for
`opnsense.internal` and the 192.168.x reverse zones). Private reverse DNS also goes to Unbound;
Quad9 DoH is only a fallback.

- **Caddy hosts:** every route in `infra/ansible/vars/routes.yaml` (plus
  `adguard_extra_caddy_hosts`, e.g. the GUI-defined `oauth2proxy`) gets a `$dnsrewrite` rule
  per VLAN answering with that VLAN's OPNsense address (`adguard_vlans`).
  `just ansible-routes` updates Caddy and these rules together. DMZ gets no answers.
- **Everything else** under `opnsense.internal` (DHCP leases and static hosts like `pve`,
  `turingpi-1`, defined in `infra/ansible/vars/dhcp.yaml`) is forwarded by Unbound to dnsmasq;
  unknown names are NXDOMAIN.
- **Static hosts** are dnsmasq static leases (`infra/ansible/vars/dhcp.yaml`). Unbound host
  overrides (`vars/unbound.yaml`) are only for names without a lease (e.g. `turing`).

## Unbound (Ansible-managed)

`infra/ansible/vars/unbound.yaml` → `just ansible-unbound` (`--check` to preview):
port 5353, DNSSEC, query forwarding of local names to dnsmasq, the 6 DNS-over-TLS forwarders
(Quad9 + Cloudflare) and host overrides. Applied over SSH through OPNsense's own Unbound
model (`roles/opnsense_model`: same validation as the GUI, `config.xml` backup on save),
then `configctl dns reload` + `unbound restart`. The DoT list and host overrides are
exclusive: entries added in the GUI are removed on the next run.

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

Defined in `adguard_filters` (ids = HostlistsRegistry `filterId`; custom lists use ids ≥ 1000000).
About 1.5M rules total.

| Name | Purpose |
|---|---|
| AdGuard DNS filter | Core ad/tracker blocking |
| HaGeZi's Pro++ Blocklist | Ads/trackers (aggressive, few false positives) |
| AdGuard DNS Popup Hosts filter | Popup ads |
| ph00lt0 Blocklist (custom) | Privacy-first: trackers, ad infra, scams, malware |
| HaGeZi's Threat Intelligence Feeds | Malware, phishing, C2 |
| Phishing URL Blocklist (PhishTank/OpenPhish) | Phishing |
| Phishing Army | Phishing |
| Dandelion Sprout's Anti-Malware List | Malware |
| ShadowWhisperer's Malware List | Malware |
| HaGeZi's Badware Hoster Blocklist | Badware hosting |
| HaGeZi's The World's Most Abused TLDs | Abused TLDs |
| Scam Blocklist by DurableNapkin | Scam sites |

Not enabled on purpose (breakage): HaGeZi DNS Rebind (plex.direct, nip.io), Encrypted
DNS/VPN Bypass (iCloud Private Relay, VPN apps), DynDNS. Avoid stacking OISD Big on top of
Pro++. False positive → add `'@@||domain^$important'` to `adguard_user_rules`.

Block-rate note: the Talos nodes generate most queries (pod search-domain expansion, e.g.
`*.svc.cluster.local.opnsense.internal`, answered NXDOMAIN locally by Unbound), which keeps
the dashboard's overall block % low. Judge filtering per real client in the query log.

## Known Gaps

- **No TOTP/MFA** on the AdGuard login. Mitigated by localhost bind + Caddy CIDR guard;
  re-enabling SSO in `vars/routes.yaml` would add oauth2-proxy (Keycloak) in front.
- UI TLS cert comes from Caddy's local CA until TinyCA ACME is healthy again.
