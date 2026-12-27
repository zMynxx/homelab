---
components: [unifi, switch, vlans, network]
status: historical
updated: 2026-12-28
---
> **Historical.** Migration is complete. Firewall/VLAN/DHCP config is now in `infra/ansible/vars/` (`vlans.yaml`, `interfaces.yaml`, `dhcp.yaml`, `firewall.yaml`); this doc remains the reference for UniFi port mapping and controller adoption.

# UniFi Main Switch & CUDY Removal — Migration

**Status**: Complete — CUDY removed, Ruckus on PoE injector, UniFi is sole switch
**Last Updated**: 2026-11-30 (switch factory-reset and re-adopted to a new controller — see
[Controller & Adoption](#controller--adoption-2026-11-30))
**Goal**: Remove the CUDY PoE switch, make the UniFi USW-Flex-2.5G-5 the single main switch.

---

## Why

The CUDY 16-port PoE switch is unmanaged — no VLAN awareness, no monitoring. The UniFi
USW-Flex-2.5G-5 is a managed, VLAN-capable switch (5x 2.5GbE) and should be the main
distribution switch. The only reason CUDY cannot be removed immediately is that it currently
provides **PoE power to the Ruckus R720 AP**. Once the PoE injector arrives, CUDY becomes
redundant and is removed.

---

## Current (Realized) Topology — Final

```
                          ┌─────────────┐
                          │  ISP Router │
                          └──────┬──────┘
                                 │ WAN
                            ┌────▼────┐
                            │OPNsense │ igc0 (WAN): 192.168.7.63
                            └────┬────┘
                       igc1 trunk │ (VLAN 10/20/30 + untagged)
                                 │
                        ┌────────▼────────┐
                        │  UniFi 2.5G-5    │  (sole switch — Port 5 = PoE in)
                        ├──────────────────┤
                        │ Port 1  trunk ← OPNsense igc1 (VLAN 10/20/30)
                        │ Port 2  access VLAN 30 → TuringPi 2 (Talos cluster)
                        │ Port 3  access VLAN 10 → RPi-TinyCA (Management)
                        │ Port 4  trunk → PoE injector → Ruckus R720
                        │ Port 5  access VLAN 30 → Proxmox (since 2026-11-30)
                        └──────────────────┘
```

**Key points:**
- OPNsense **igc1** is the trunk to UniFi **Port 1** (carries tagged VLAN 10/20/30 + untagged
  legacy LAN). There is **no igc2 link**.
- **TuringPi 2** (Talos) → UniFi **Port 2**, access on **VLAN 30**.
- **RPi-TinyCA** → UniFi **Port 3**, access on **VLAN 10** (Management).
- **Ruckus R720** → PoE injector → UniFi **Port 4** (trunk, VLANs 10/20/30). CUDY removed.
- **Port 5** was originally the PoE input powering the switch; since 2026-11-30 it is configured
  as an access port on **VLAN 30** for Proxmox. Confirm the switch's power source before relying
  on it as a data port.

---

## Final Topology — Realized 2026-09-07

CUDY has been removed. Ruckus is powered by the PoE injector and connects directly to
UniFi Port 4 (trunk). This is the permanent wiring.

---

## UniFi Switch Port Map

| Port | Connection | Mode |
|------|-----------|------|
| **1** | Uplink — OPNsense `igc1` | Trunk (VLANs 10/20/30 + untagged) |
| **2** | TuringPi 2 (Talos cluster) | Access — VLAN 30 |
| **3** | RPi-TinyCA | Access — VLAN 10 (Management) |
| **4** | PoE injector → Ruckus R720 | Trunk (VLANs 10/20/30) |
| **5** | Proxmox (`192.168.30.50`, NIC `enp3s0` → `vmbr0`) | Access — VLAN 30 (Internal) |

- UniFi management IP: `192.168.10.20` (Management VLAN 10, DHCP via OPNsense static mapping).
- Port 1 must be a **trunk** allowing untagged (native) + tagged VLANs 10, 20, 30 to carry the
  OPNsense trunk.
- Port 4 is a **trunk** in both states (toward CUDY, then later directly to the Ruckus), carrying
  VLANs 10/20/30 so the Ruckus SSID-to-VLAN tagging can work.

---

## Controller & Adoption (2026-11-30)

The original controller was lost (no backup, no device SSH credentials), so the switch was
factory-reset and adopted by a new controller.

### Controller

| | |
|---|---|
| **Software** | UniFi Network Server (classic, `/Applications/UniFi.app`) on the Mac |
| **Host IP** | `192.168.1.14` (legacy LAN) — must stay fixed, see below |
| **UI** | `https://localhost:8443` |
| **Inform URL** | `http://192.168.1.14:8080/inform` |

> **Don't run UniFi OS Server at the same time** — it binds the same ports (8080, 8443/8444,
> 3478, 10001). It also runs inside a NAT'd podman VM on macOS, so it can't see L2 discovery
> and needs an inform-host override. The classic Network Server runs natively and is simpler.

**Why the Mac needs a fixed IP**: the switch reports ("informs") to `192.168.1.14` forever. If the
Mac's DHCP address changes, the switch keeps forwarding traffic but shows *Disconnected* and can't
receive config changes. Add an OPNsense DHCP static mapping for the Mac on the legacy LAN, and set
*Private Wi-Fi Address* to **Off** (or **Fixed**) for that SSID in macOS so the MAC doesn't rotate.

### How the switch finds the controller (DHCP option 43)

The switch is on VLAN 10 and the controller is on the legacy LAN, so L2 discovery can't cross
between them. The switch is told where the controller is through **DHCP option 43** on the MGMT
scope:

**OPNsense → Services → ISC DHCPv4 → [MGMT] → Additional Options**

| Number | Type | Value |
|---|---|---|
| `43` | `string` | `01:04:c0:a8:01:0e` |

`01` = sub-option "controller address", `04` = length (4 bytes), `c0:a8:01:0e` = `192.168.1.14`.
If the controller IP ever changes, re-encode it (each octet in hex). Non-UniFi devices ignore it.

The switch's address comes from the existing static mapping on the same scope
(`84:78:48:6c:0e:b1` → `192.168.10.20`, hostname `unifi-switch`):

![OPNsense MGMT static mappings](./images/unifi/opnsense-mgmt-static-mappings.jpg)

### Controller configuration

**Networks** (Settings → Networks → New Virtual Network). The *Router* field is greyed out
because there is no UniFi gateway, so networks are created as third-party-gateway (VLAN-only)
networks. OPNsense does routing and DHCP.

| Name | VLAN | DHCP Guarding — trusted server |
|---|---|---|
| Default | untagged (1) | off |
| MGMT | 10 | `192.168.10.1` |
| Guest | 20 | `192.168.20.1` |
| Internal | 30 | `192.168.30.1` |

> ⚠️ DHCP Guarding pre-fills `192.168.2.1` as the trusted server. Leaving it blocks OPNsense DHCP
> on that VLAN — always replace it with the VLAN's OPNsense address.

**Ports** (Port Manager → port → Core Settings; no port profiles needed):

| Port | Name | Native VLAN | Tagged VLAN Management |
|---|---|---|---|
| 1 | Uplink | Default | Allow All |
| 2 | TuringPi 2 (Talos) | Internal (30) | Block All |
| 3 | RPi-TinyCA | MGMT (10) | Block All |
| 4 | Ruckus | Default | Allow All |
| 5 | Proxmox | Internal (30) | Block All |

![Port manager](./images/unifi/port-manager.jpg)

**Switch management** (device → Settings → IP Settings): *Network Override* ✔, Virtual Network
**MGMT (10)**, IP Configuration **DHCP**. Global switch settings: RSTP, priority 32768.

![VLAN tagging and management IP](./images/unifi/vlan-tagging-and-mgmt-ip.jpg)

### Re-adoption runbook (if the switch or controller is lost again)

1. **With a controller backup**: restore it ("Restore from Backup" in the setup wizard) on a host
   at `192.168.1.14`. The switch reconnects by itself, with no reset needed.
2. **Without a backup** (switch shows *Managed by Other*):
   1. Factory reset: switch powered and fully booted, hold the reset pinhole **15 s** until the LED
      changes, then wait 3 min. If it still shows *Managed by Other*, the reset didn't take, so
      repeat it.
   2. After the reset, the switch gets `192.168.10.20` from the static mapping, reads option 43 and
      appears as **Pending Adoption**. Keep the Mac on its normal network (`192.168.1.14`), not on
      MGMT.
   3. Adopt, then create the networks first. Until they exist the switch drops VLAN 10/20/30 and
      the Native VLAN dropdown only shows *Default*. Then set ports (port 1 first) and the
      management VLAN last. Apply one change at a time and wait for **Online**.
3. **Notes**:
   - The switch's SSH resets the connection before key exchange, so `set-inform` over SSH isn't an
     option. Use option 43.
   - An already-adopted switch ignores option 43.

### Backups

Enable **Settings → System → Backups → Auto Backup** in the controller. Store an encrypted copy
in the repo with `just unifi-backup` (or `just unifi-backup <path-to.unf>` for a manually
downloaded backup), which encrypts the newest `.unf` to
`network/unifi-backups/unifi-config.sops.bin`. The `.unf` contains the device SSH credentials and
admin hashes, so never commit it unencrypted. Restore with
`SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt --input-type binary --output-type binary network/unifi-backups/unifi-config.sops.bin > unifi.unf`.

Also record the controller's **Device SSH Authentication** credentials (Settings → System →
Advanced) in your password manager, because without them the switch can only be recovered with a
factory reset.

