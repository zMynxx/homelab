---
components: [tinyca, step-ca, pki, yubikey, ssh-ca]
status: current
updated: 2026-12-28
---
# TinyCA — step-ca on a Raspberry Pi

The homelab's certificate authority: TLS for every internal service, X.509 and SSH certificates
for people (via Keycloak), and SSH host certificates. It runs outside the cluster so that a
cluster rebuild never takes the root of trust with it.

Design history and decisions (D1–D8): `docs/plans/2026-12-09-stepca-oidc-ssh-mtls.md`.
Full rebuild procedure: [`REBUILD.md`](REBUILD.md). YubiKey procedures: [`yubikey-setup.md`](yubikey-setup.md).

## At a glance

| | |
|---|---|
| Host | `tinyca` — Raspberry Pi 5, Ubuntu 24.04, `192.168.10.37` (VLAN 10, Management), `tinyca.opnsense.internal` |
| Service | `step-ca` on `:8443`, runs as user **`step`** (not root) |
| Keys | YubiKey 5C (firmware 5.4.3), PIV slots — nothing signs from disk |
| Root | `CN=Homelab Root CA`, EC P-384, valid to 2036, SHA-256 `ded8941c…bd7736` |
| Intermediate | `CN=Homelab Intermediate CA`, EC P-384 |
| Clients | Caddy on OPNsense (per-site ACME), cert-manager / istio-csr in the cluster, people via `step`, SSH hosts |

```
                    Keycloak (realm homelab, groups from LLDAP)
                                 │ OIDC
                                 ▼
 ┌──────────────────────────── tinyca (VLAN 10) ────────────────────────────┐
 │  step-ca :8443 (user step) ── pcscd ── YubiKey PIV                       │
 │     9a root CA · 9c intermediate · 82 SSH user CA · 83 SSH host CA       │
 │  provisioners: acme · keycloak-oidc · admin-jwk · sshpop                 │
 └──────┬──────────────────┬────────────────────┬────────────────────┬─────┘
        │ ACME             │ ACME               │ OIDC (browser)     │ SSH certs
        ▼                  ▼                    ▼                    ▼
  Caddy on OPNsense   cert-manager /       people: step ca     pve, tinyca:
  *.opnsense.internal istio-csr (Talos)    certificate,        TrustedUserCAKeys,
                                           step ssh login      host certs
```

## YubiKey slot map

| Slot | Key | Origin | Backup |
|---|---|---|---|
| `9a` | Root CA (P-384) | generated off-device by `pki-init.sh`, imported | `pki/pki-export/pki-export.sops.yaml` + password manager |
| `9c` | Intermediate CA (P-384) — signs all X.509 | same | same |
| `82` | SSH **user** CA (P-256) | generated **on the YubiKey** by `ssh-ca-yubikey.sh` | **none** — loss = rotate the SSH CA |
| `83` | SSH **host** CA (P-256) | same | **none** |

- SSH CA keys are P-256 because firmware 5.4.3 has no PIV Ed25519 (needs 5.7+).
- Slots 82/83: PIN policy `ONCE`, touch `NEVER`, so step-ca signs unattended.
- The PIN is in `ca.json` (`kms.pin`); step-ca uses it for every slot. On this YubiKey the
  management key is PIN-protected, so `ykman` asks for the **PIN** when writing slots.
- With `kms.type: yubikey`, step-ca resolves **every** key through the KMS, including
  `ssh.userKey` / `ssh.hostKey`. They must be `yubikey:slot-id=82|83`; a file path crashes
  step-ca at startup (`unsupported slot-id`).
- Public SSH CA keys are `pki/ssh_user_ca.pub` / `pki/ssh_host_ca.pub` (printed by `ssh-ca-yubikey.sh`, saved on the CA host in `/root/ssh-ca-pub`; read by
  `infra/ansible/roles/ssh_ca`). The repo `.gitignore` excludes `*.pub`, so **they are not tracked in Git**: keep your
  local copies, and after a fresh clone re-create them from slots 82/83 before running `just ansible-ssh-ca`.

