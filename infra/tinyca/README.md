# TinyCA - Step-CA Certificate Authority

Step-CA (smallstep) certificate authority setup on Raspberry Pi, serving as the external root of trust for the homelab.

## Overview

- **Platform**: Raspberry Pi (external to Kubernetes cluster)
- **Root CA**: YubiKey-backed root certificate
- **Purpose**: External PKI root of trust to avoid circular dependencies

## Architecture

```
┌─────────────────────────────────────────────┐
│  Raspberry Pi - Step-CA                     │
│  ┌─────────────┐         ┌───────────────┐ │
│  │   YubiKey   │────────▶│   Root CA     │ │
│  │  (PIV slot) │         │  Certificate  │ │
│  └─────────────┘         └───────────────┘ │
│                                 │           │
│                          ┌──────▼─────────┐ │
│                          │  step-ca       │ │
│                          │  service       │ │
│                          └────────────────┘ │
└──────────────────┬──────────────────────────┘
                   │
                   │ ACME / cert-manager
                   ▼
         ┌─────────────────────┐
         │  Talos K8s Cluster  │
         │  - cert-manager     │
         │  - istio-csr        │
         │  - workload certs   │
         └─────────────────────┘
```

## Design Principles

1. **External Root of Trust**: Step-CA runs outside the cluster to prevent circular dependencies
2. **Hardware-backed Security**: YubiKey stores the root CA private key
3. **Minimal Blast Radius**: Cluster death ≠ CA death ≠ secrets loss
4. **ACME Integration**: cert-manager in cluster uses ACME protocol to obtain certificates

## Components

- **step-ca**: Smallstep certificate authority server
- **YubiKey**: Hardware security module for root CA key storage
- **Provisioners**: `acme` (Caddy, cert-manager), `admin-jwk` (automation and break-glass),
  `keycloak-oidc` (humans, through Keycloak SSO)
- **SSH CA**: ECDSA P-256 user/host CA keys generated in YubiKey PIV slots 82/83 (no backup);
  short-lived SSH certificates for hosts that are not behind Teleport

## Configuration Files

- `ca-setup.sh` - Configure step-ca (YubiKey KMS, ACME, SSH CA, provisioners) and start it
- `ssh-ca-yubikey.sh` - Generate the SSH CA keys in YubiKey slots 82 (user) / 83 (host)
- `provisioners-setup.sh` - Enable the SSH CA and add/repair the JWK/OIDC provisioners (auto-rollback)
- `provisioners-bundle.sh` - Build the secret bundle both scripts need (workstation side)
- `bootstrap.sh` - Initial setup script for Raspberry Pi
- `yubikey-setup.md` - YubiKey configuration instructions
- `deployment/` - Systemd service files and deployment automation

## Network Configuration

- **IP Address**: `192.168.10.37` (static, Management VLAN 10)
- **Port**: `8443` (HTTPS)
- **Access**: Reachable from Management, Internal (VLAN 30), and DMZ (VLAN 20) via OPNsense firewall rules

## Integration with Cluster

The cluster uses **cert-manager** to automatically obtain certificates from Step-CA via ACME:

1. cert-manager configured with Step-CA ACME endpoint
2. istio-csr bridges cert-manager → Istio workload identity
3. All service mesh mTLS uses Step-CA issued certificates
4. No self-signed or in-cluster root CA required

## Setup Guide

This setup follows the official Smallstep guide:

