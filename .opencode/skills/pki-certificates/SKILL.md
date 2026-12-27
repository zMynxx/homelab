---
name: pki-certificates
description: "PKI & Certificates — step-ca on Raspberry Pi. Use when working on: certificate, cert, ca, pki, step-ca, stepca, tinyca, smallstep, mtls, tls, trust, root ca, intermediate, acme, rpi, raspberry, keycloak, sso, oidc."
---

# PKI & Certificates — step-ca on Raspberry Pi

> Trigger: certificate, cert, ca, pki, step-ca, stepca, tinyca, smallstep, mtls, tls, trust, root ca, intermediate, acme, rpi, raspberry, keycloak, sso, oidc

## Architecture

- **Root CA**: `CN=Homelab Root CA` (EC P-384, YubiKey-backed, offline keys) behind [step-ca](https://smallstep.com/docs/step-ca/) (Smallstep) on a dedicated Raspberry Pi 5 (`tinyca`, `192.168.10.37`, VLAN 10). Full reference: `infra/tinyca/README.md`; rebuild: `infra/tinyca/REBUILD.md`.
- **Purpose**: TLS for internal services (Caddy on OPNsense, cert-manager), the in-cluster `istio-ca` intermediate, X.509 and SSH certificates for people (via Keycloak OIDC), and SSH host certificates.
- **Trust model**: The Pi CA is the root of trust for internal TLS. It runs outside the cluster so a cluster rebuild never takes the root with it.
- **Source of truth**: `infra/tinyca/` (scripts, templates, `pki/`), `infra/ansible/roles/{ca_trust,ssh_ca,step_cli,certs_check}`, and `gitops/infrastructure/wave-0/cert-manager/`.

## How the Cluster Gets Its Certificates

| Certificate | Mechanism |
|-------------|-----------|
| Talos / Kubernetes / etcd CAs | Cluster secrets bundle `infra/talos/talsecret.sops.yaml`, applied by topf (`just talos-generate/apply`). Never run `talosctl gen config` against the live cluster. The repo does not record whether these CAs were issued from step-ca; check before assuming. |
| Ingress / app certs | cert-manager `ClusterIssuer` `step-ca-issuer` (ACME against `https://192.168.10.37:8443/acme/acme/directory`), `gitops/infrastructure/wave-0/cert-manager/step-issuer.yaml` |
| Istio mesh mTLS | `istio-csr` (`gitops/infrastructure/wave-1/cert-manager-istio-csr/`) signing through the `istio-ca` `ClusterIssuer` (`istio-ca-issuer.yaml`). The `istio-ca` Secret is intermediate material created by hand and is **not in Git**; it must exist before the issuer is Ready (`CLAUDE.md` Bootstrap Order). |
| Caddy TLS (OPNsense) | ACME against step-ca; routes in `infra/ansible/vars/routes.yaml` |
| Hosts' trust of the root | `just ansible-certs-trust` (`roles/ca_trust`, pinned fingerprint); health check `just ansible-certs-check` |
| SSH user/host certs | `just ansible-ssh-ca` (`roles/ssh_ca`); principals from Keycloak `ssh-*` groups |

Talos nodes do **not** have the Caddy CA in their trust store; image pulls use the Spegel/Zot HTTP mirror
(`infra/talos/all/10-all-nodes.yaml`).

### Verification Checklist

```bash
# API server cert (VIP) and issuer
openssl s_client -connect 192.168.30.99:6443 -showcerts 2>/dev/null | openssl x509 -noout -issuer -subject

# etcd members (control planes: 192.168.30.110-112)
talosctl -n 192.168.30.110 get etcdmembers

# Kubelet serving cert requests
kubectl get csr -o wide

# cert-manager issuers and certificates
kubectl get clusterissuers
kubectl get certificates -A

# Istio workload certs chain to the homelab root
istioctl proxy-config secret <pod> -n <ns> -o json | jq '.dynamicActiveSecrets[0].secret.tlsCertificate.certificateChain'

# Homelab-wide cert health (read-only)
just ansible-certs-check
```

Verify the talosctl client cert first (`talosctl config info`, see `CLAUDE.md`) before any `talosctl` action.

## Components

| Component | Role | Location |
|-----------|------|----------|
| **step-ca** | ACME + X.509/SSH certificate authority | Raspberry Pi `tinyca` (`192.168.10.37`, not in cluster) |
| **cert-manager** | Kubernetes certificate lifecycle | In-cluster (`gitops/infrastructure/wave-0/cert-manager/`) |
| **istio-csr** | Mesh workload certs via the `istio-ca` ClusterIssuer | In-cluster (`gitops/infrastructure/wave-1/cert-manager-istio-csr/`) |
| **Keycloak** | SSO / OIDC identity provider (step-ca `keycloak-oidc` provisioner) | LXC 113 on Proxmox (`infra/ansible/roles/keycloak`) |
| **Caddy** | Internal reverse proxy + TLS termination | OPNsense on the Protectli Vault (`infra/ansible/roles/caddy_route`) |

## step-ca Configuration

- **Provisioners**: `acme` (Caddy, cert-manager), `keycloak-oidc` (people), `admin-jwk` (automation/break-glass), `sshpop` (SSH host cert renewal). Details in `infra/tinyca/README.md`.
- **ACME endpoint**: `https://192.168.10.37:8443/acme/acme/directory`
- **Root cert distribution**: `roles/ca_trust` installs the fingerprint-pinned root on Debian/FreeBSD hosts (`just ansible-certs-trust`); cert-manager's `ClusterIssuer` carries the CA bundle (`step-issuer.yaml`); `istio-ca` is an intermediate signed by the root; clients/browsers import the root manually.

## cert-manager Integration

The real issuer (`gitops/infrastructure/wave-0/cert-manager/step-issuer.yaml`):

```yaml
apiVersion: cert-manager.io/v1
kind: ClusterIssuer
metadata:
  name: step-ca-issuer
spec:
  acme:
    server: https://192.168.10.37:8443/acme/acme/directory
    privateKeySecretRef:
      name: step-ca-account-key
    caBundle: <base64-encoded-root-ca-cert>
    solvers:
      - http01:
          ingress:
            class: istio
```

A second `ClusterIssuer`, `istio-ca` (`istio-ca-issuer.yaml`), is a CA issuer backed by the `istio-ca` intermediate Secret
(cert-manager namespace, created by hand, not in Git). It signs istiod (via istio-csr), Argo CD Dex and the istio-ingress wildcard.

## Istio mTLS Integration

Istio runs in Ambient mode (`gitops/infrastructure/istio/`). Workload certificates are issued by **istio-csr** through the
`istio-ca` ClusterIssuer, so they chain to the homelab root. There is no `cacerts` Secret in `istio-system`.
If `istiod-tls` never appears, check that the `istiod` Certificate references a `ClusterIssuer` (`CLAUDE.md` pitfalls #4, #5).

## Certificate Lifecycle Rules

1. **Never commit private keys to Git** — not even encrypted ones unless they are SOPS-encrypted (`*.sops.yaml`).
2. **Short-lived certs** — default 24h for workload certs, 90 days for ingress certs, 10 years for root CA.
3. **Auto-renewal** — cert-manager handles renewal. Set `renewBefore` to 2/3 of cert lifetime.
4. **Root CA rotation** — planned manually. Document the procedure; it affects every trust anchor.
5. **Wildcard certs** — acceptable for `*.opnsense.internal` on the ingress gateway. Not for individual services.

## Troubleshooting

```bash
# Check cert-manager certificate status
kubectl get certificates -A
kubectl describe certificate <name> -n <ns>

# Check cert-manager issuer readiness
kubectl get clusterissuers
kubectl describe clusterissuer step-ca-issuer

# Verify a certificate chain
openssl verify -CAfile root-ca.crt -untrusted intermediate.crt server.crt

# Check step-ca health
step ca health --ca-url https://192.168.10.37:8443

# Inspect a certificate
step certificate inspect <cert.pem>
```

## When Generating Certificate Manifests

- Always use `cert-manager.io/v1` API version.
- Use `ClusterIssuer` (not namespace-scoped `Issuer`) since the CA is shared.
- Set `dnsNames` explicitly — no wildcard unless for the ingress gateway.
- Include `issuerRef` pointing to `step-ca-issuer`.
- Store generated cert secrets with annotation `cert-manager.io/issuer-name` for traceability.

## Keycloak SSO Integration

Keycloak (LXC 113, realm `homelab`, federated to LLDAP) is the OIDC provider for the homelab. It is configured by
`just ansible-keycloak` from `infra/ansible/vars/keycloak.yaml` (clients) and `vars/identities.yaml` (users/groups via LLDAP).

### Certificate Trust
- Keycloak is reached through Caddy on OPNsense, which presents a step-ca issued certificate.
- Cluster services authenticating via OIDC (e.g. Argo CD, `gitops/bootstrap/argocd/oidc/`) must trust the homelab root CA to validate that certificate.
- The Keycloak JWKS endpoint must be reachable from the cluster (OPNsense firewall rules in `infra/ansible/vars/firewall.yaml`).

### Auth Flow (apps without native OIDC)
```
Client → Caddy (OPNsense, step-ca TLS) → oauth2-proxy (LXC 102, forward_auth) → Keycloak (OIDC) → upstream
```
Apps with native OIDC (zot, Grafana, NetBox, Argo CD, ...) talk to Keycloak directly. For new LXC apps follow the `lxc-app` skill.

### Rules
- OIDC client secrets live in SOPS files (`infra/ansible/inventory/host_vars/keycloak/secrets.sops.yaml`, `gitops/**/*.sops.yaml`), never plaintext.
- Adding a service behind SSO: add the client to `vars/keycloak.yaml` and re-run `just ansible-keycloak`; for non-OIDC apps set `sso: true` on the Caddy route in `vars/routes.yaml`.
- Public/remote access today is Defguard Edge (DMZ); Pangolin on a VPS is only planned (see `infrastructure` skill).