## Provisioners

| Name | Type | Who | Issues | Durations (default / max) |
|---|---|---|---|---|
| `acme` | ACME | Caddy, cert-manager | TLS leaves; no EAB | 90 d / 365 d |
| `keycloak-oidc` | OIDC | people in Keycloak `step-ca-users` / `step-ca-admins` | X.509, SSH user certs | X.509 12 h / 72 h · SSH 8 h / 24 h |
| `admin-jwk` | JWK | automation, break-glass | X.509, SSH user + host certs, any principal | X.509 24 h / 30 d · SSH user 8 h / 24 h · host 30 d / 90 d |
| `sshpop` | SSHPOP | hosts renewing their own SSH host cert | SSH host certs | 30 d / 90 d |

**`keycloak-oidc`**
- Keycloak client `step-ca` is **confidential** (step-ca does the code exchange; the secret is in
  `ca.json` and in `infra/ansible/inventory/host_vars/keycloak/secrets.sops.yaml`), PKCE S256,
  redirect `http://127.0.0.1:10000`. Managed by `just ansible-keycloak` (`vars/keycloak.yaml`).
- Access gate is in Keycloak (browser flow `gate-step-ca`): only `step-ca-users` /
  `step-ca-admins` can log in at all. step-ca's `admins: [step-ca-admins]` matches the `groups`
  claim — keep `groups` a default client scope, the `step` CLI only asks for `openid email`.
- No audience mapper: step-ca checks the ID token's `aud == step-ca`.
- SSH template `templates/ssh/keycloak-oidc.tpl` (installed to `/etc/step-ca/templates/ssh/`):
  Key ID = email, principals = Keycloak username + every `ssh-*` group. Free-form
  `--principal` is ignored for OIDC users; that is what `admin-jwk` is for.

**`admin-jwk`** — encrypted key in `ca.json`; password in `pki/provisioners.sops.yaml` and on the
CA host at `/root/.stepca-admin-pw`. Used by `roles/ssh_ca` (host certs for `pve`) and
`ssh-ca-host.sh`. Never regenerated by the scripts once it exists.

## SSH certificates (decision D8: role principals)

The certificate says *who* (Key ID = email) and *which roles* (`ssh-*` Keycloak groups); each host
maps roles to local accounts with `AuthorizedPrincipalsFile`. No principal ever equals an account
name, so a host without a principals file for an account rejects certificates for it.

| Host | Account | `/etc/ssh/auth_principals/<account>` | Host cert | Managed by |
|---|---|---|---|---|
| `pve` (192.168.30.50) | `ansible` | `ssh-admins` | yes, weekly renewal | `just ansible-ssh-ca` (`roles/ssh_ca`) |
| `tinyca` (192.168.10.37) | `zmynx` | `ssh-admins` | yes, weekly renewal | `ssh-ca-host.sh` (Pi is never targeted by Ansible, D7) |

On each host: `/etc/ssh/homelab_user_ca.pub` (`TrustedUserCAKeys`), drop-in
`/etc/ssh/sshd_config.d/20-homelab-ssh-ca.conf`, host cert
`/etc/ssh/ssh_host_ed25519_key-cert.pub` (30 d, principals: short name, FQDN, IP), and
`ssh-host-cert-renew.timer` → `step ssh renew` via `sshpop`. `root` is never mapped. Existing
`authorized_keys` are untouched and remain the break-glass path when the CA is down.

**Grant / revoke SSH:** add or remove the person in group `ssh-admins` (`infra/ansible/vars/identities.yaml`,
`just ansible-lldap`). Revocation takes effect when their current certificate expires (≤ 8 h).

### Client setup (once per workstation)

