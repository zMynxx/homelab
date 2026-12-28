---
components: [defguard, vpn, wireguard, keycloak, opnsense]
status: current
updated: 2026-12-13
---
# Defguard Remote-Access VPN — Design

**Last Updated**: December 6, 2026  
**Status**: ✅ Phases 1–5 done. Remote access to the Zot UI works from an enrolled iPhone; everything else is denied

---

## Overview

Remote access to the homelab with [Defguard](https://docs.defguard.net) 2.2.x (WireGuard).
People and groups are declared in `infra/ansible/vars/identities.yaml`; login is OIDC
through Keycloak (realm `homelab`). Each VPN client gets
least-privilege access to named services. Phase 1 exposes only the Zot UI; later phases add more services and full VLAN
access for admins.

### Decisions

| Topic | Decision | Reason |
|---|---|---|
| Inbound path | ISP router port-forwards TCP 443 + UDP 51820 to OPNsense WAN (192.168.7.63); ISP router DMZ stays **off** | PPPoE public IPv4 176.229.89.77, no CGNAT |
| Public name | New Dynu DDNS hostname `vpn.ezgateway.net`, updated by OPNsense `os-ddclient` (web-based IP check) | PPP IP is dynamic; OPNsense WAN is private, so ddclient must use a web check |
| Gateway | Official Defguard OPNsense plugin on `opt3` / `wg0` | Native routing/NAT/PF; reuses existing interface stub + SNAT rule |
| Core | New LXC 104 (VLAN 30), `.deb` package + local PostgreSQL, Ansible role | Matches the Zot LXC pattern; Docker-in-LXC is unsupported |
| Edge | LXC 105 in DMZ (VLAN 20, 192.168.20.10), only public HTTPS service | Keeps the internet-facing service off VLAN 30 |
| Edge TLS | Caddy inside CT 105 (build with `caddy-dns/dynu`) terminates TLS for `vpn.ezgateway.net` and proxies to the Edge's local HTTP (127.0.0.1:8080). In Core the External URL cert is set to "none" | The Edge's built-in ACME supports HTTP-01 only (port 80) and can't load certs from disk. Caddy uses DNS-01, so port 80 stays closed, and the issuer can switch to TinyCA ACME later. OPNsense's Caddy is not used because exposing it on WAN would expose every internal route |
| OIDC provider (Keycloak) | **Internal only** — never exposed | Smaller attack surface; OIDC is used for enrollment/dashboard from home |
| Per-connection MFA | Defguard TOTP (or mobile biometrics) via Defguard client | Works without a public IdP; free tier |
| IPv6 | Out of scope for phase 1 | Revisit later (ISP has native IPv6) |
| License | Defguard Business (free registration: ≤10 users, 1 location) | External OIDC + Firewall/ACL require Business |

---

## Topology

```
Internet
   │  vpn.ezgateway.net → 176.229.89.77
   ▼
ISP router 192.168.7.1   (forward TCP 443, UDP 51820 → 192.168.7.63; reserve .63 for OPNsense)
   ▼
OPNsense WAN 192.168.7.63 (igc0)
   ├─ UDP 51820 ─► Defguard Gateway (plugin) on opt3/wg0, VPN net 192.168.40.0/24
   │                 ACLs enforced in PF anchor defguard/* + opt3 interface rules
   │                    │
   │                    ▼
   │               Caddy 192.168.30.1:443 ─► zot.opnsense.internal    → 192.168.30.63:5000
   │                                     └─► keycloak.opnsense.internal → 192.168.30.69:8080
   │
   └─ TCP 443 (port forward) ─► Caddy (LE via Dynu DNS-01) → Defguard Edge, DMZ LXC 105 192.168.20.10
                                    ▲ gRPC 50051 (mTLS)
Defguard Core + Postgres, LXC 104 192.168.30.64 ──┘
   ├─ gRPC 50066 ─► Gateway on OPNsense (source restricted to Core only)
   └─ OIDC ───────► Keycloak 192.168.30.69 (realm homelab, client `defguard`)
```

### Addressing

| Item | Value |
|---|---|
| VPN tunnel net | 192.168.40.0/24 (OPNsense `wg0` = 192.168.40.1) |
| Core LXC | ctid 104, 192.168.30.64 (static dnsmasq host) |
| Edge LXC | 192.168.20.10 (static dnsmasq host) |
| WireGuard port | UDP 51820 |
| Core UI | `defguard.opnsense.internal` (Caddy route, internal only) |
| Edge URL | `https://vpn.ezgateway.net` |

---

## Authentication — OIDC (moving to Keycloak)

People and groups are declared in `infra/ansible/vars/identities.yaml` (LLDAP is reconciled from
it with `just ansible-lldap`; Keycloak federates LLDAP read-only). The Keycloak client
`defguard` is declared in `vars/keycloak.yaml` (gate: `defguard-users`/`defguard-admins`), and
Defguard's provider setting comes from `defguard_config_openid_provider` in
`vars/defguard_config.yaml` (`just ansible-defguard-config`; set `defguard_config_openid_force:
true` once after rotating the client secret). Logins match users by OpenID sub, then by email.

- Groups: `defguard-users` (only members may log in), `defguard-admins`.
- OIDC client `defguard`:
  - Redirect URIs: `https://defguard.opnsense.internal/auth/callback`,
    `https://vpn.ezgateway.net/openid/callback`, `https://vpn.ezgateway.net/openid/mfa/callback`
  - Scopes: `openid profile email`
  - Defguard does not send a PKCE challenge and accepts only RS256 ID tokens
  - Usernames: Defguard usernames are the person's `name` (`lior`), not `lldap_name`
  - No custom claims: `roles/defguard_config` pre-creates each person as a Defguard user
    (name from `given_name`/`family_name` in `identity_persons`). On first login Defguard links the
    user by email and reads those claims only when it creates a new account.
- Edge adoption: an Edge accepts adoption only for 10 minutes after it starts. Restart
  `defguard-proxy` right before adopting it.
- Client secret: stored in the Defguard UI (external provider settings), kind `Custom`,
  `create_account: true`.

> ⚠️ Identity groups are **not** synced into Defguard by the OIDC provider. The provider decides
> *who can log in*; `roles/defguard_config` mirrors the groups from `vars/identities.yaml`, and
> Defguard groups decide *what they can reach*.

### Remote flow

1. **At home**: user logs in to Core via OIDC, enrolls a device in the Defguard client, sets up TOTP.
2. **Away**: Defguard client → Edge (443) for the MFA handshake → WireGuard tunnel to gateway (51820).

Plain WireGuard `.conf` exports bypass per-connection MFA. Use the Defguard client only.

---

## Authorization — least privilege

Defguard ACLs operate at L3/L4 only (IP, port, protocol). Caddy fronts every UI on
`192.168.30.1:443`, so per-service restriction needs three layers:

| Layer | Phase 5 rule (live) |
|---|---|
| Defguard location `homelab` | Allowed IPs `192.168.30.1/32, 192.168.40.1/32`; DNS `192.168.40.1, opnsense.internal`; default policy **Deny**; allowed groups: everyone (`allow_all_groups`); MFA flow `totp-or-biometric` |
| Defguard Firewall rule per app, e.g. `zot` (groups `zot-users`, `zot-admins`; generated from `vpn: true` routes) | destinations `DNS` (192.168.40.1 TCP/UDP 53) and `Caddy` (192.168.30.1 TCP 443) |
| OPNsense `opt3` rule (`vars/firewall.yaml`) | non-quick pass; the `defguard/wg0` anchor (tail) decides |
| Caddy allowlist (`vars/routes.yaml`, `caddy_route` defaults) | default = LAN, VLAN10, VLAN30; `vpn: true` adds 192.168.40.0/24 (apps and `keycloak`) |
| AdGuard (`vars/adguard.yaml` `Defguard_VPN`, `vpn_only`) | VPN net resolves only `vpn: true` routes, to 192.168.30.1 |
| CrowdSec (`vars/security.yaml` `crowdsec_allowlists`) | 192.168.40.0/24 allowlisted |

**DNS gotcha:** AdGuard listens on `*:53`, so a query to 192.168.30.1 arriving over `wg0`
is answered *from* 192.168.40.1; iOS drops replies from the wrong address. Clients must use
the tunnel address 192.168.40.1 as DNS, and it must be in Allowed IPs, or DNS leaks to the
carrier and fails. Clients only pick up location changes after refreshing the instance in
the app (or re-enrolling).

**Enrollment:** the OIDC provider is internal and the Edge isn't reachable from inside (no NAT
reflection), so devices enroll with a one-time token: Core → Users → <user> → Add device →
Defguard client, then add the instance in the app over mobile data. Keep the client on
"Predefined" traffic; "All traffic" routes everything into the tunnel, where default-deny
drops it.