**[Build a Tiny Certificate Authority For Your Homelab](https://smallstep.com/blog/build-a-tiny-ca-with-raspberry-pi-yubikey/)**

### Key Setup Steps

1. **Hardware Setup**: Raspberry Pi 4 + YubiKey 5 NFC
2. **OS Configuration**: Ubuntu Server 64-bit ARM, static IP, NTP sync
3. **PKI Generation**: Root and Intermediate CA keys created offline on USB drive
4. **YubiKey Import**: CA keys stored in PIV slots (9a=root, 9c=intermediate)
5. **step-ca Configuration**: Built with YubiKey support, systemd service integration
6. **ACME Provisioner**: Internal ACME server for automated certificate issuance
7. **Security Hardening**: Firewall enabled, SSH disabled, YubiKey-based service start/stop

### Optional: Infinite Noise TRNG

Hardware random number generator for enhanced entropy generation (feeds `/dev/random`).

## Provisioners and SSH CA

| Provisioner | Who | Used for |
|---|---|---|
| `acme` | Caddy on OPNsense, cert-manager in Talos | TLS leaves for `*.opnsense.internal` and workloads |
| `keycloak-oidc` | People in the `step-ca-users` Keycloak group | `step ca certificate` (12 h) and `step ssh certificate` (8 h); `step-ca-admins` may also request arbitrary principals |
| `admin-jwk` | automation, break-glass | 24 h X.509, 8 h SSH user certs, encrypted key on the host plus the password in SOPS |

`keycloak-oidc` is a **confidential** Keycloak client (`step-ca`): step-ca performs the code
exchange, so the secret lives in `ca.json` and never on a laptop. The `step` client listens on
`127.0.0.1:10000` for the browser redirect — the only registered redirect URI.

PIV slot map: `9a` root CA, `9c` intermediate CA, `82` SSH user CA, `83` SSH host CA. The SSH CA
keys are ECDSA P-256 (firmware 5.4.3 has no PIV Ed25519), touch `NEVER`, and were generated on
the YubiKey — there is no copy. With the YubiKey KMS, step-ca loads `ssh.*Key` through the KMS,
so they must be `yubikey:slot-id=…` URIs; file paths crash step-ca at startup. Losing the
YubiKey means rotating the SSH CA. Current public keys: `pki/ssh_user_ca.pub`,
`pki/ssh_host_ca.pub`. Hosts need the **user** CA:

```bash
step ssh config --roots > /etc/ssh/ssh_user_ca.pub     # on the CA host, then copy out
echo 'TrustedUserCAKeys /etc/ssh/ssh_user_ca.pub' >> /etc/ssh/sshd_config
systemctl restart ssh
```

The default SSH template is in use: principals come from the token (email for OIDC users).
Mapping people to local accounts is a Phase 4 decision in
`docs/plans/2026-12-09-stepca-oidc-ssh-mtls.md`; `admin-jwk` can request explicit principals
(`--principal zmynx`) for automation and testing.

Applying or repairing the provisioners needs root on the CA host:

```bash
./infra/tinyca/provisioners-bundle.sh                  # workstation: builds /tmp/stepca-bundle-XXXX
# scp the bundle + scripts to the Pi, then on the Pi:
sudo bash ssh-ca-yubikey.sh                            # once; prompts for the PIV management key
sudo bash provisioners-setup.sh --bundle /tmp/stepca-bundle
```

`provisioners-setup.sh` backs up `ca.json`, is idempotent (an existing `admin-jwk` key is never
regenerated), checks slots 82/83, verifies health, provisioners and ACME after restarting
step-ca, **restores the backup automatically on any failure**, and shreds the bundle. `ca-setup.sh --bundle DIR` reuses it so a rebuild gets the same provisioners.

## Secrets & SSH Key Recovery

The tinyca admin SSH keypair is stored encrypted in `pki/secrets.sops.yaml` (SOPS + age).
PKI certificates and private keys are stored encrypted in `pki/pki-export/pki-export.sops.yaml`.
The `admin-jwk` password is in `pki/provisioners.sops.yaml`. The SSH CA keys exist only on the YubiKey.

**Prerequisites**: the age private key at `key.txt.secret` in the repo root.

```bash
# View decrypted PKI certs/keys
SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt infra/tinyca/pki/pki-export/pki-export.sops.yaml

# Extract root CA cert (e.g. for distribution)
SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt --extract '["root_ca_crt"]' \
  infra/tinyca/pki/pki-export/pki-export.sops.yaml > root_ca.crt
```

### Restore SSH key files

```bash
# Private key
SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt --extract '["ssh_private_key"]' \
  infra/tinyca/pki/secrets.sops.yaml > ~/.ssh/tinyca_ed25519
chmod 600 ~/.ssh/tinyca_ed25519

# Public key (optional — derivable from private key via `ssh-keygen -y -f`)
SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt --extract '["ssh_public_key"]' \
  infra/tinyca/pki/secrets.sops.yaml > ~/.ssh/tinyca_ed25519.pub
```

Load the key into your password manager / SSH agent however you normally would.

> **Note**: `key.txt.secret` is gitignored and lives only at the repo root. Never copy it to
> `~/.config/sops/age/keys.txt` — always pass it explicitly via `SOPS_AGE_KEY_FILE`.

## Setup Status

**Status**: Step-CA active on Management VLAN — awaiting cluster-side integration.

Completed:
- ✅ RPi 5 bootstrapped (Ubuntu 24.04, user `zmynx`, step v0.30.2, YubiKey libs, ufw)
- ✅ YubiKey PIV reset and reconfigured (PIN/PUK/AES256 management key)
- ✅ Root CA (EC P-384, 10y) and Intermediate CA (EC P-384, 5y) generated via `pki-init.sh`
- ✅ Both CA keys imported into YubiKey PIV slots 9a / 9c
- ✅ Certs and keys backed up to password manager and encrypted in `pki/pki-export/pki-export.sops.yaml`
- ✅ Private keys shredded from RPi disk
- ✅ step-ca configured (`ca.json`) to use YubiKey PKCS#11 and **active** on `192.168.10.37:8443`
- ✅ step-ca.service installed and running (requires YubiKey presence)
- ✅ OPNsense firewall rules added (ACME access from Internal/DMZ/LAN)
- ✅ Migrated RPi to VLAN 10 (Management), netplan updated
- ✅ AdGuard DNS entry set: `tinyca.opnsense.internal → 192.168.10.37`
- ✅ Root CA injected into Talos (`infra/talos/patches/custom-ca.yaml`)

Remaining (cluster-side, blocked on Talos cluster bootstrap):
- ⏳ Configure cert-manager `ClusterIssuer` to ACME → step-ca
- ⏳ Wire Istio workload CA (istio-csr) to step-ca
- ⏳ Verify ACME directory endpoint from each VLAN
- ⏳ Distribute root CA to any remaining consumers