```bash
# step defaults: CA URL, root (fingerprint-pinned), provisioner
step ca bootstrap --ca-url https://192.168.10.37:8443 \
  --fingerprint ded8941c2c3260a6d65a40147a7fe8af9034f24c927cc782ad8ac7d234bd7736
# then add  "provisioner": "keycloak-oidc"  to ~/.step/config/defaults.json

# trust every homelab host key via the host CA. Keep it out of ~/.ssh/known_hosts: Ansible's
# paramiko connections (proxmox_pct_remote, every LXC play) can't parse @cert-authority lines.
echo "@cert-authority *.opnsense.internal,192.168.30.50,192.168.10.37,pve,tinyca $(cat infra/tinyca/pki/ssh_host_ca.pub)" > ~/.ssh/known_hosts_ca
printf 'Host *\n  UserKnownHostsFile ~/.ssh/known_hosts ~/.ssh/known_hosts_ca\n' >> ~/.ssh/config
```

LXC plays still verify `pve` with paramiko, which needs its plain host key in
`~/.ssh/known_hosts` (`ssh-keyscan -t ed25519 192.168.30.50 >> ~/.ssh/known_hosts`, check the
fingerprint first).

Also import `CN=Homelab Root CA` into the OS trust store (macOS System keychain covers
Safari/Chrome/curl; Firefox needs its own import or `security.enterprise_roots.enabled`).

### Daily use

```bash
step ssh login duxlior@gmail.com          # browser login; 8 h cert goes into the ssh-agent
ssh ansible@192.168.30.50                 # pve
ssh zmynx@192.168.10.37                   # CA host
step ca certificate me@example me.crt me.key   # X.509 client cert, 12 h
```

## On the CA host

| Path | What | Owner / mode |
|---|---|---|
| `/etc/step-ca/config/ca.json` | config (KMS PIN, OIDC client secret, admin-jwk encrypted key) | `root:step 0640` |
| `/etc/step-ca/config/ca.json.bak.*` | backups written by `provisioners-setup.sh` | `root:root 0600` |
| `/etc/step-ca/certs/` | root + intermediate certs | `root:step 0750/0640` |
| `/etc/step-ca/templates/ssh/keycloak-oidc.tpl` | SSH user template | `root:step 0640` |
| `/etc/step-ca/db/` | badger DB (issued certs, ACME state) | `step:step 0700` |
| `/etc/step-ca/secrets/` | `env` (read by systemd as root), `yubikey-pin` reference copy | `root:root 0700` |
| `/etc/systemd/system/step-ca.service` | unit (`deployment/step-ca.service`), `Requires=pcscd` | |
| `step-ca.service.d/10-clock.conf` | start after `time-sync.target`, wait ≤ 30 s for sync | |
| `step-ca.service.d/20-user.conf` | `User=step`, `Group=step`, `+plugdev` (`step-ca-user.sh`) | |
| `/etc/polkit-1/rules.d/50-step-ca-pcsc.rules` | lets `step` use pcscd (pcsc-lite 2.x refuses non-session processes) | |
| `/etc/systemd/timesyncd.conf.d/*.conf` | `NTP=192.168.10.1` (no internet NTP from VLAN 10) | |
| `/root/.stepca-admin-pw` | admin-jwk password for on-host signing | `root 0600` |
| `/root/step-ca-user-rollback/` | ownership snapshot for `step-ca-user.sh --rollback` | |
| `/usr/local/share/ca-certificates/homelab-root-ca.crt` | host trusts its own root (OIDC discovery to Keycloak verifies) | |

Network and host hardening:
- `ufw`: 22 from VLAN 30/10, 8443 from VLAN 10/20/30. OPNsense rules in `infra/ansible/vars/firewall.yaml`.
- VLAN 10 has **no internet egress** by design: no `apt`, no internet NTP. Patching needs a
  deliberate window (deferred).
- Login: `zmynx` only, key or SSH certificate; sudo needs a password. No Ansible account (D7).
- The RTC has no battery-backed time source; correct time depends on NTP from OPNsense, hence
  the `10-clock.conf` drop-in. A wrong clock makes every new certificate invalid.

## Scripts

All CA-host scripts run as root on the Pi; copy them to `/tmp` and run with
`ssh -t zmynx@192.168.10.37 'sudo bash /tmp/<script> …'`.

