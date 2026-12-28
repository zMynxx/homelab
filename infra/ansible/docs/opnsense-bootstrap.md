---
components: [opnsense, ansible, bootstrap]
status: current
updated: 2026-12-01
---
# OPNsense bootstrap (manual, GUI)

One-time setup that gives Ansible key-based SSH + passwordless sudo on OPNsense
(`opnsense`, `192.168.30.1`, inventory group `firewalls`). `playbooks/bootstrap.yaml`
covers Linux hosts only.

## Why GUI and not shell

OPNsense regenerates users, sudoers and `sshd_config` from `/conf/config.xml`.
Changes made with `pw useradd` or by editing `sshd_config` are lost on the next
reload/reboot. Shell automation is possible (edit `config.xml`, then run
`/usr/local/opnsense/scripts/auth/sync_user.php` + `configctl openssh restart`)
or via the API, but the XML layout and apply scripts change between versions.
For a single box the GUI is simpler and safer; a config backup covers rebuilds.

Keep a GUI session or console open until key login is verified.

## 1. User

**System → Access → Users → +**

| Field | Value |
|---|---|
| Username | `ansible` |
| Password | tick *Generate a scrambled password* |
| Login shell | `/bin/sh` |
| Group membership | `admins` |
| Authorized keys | `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFmL/qfH9HOQ10BaevqwhYjCuC8HgSAid6mJGIj7pLh9 ansible@homelab` |

The key must match `admin_authorized_keys` in `inventory/group_vars/all/main.yaml`.
Private key: KeePassXC (served by its SSH agent).

## 2. Sudo + SSH

**System → Settings → Administration**

- *Authentication*: **Sudo** = `No password`; the unlabeled dropdown below it
  (options `wheel` / `wheel, admins`) is the allowed group — choose `wheel, admins`.
  Sudo is built in — no plugin needed. *Local Database + TOTP* doesn't affect key
  login or passwordless sudo.
- *Secure Shell*: **Enable Secure Shell** on, **Permit password login** off,
  **Listen Interfaces** = `VLAN10_Management, VLAN30_Internal` (the inventory connects
  to `192.168.30.1`). There is no Login Group field — shell access comes from
  `admins` membership.

Firewall: on the VLAN30 interface allow TCP 22 from the admin workstation to
*This Firewall* if not already permitted.

## 3. Trust TinyCA

**System → Trust → Authorities** — skip if *Homelab Root CA* is already listed.

- **+** → Method *Import an existing Certificate Authority*, description `Homelab Root CA`
- Certificate data: the public root cert, extracted with

  ```bash
  SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt --extract '["root_ca_crt"]' \
    infra/tinyca/pki/pki-export/pki-export.sops.yaml > /tmp/homelab-root-ca.crt
  openssl x509 -in /tmp/homelab-root-ca.crt -noout -fingerprint -sha256
  # expect DE:D8:94:1C:...:BD:77:36 (matches stepca_fingerprint)
  ```
- Leave the private key empty.

Don't `pkg install step-cli` on OPNsense — packages from the stock FreeBSD repos
can break firmware upgrades.

## 4. Verify

```bash
ssh ansible@192.168.30.1 'sudo -n true && /usr/local/bin/python3 --version'
just ansible-ping --limit opnsense
```

## 5. Harden (only after step 4 passes)

*Secure Shell*: untick **Permit root user login** and **Permit password login**,
save, then re-run the `ssh` check from step 4.

## Notes

- `firewalls` is not in the `linux` group, so `just ansible-update` never touches
  OPNsense — update it via the GUI or `opnsense-update`.
- This access is what `playbooks/routes.yaml` uses to manage `caddy.d/*.conf`.