Keycloak must be reachable inside the tunnel because the apps' UI logins redirect the browser to it (`keycloak` route has `vpn: true`).

### Managed by Ansible

`just ansible-defguard-config` (`roles/defguard_config`, desired state in
`infra/ansible/vars/defguard_config.yaml`) manages Core through its REST API. It reads the live state,
compares, and writes only on a diff; `--check` shows the plan. Objects not listed are reported, never deleted.

| Managed | Notes |
|---|---|
| Users | Created from `identity_persons` (no password), profile fields updated; others reported, never deleted |
| Groups + membership | Every `identity_groups` entry mirrored 1:1; `defguard-admins` is `is_admin` plus the break-glass `lior.dux`; built-in `admin` = `[lior.dux]`; `user` left unmanaged |
| Location `homelab` | Update only, including the MFA flow assignment (written through the location PUT) |
| MFA flow `totp-or-biometric` | |
| Firewall destinations, aliases, rules | Staged as drafts, then applied (`defguard_config_apply_acl`, default true) |
| Enterprise `client_traffic_policy` | |

Manual: license, OIDC provider, gateways/edges, creating new
locations, `group_client_traffic_policies`. The API token is `defguard_api_token` in
`inventory/host_vars/defguard/secrets.sops.yaml`.

### Expansion