| Script | Where | Purpose | Safety |
|---|---|---|---|
| `bootstrap.sh` | Pi, fresh OS | packages, `step` user, YubiKey udev, ufw | one-time |
| `pki-init.sh` | Pi | generate root/intermediate, import into 9a/9c | **destructive** for slots 9a/9c; one-time |
| `ca-setup.sh --bundle DIR` | Pi | full rebuild: `ca.json` (YubiKey KMS, ACME), then `ssh-ca-yubikey.sh`, `provisioners-setup.sh`, unit, `step-ca-user.sh` | rebuild path; keep in sync with the live host |
| `provisioners-bundle.sh` | workstation | decrypt `admin_jwk_password` + Keycloak client secret from SOPS into a 0700 temp dir | prints only the path |
| `ssh-ca-yubikey.sh` | Pi | generate SSH CA keys in slots 82/83 | hard-coded to 82/83; skips a correct slot, aborts on a foreign key |
| `provisioners-setup.sh --bundle DIR` | Pi | `ssh` block (slot URIs), SSH template, `keycloak-oidc` upsert, `admin-jwk` (create once), `sshpop` | backs up `ca.json`, refuses file SSH keys with a KMS, checks slots, **auto-rollback** if unhealthy; keeps `ca.json` `root:step 0640`; shreds the bundle |
| `ssh-ca-host.sh [ssh_user_ca.pub]` | Pi | CA host accepts SSH user certs for `zmynx`, gets a host cert + renewal timer | `sshd -t` before reload, restores the old drop-in on failure |
| `step-ca-user.sh [--check\|--rollback]` | Pi | run step-ca as `step` (polkit rule, ownership, unit drop-in) | records ownership, verifies signing on 9c/83, **auto-rollback** to root |

### Common operations

```bash
# Change provisioners / template (edit provisioners-setup.sh or templates/, then):
./infra/tinyca/provisioners-bundle.sh                       # prints /…/stepca-bundle-XXXX
ssh zmynx@192.168.10.37 'rm -rf /tmp/stepca-bundle; install -d -m 700 /tmp/stepca-bundle; mkdir -p /tmp/templates/ssh'
scp /…/stepca-bundle-XXXX/* zmynx@192.168.10.37:/tmp/stepca-bundle/
scp infra/tinyca/provisioners-setup.sh zmynx@192.168.10.37:/tmp/
scp infra/tinyca/templates/ssh/keycloak-oidc.tpl zmynx@192.168.10.37:/tmp/templates/ssh/
ssh -t zmynx@192.168.10.37 'sudo bash /tmp/provisioners-setup.sh --bundle /tmp/stepca-bundle'

# Health from anywhere on VLAN 10/20/30
curl https://192.168.10.37:8443/health
curl https://192.168.10.37:8443/provisioners | jq '.provisioners[].name'

# Logs (unprivileged works for zmynx)
ssh zmynx@192.168.10.37 'journalctl -u step-ca -n 50 --no-pager'

# Add an sshd host to the SSH CA: add it to the Ansible `linux` group (not lxc), then
just ansible-ssh-ca --limit <host>
```

### Pitfalls learned the hard way

- **Caddy:** only a per-site `tls { issuer acme { dir …; trusted_roots … } }` makes Caddy use
  step-ca for `*.internal`; global `acme_ca` / `cert_issuer` silently fall back to Caddy's
  internal CA (`roles/caddy_route/templates/`). Forcing re-issue needs the cert dir deleted
  **and** a Caddy restart.
- **File SSH keys + YubiKey KMS** crash step-ca at startup (see slot map).
- **`db/` ownership:** hand `db/` to `step` only while step-ca is stopped — a root step-ca writes
  root-owned badger files on shutdown and the `step` process then fails with `permission denied`.
- **`step` CLI 0.31:** flags must come before positional arguments.
- **Preflights** on a throwaway CA must include the `kms` block, or they miss KMS-only failures.

## Secrets

Prerequisite: the age key `key.txt.secret` at the repo root (gitignored; pass it explicitly via
`SOPS_AGE_KEY_FILE`, never copy it to `~/.config/sops/age/keys.txt`).