---

## Ruckus R720 — Interim vs Final

### Interim

- Powered via **CUDY PoE** (CUDY connects to UniFi Port 4 trunk).
- Because Port 4 is a **trunk** and CUDY passes tagged frames transparently to the Ruckus, the
  Ruckus can continue to tag its SSIDs **10/20/30** correctly.
- **No SSID segmentation regression** in this wiring (unlike the earlier igc2-based plan).

### Final (after injector + CUDY removal)

1. Power the Ruckus with the **PoE injector** (802.3af/at).
2. Keep Ruckus on UniFi **Port 4** as a **trunk** carrying VLANs 10/20/30 (CUDY now bypassed).
3. Confirm Ruckus SSID-to-VLAN mapping:
   - Homelab-Mgmt → VLAN 10
   - Homelab-Guest → VLAN 20
   - Homelab-Internal → VLAN 30
4. Migrate Ruckus management to `192.168.10.10` (VLAN 10) as per
   [MANAGEMENT_ACCESS_SECURITY.md](./MANAGEMENT_ACCESS_SECURITY.md).
5. Remove the CUDY from the path.

---

## OPNsense Configuration

> `igc1` is the LAN trunk carrying tagged VLANs 10/20/30 plus untagged legacy LAN. No
> additional OPNsense interface changes are required for this migration — the VLAN interfaces
> remain on `igc1` in both interim and final states. There is **no igc2 link**.