- **More services** (app access == local + VPN access): set `vpn: true` on the app's route in
  `vars/routes.yaml`, then `just ansible-routes` (Caddy allowlist + AdGuard answer) and
  `just ansible-defguard-config` (generates a Defguard rule named after the app for
  `<app>-users` / `<app>-admins` → DNS + Caddy). Who may *use* the app stays with the app's own
  own login. All VPN apps share Caddy's address, so the network rule can't separate them.
  A non-Caddy destination needs a hand-written rule in `defguard_config_acl_static_rules`.
- **Admins**: Defguard group `vpn-admins` → Allowed IPs `192.168.30.0/24` (later VLAN 10), matching firewall rules.

---

## Firewall / NAT changes (OPNsense, Ansible)

| Where | Rule |
|---|---|
| WAN | pass UDP 51820 → WAN address |
| WAN NAT port-forward | TCP 443 → 192.168.20.10:443 (Edge) |
| opt5 → opt4 | pass TCP 192.168.30.64 → 192.168.20.10:50051 (Core → Edge) |
| Self | pass TCP 192.168.30.64 → 192.168.30.1:50066 (Core → Gateway); block all other sources |
| opt3 | as in the authorization table |
| Outbound SNAT | existing "NAT WireGuard VPN to WAN" — not needed for split tunnel; keep for future full-tunnel |
| CrowdSec | whitelist 192.168.40.0/24 (it has banned internal hosts before) |

Confirm Caddy does not bind WAN:443 (it should listen on 192.168.30.1 only).

---

## Gateway notes (phase 3)

- Plugin package installed by `playbooks/defguard-gateway.yaml` (sha256-pinned release asset;
  `opnsense-patch` not needed on 26.7). OPNsense's built-in WireGuard is kept empty
  (`vars/wireguard.yaml`) so it can't claim `wg0` / UDP 51820.
- `wg0` (= `opt3`) and its address 192.168.40.1/24 are created by the gateway from the Core
  location (settings: see the authorization table above),
  default policy deny, MFA flow `totp-or-biometric`.
- The anchor `defguard/*` is placed at the tail; the `opt3` pass rule is deliberately **not
  quick**, so the anchor (pf last match) decides. A quick pass would bypass Defguard ACLs.
- gRPC 50066 accepts only Core (192.168.30.64); adoption works for 10 min after
  `configctl defguardgateway restart`.

## Implementation phases

Each phase is its own PR. Live changes are confirmed before they run.

| # | Phase | Owner | Gate |
|---|---|---|---|
| 1 | OIDC `defguard` client + groups; Core LXC 104 + Ansible role; Caddy route `defguard`; **validate OIDC login** | agent | Stop and re-evaluate if OIDC fails |
| 2 | Dynu hostname + API key (SOPS); `os-ddclient`; Edge LXC 105 + Caddy (LE via Dynu DNS-01); OPNsense NAT/rules | agent + user (Dynu account) | Edge reachable from the internet |
| 3 | Install OPNsense gateway plugin; adopt in Core; `opt3` rules | agent (confirm first) | Filter reload; tunnel up from LAN |
| 4 | ISP router forwards + WAN reservation | user | Port check from outside |
| 5 | Caddy allowlists, AdGuard rewrites, Defguard location/firewall, TOTP; test from phone hotspot | agent + user | Zot UI reachable, everything else denied |

---

## Risks and open items

- **Proxmox VLAN 20 (decided: do it)**: switch port 5 keeps native VLAN 30 and adds tagged
  VLAN 20 (user, UniFi). `vmbr0` becomes VLAN-aware (`bridge-vlan-aware yes`, `bridge-vids 20 30`)
  and the Edge LXC uses `tag=20`. This changes the Proxmox host network, so console access is
  required as a fallback.
- **LXC support**: Core and Edge are native `.deb` services and run in unprivileged LXCs. Only the
  Docker one-line installer refuses LXC. The gateway (kernel WireGuard + nftables) is not placed
  in an LXC; it runs on OPNsense. A community-scripts Defguard LXC exists but documents the 1.x
  connection direction (gateway → core :50055), so it is not used; Core gets its own Ansible role.
- **Plugin outside Ansible**: installed via `pkg add` + `opnsense-patch`. Its PF anchor must
  coexist with the exclusive `vars/firewall.yaml` model. Gateway upgrades need a filter reload
  (behaviour changed in 2.0.5).
- **Gateway gRPC 50066** is unauthenticated until adoption — restrict to Core before installing.
- **TLS**: Caddy serves TinyCA certs; VPN clients must trust the Homelab Root CA.
- **Pricing**: verify the Business free tier limits at registration.

## References

- Defguard architecture: https://docs.defguard.net/in-depth/architecture
- OPNsense gateway: https://docs.defguard.net/deployment-strategies/running-gateway-on-opnsense-firewall
- Firewall (ACL): https://docs.defguard.net/features/firewall
- MFA flows: https://docs.defguard.net/features/wireguard/multi-factor-authentication-mfa-2fa/mfa-flows-and-methods
- External OIDC: https://docs.defguard.net/features/external-openid-providers
- Keycloak OIDC: https://www.keycloak.org/docs/latest/server_admin/#_oidc