| File | Contents |
|---|---|
| `pki/pki-export/pki-export.sops.yaml` | root + intermediate certs and private keys (YubiKey recovery) |
| `pki/provisioners.sops.yaml` | `admin_jwk_password` |
| `pki/secrets.sops.yaml` | the `tinyca-admin` SSH keypair (`zmynx` login key) |
| `infra/ansible/inventory/host_vars/keycloak/secrets.sops.yaml` | `keycloak_secret_client_secrets.step-ca` |
| — | SSH CA private keys: **none**, they exist only in slots 82/83 |

```bash
# Root CA cert for distribution
SOPS_AGE_KEY_FILE=key.txt.secret sops -d --extract '["root_ca_crt"]' \
  infra/tinyca/pki/pki-export/pki-export.sops.yaml > root_ca.crt

# zmynx login key
SOPS_AGE_KEY_FILE=key.txt.secret sops -d --extract '["ssh_private_key"]' \
  infra/tinyca/pki/secrets.sops.yaml > ~/.ssh/tinyca_ed25519 && chmod 600 ~/.ssh/tinyca_ed25519
```

## Recovery

| Situation | Effect | Action |
|---|---|---|
| step-ca down | served certs keep working; no new issuance; ACME renewals retry | `journalctl -u step-ca`; YubiKey plugged in? `pcscd` running? clock synced? |
| Bad `ca.json` change | step-ca restart loop | `provisioners-setup.sh` rolls back itself; by hand: `cp "$(ls -t /etc/step-ca/config/ca.json.bak.* \| head -1)" /etc/step-ca/config/ca.json`, `chown root:step` + `chmod 640`, restart |
| Unprivileged switch problem | step-ca can't open YubiKey or db | `sudo bash step-ca-user.sh --rollback` (back to root) |
| CA down, need SSH | SSH certs can't be renewed | key logins still work: `ansible` key on pve, `tinyca-admin` key for `zmynx` |
| YubiKey lost / dead | no signing | X.509: import root/intermediate from SOPS into a new YubiKey (`REBUILD.md`). SSH: new keys in 82/83 → commit new `pki/ssh_*_ca.pub`, re-run `just ansible-ssh-ca`, `ssh-ca-host.sh`, update the `@cert-authority` line |
| Clock wrong | new certs invalid | `timedatectl`; NTP must reach `192.168.10.1` |

## Cluster integration

Declared in GitOps:
- `gitops/infrastructure/wave-0/cert-manager/step-issuer.yaml`: ACME `ClusterIssuer step-ca-issuer`
  (`https://192.168.10.37:8443/acme/acme/directory`, pinned `caBundle`).
- `gitops/infrastructure/wave-0/cert-manager/istio-ca-issuer.yaml`: `ClusterIssuer istio-ca`, a CA issuer backed by an
  `istio-ca` intermediate Secret in `cert-manager` that is created by hand (not in Git) and signed by this root.
- `gitops/infrastructure/wave-1/cert-manager-istio-csr/`: istio-csr, mesh workload certificates via `istio-ca`; the root
  PEM comes from Secret `istio-root-ca` in `cert-manager`.
- `gitops/infrastructure/wave-0/crossplane/homelab-root-ca.crt`: public root for Crossplane's package manager;
  `gitops/bootstrap/argocd/caddy-local-ca-cm.yaml`: Argo CD's repo-server trusts Caddy's local CA to pull charts from Zot.

The Talos nodes do **not** have the root injected: there is no trusted-roots patch under `infra/talos/` (the earlier
`patches/custom-ca.yaml` died with talhelper). Nodes pull images from Zot over plain HTTP through the registry mirror in
`infra/talos/all/10-all-nodes.yaml`. Istio `STRICT` mTLS is Phase 5 of the plan (not started: no `PeerAuthentication` in Git).
Overview: `infra/docs/ARCHITECTURE.md`, `infra/docs/CILIUM_ISTIO_AMBIENT_SETUP.md`.