No new OPNsense VLAN subinterfaces are needed for the current wiring.

---

## Migration Steps (ordered)

### Phase 1 — Interim (complete)

All Phase 1 wiring and verification done: igc1 trunk → UniFi Port 1, Port 2=Talos VLAN 30,
Port 3=TinyCA VLAN 10, Port 4=trunk→CUDY→Ruckus. UniFi mgmt `192.168.10.20`, Ruckus mgmt
`192.168.10.10`. All devices reachable and SSIDs tagging correctly.

1. [x] OPNsense `igc1` trunk connects to UniFi **Port 1**.
2. [x] UniFi **Port 2** = access VLAN 30 → TPi2 (Talos).
3. [x] UniFi **Port 3** = access VLAN 10 → RPi-TinyCA (Management).
4. [x] UniFi **Port 4** = trunk → CUDY → Ruckus R720 (PoE from CUDY).
5. [x] Set UniFi management IP `192.168.10.20` (static), native VLAN 10.
6. [x] Confirm TPi2 (VLAN 30) and TinyCA (VLAN 10) are reachable and functional.
7. [x] Confirm Ruckus SSIDs tag correctly to VLANs 10/20/30 through the Port 4 trunk.

### Phase 2 — Final (complete as of 2026-09-07)

8. [x] Power Ruckus with the PoE injector.
9. [x] Connect Ruckus **directly** to UniFi Port 4 (trunk), removing CUDY from the path.
10. [x] Remove the CUDY from the setup.
11. [x] Migrate Ruckus management to `192.168.10.10`.
12. [x] Verify all VLANs + SSID segmentation per [VLAN_TEST_RESULTS.md](./VLAN_TEST_RESULTS.md). — all three VLANs passed 2026-09-07.

---

## Verification

- **After Phase 1**: TPi2 on VLAN 30, TinyCA on VLAN 10, Ruckus SSIDs tagging 10/20/30 via the
  Port 4 trunk — all functional. No isolation regression expected with this wiring.
- **After Phase 2**: Ruckus on UniFi Port 4 with PoE injector; CUDY removed. Re-run VLAN
  isolation tests (Guest isolated on VLAN 20, Management restored).
- UniFi reachable at `192.168.10.20`; Ruckus reachable at `192.168.10.10`.

---

## Related Documentation

- [NETWORK_SETUP.md](./NETWORK_SETUP.md) — overall network architecture
- [VLAN_COMPLETION_GUIDE.md](./VLAN_COMPLETION_GUIDE.md) — VLAN trunk + port config
- [MANAGEMENT_ACCESS_SECURITY.md](./MANAGEMENT_ACCESS_SECURITY.md) — management IPs / security
- [FIREWALL_RULES.md](./FIREWALL_RULES.md) — VLAN firewall / segmentation model
- [VLAN_TEST_RESULTS.md](./VLAN_TEST_RESULTS.md) — VLAN isolation test plan

---

**Status**: Complete. CUDY removed. Wiring: igc1 → UniFi Port 1 (trunk); Port 2 = TuringPi 2
(VLAN 30); Port 3 = RPi-TinyCA (VLAN 10); Port 4 = trunk → PoE injector → Ruckus R720;
Port 5 = Proxmox (VLAN 30). UniFi mgmt `192.168.10.20`, Ruckus mgmt `192.168.10.10`.
Managed by UniFi Network Server on `192.168.1.14` (re-adopted 2026-11-30).
Proxmox moved from `192.168.1.2` to static `192.168.30.50` (outside the DHCP pool) on 2026-11-30.
Remaining: VLAN isolation re-verification.
