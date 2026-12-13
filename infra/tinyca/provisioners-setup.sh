#!/usr/bin/env bash
# provisioners-setup.sh — add the SSH CA and the human/automation provisioners to an
# existing step-ca configuration. Idempotent: safe to re-run, and the only disruptive
# moment is one step-ca restart at the end.
#
# Run as root on the CA host (tinyca, 192.168.10.37):
#   sudo bash provisioners-setup.sh --bundle /tmp/stepca-bundle
#   sudo bash provisioners-setup.sh --bundle /tmp/stepca-bundle --no-restart
#
# The bundle is built on the workstation from SOPS by provisioners-bundle.sh and holds:
#   ssh_user_ca_key  ssh_host_ca_key  admin_jwk_password  keycloak_client_secret
#
# What this does:
#   1. Backs up ca.json to ca.json.bak.<timestamp> (kept; restore by hand if needed)
#   2. Installs the SSH user/host CA keys into /etc/step-ca/secrets (0600 root:root)
#   3. Sets the top-level `ssh` block and `claims.enableSSHCA` on every human provisioner
#   4. Creates `admin-jwk` offline (encrypted with admin_jwk_password) if missing
#   5. Upserts `keycloak-oidc` (confidential client, PKCE, group admins) from the bundle
#   6. Restarts step-ca and verifies health, the provisioner list and ACME
#   7. Removes the bundle
#
# Deliberately NOT touched: the `acme` provisioner (Caddy and cert-manager depend on it),
# the YubiKey KMS block, and an existing admin-jwk key. No private key is ever printed.

set -euo pipefail

# Overridable for a dry run against a copy of ca.json; the defaults are the live host.
STEPPATH_ETC="${STEPPATH_ETC:-/etc/step-ca}"
CA_CONFIG="${CA_CONFIG:-${STEPPATH_ETC}/config/ca.json}"
CA_URL="${CA_URL:-https://192.168.10.37:8443}"
CA_ROOT="${CA_ROOT:-${STEPPATH_ETC}/certs/root_ca.crt}"
SECRETS_DIR="${SECRETS_DIR:-${STEPPATH_ETC}/secrets}"
OIDC_DISCOVERY="${OIDC_DISCOVERY:-https://keycloak.opnsense.internal/realms/homelab/.well-known/openid-configuration}"
ADMIN_PW_FILE="${ADMIN_PW_FILE:-/root/.stepca-admin-pw}"

BUNDLE=""
RESTART=1
while [[ $# -gt 0 ]]; do
    case "$1" in
        --bundle)     BUNDLE="${2:-}"; shift 2 ;;
        --no-restart) RESTART=0; shift ;;
        *) echo "unknown argument: $1" >&2; exit 2 ;;
    esac
done

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
hdr()   { echo -e "${CYAN}[STEP]${NC}  $*"; }

[[ $EUID -eq 0 ]] || error "Must be run as root: sudo bash provisioners-setup.sh --bundle DIR"
[[ -n "$BUNDLE" ]] || error "--bundle DIR is required (build it with provisioners-bundle.sh)"
[[ -d "$BUNDLE" ]] || error "bundle directory not found: $BUNDLE"
for f in ssh_user_ca_key ssh_host_ca_key admin_jwk_password keycloak_client_secret; do
    [[ -s "${BUNDLE}/${f}" ]] || error "bundle is missing ${f}"
done

command -v step >/dev/null    || error "step CLI not found"
command -v step-ca >/dev/null || error "step-ca not found"
[[ -f "$CA_CONFIG" ]]         || error "no CA config at ${CA_CONFIG}"

# ── Backup ─────────────────────────────────────────────────────────────────────

hdr "Backing up ca.json"
BACKUP="${CA_CONFIG}.bak.$(date +%Y%m%d-%H%M%S)"
install -m 600 -o root -g root "$CA_CONFIG" "$BACKUP"
info "backup: ${BACKUP}"

# ── SSH CA keys ────────────────────────────────────────────────────────────────

hdr "Installing SSH CA keys"
install -m 600 -o root -g root "${BUNDLE}/ssh_user_ca_key" "${SECRETS_DIR}/ssh_user_ca_key"
install -m 600 -o root -g root "${BUNDLE}/ssh_host_ca_key" "${SECRETS_DIR}/ssh_host_ca_key"
info "installed ${SECRETS_DIR}/ssh_{user,host}_ca_key"

# ── ca.json: ssh block, enableSSHCA, keycloak-oidc ─────────────────────────────

hdr "Updating ca.json (ssh block, enableSSHCA, keycloak-oidc)"
CLIENT_SECRET="$(cat "${BUNDLE}/keycloak_client_secret")" python3 - "$CA_CONFIG" "$SECRETS_DIR" "$OIDC_DISCOVERY" <<'PY'
import json, os, sys

path, secrets_dir, discovery = sys.argv[1], sys.argv[2], sys.argv[3]
client_secret = os.environ["CLIENT_SECRET"]

with open(path) as f:
    ca = json.load(f)

ca["ssh"] = {
    "userKey": f"{secrets_dir}/ssh_user_ca_key",
    "hostKey": f"{secrets_dir}/ssh_host_ca_key",
}

provisioners = ca.setdefault("authority", {}).setdefault("provisioners", [])

# SSH CA is opt-in per provisioner; ACME stays TLS-only.
for p in provisioners:
    if p.get("type") in ("JWK", "OIDC"):
        p.setdefault("claims", {})["enableSSHCA"] = True

oidc = {
    "type": "OIDC",
    "name": "keycloak-oidc",
    "clientID": "step-ca",
    "clientSecret": client_secret,
    "configurationEndpoint": discovery,
    "admins": ["step-ca-admins"],
    "listenAddress": "127.0.0.1:10000",
    "claims": {
        "minTLSCertDuration": "5m",
        "defaultTLSCertDuration": "12h",
        "maxTLSCertDuration": "72h",
        "minUserSSHCertDuration": "5m",
        "defaultUserSSHCertDuration": "8h",
        "maxUserSSHCertDuration": "24h",
        "enableSSHCA": True,
    },
    "options": {"x509": {}, "ssh": {}},
}

provisioners = [p for p in provisioners if p.get("name") != "keycloak-oidc"]
provisioners.append(oidc)
ca["authority"]["provisioners"] = provisioners

tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(ca, f, indent=2)
    f.write("\n")
os.replace(tmp, path)

print("provisioners: " + ", ".join(p["name"] for p in provisioners))
PY

python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$CA_CONFIG" \
    || { install -m 600 -o root -g root "$BACKUP" "$CA_CONFIG"; error "ca.json was invalid after the edit — restored ${BACKUP}"; }

# ── admin-jwk (created once; its encrypted key must never be regenerated) ─────

hdr "Ensuring the admin-jwk provisioner"
if python3 -c "
import json,sys
names=[p.get('name') for p in json.load(open(sys.argv[1]))['authority']['provisioners']]
sys.exit(0 if 'admin-jwk' in names else 1)" "$CA_CONFIG"; then
    info "admin-jwk already present — left untouched"
else
    install -m 600 -o root -g root "${BUNDLE}/admin_jwk_password" "$ADMIN_PW_FILE"
    step ca provisioner add admin-jwk --type JWK --create \
        --password-file "$ADMIN_PW_FILE" \
        --ca-config "$CA_CONFIG" --ca-url "$CA_URL" --root "$CA_ROOT" \
        --x509-min-dur 5m --x509-default-dur 24h --x509-max-dur 720h \
        --ssh-user-min-dur 5m --ssh-user-default-dur 8h --ssh-user-max-dur 24h \
        --ssh-host-min-dur 1h --ssh-host-default-dur 720h --ssh-host-max-dur 2160h
    info "admin-jwk created; password also in infra/tinyca/pki/ssh-ca.sops.yaml"
fi

# ── Restart and verify ────────────────────────────────────────────────────────

if [[ $RESTART -eq 1 ]]; then
    hdr "Restarting step-ca"
    systemctl restart step-ca
    sleep 5
    systemctl is-active --quiet step-ca || error "step-ca did not start — see: journalctl -u step-ca -n 50"
    info "step-ca is running"

    hdr "Verifying"
    curl -sk --max-time 8 "${CA_URL}/health" | grep -q '"status":"ok"' || error "health endpoint is not ok"
    info "health: ok"

    NAMES=$(curl -sk --max-time 8 "${CA_URL}/provisioners" | python3 -c "
import json,sys
print(' '.join(p['name'] for p in json.load(sys.stdin)['provisioners']))")
    info "provisioners: ${NAMES}"
    for want in acme admin-jwk keycloak-oidc; do
        case " ${NAMES} " in *" ${want} "*) ;; *) error "provisioner ${want} is missing" ;; esac
    done

    ACME_CODE=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' "${CA_URL}/acme/acme/directory")
    [[ "$ACME_CODE" == "200" ]] && info "acme directory: 200" \
        || warn "acme directory returned ${ACME_CODE} — check Caddy/cert-manager renewals"

    echo ""
    echo "SSH user CA public key (hosts need it as TrustedUserCAKeys):"
    journalctl -u step-ca --since "-2 min" --no-pager 2>/dev/null \
        | grep -o 'SSH User CA Key: .*' | tail -1 | sed 's/^/  /' \
        || echo "  (not in the last 2 minutes of the journal — see step ssh config --roots)"
else
    warn "skipping restart (--no-restart); start step-ca to apply the configuration"
fi

# ── Cleanup ───────────────────────────────────────────────────────────────────

hdr "Removing the bundle"
if command -v shred >/dev/null; then
    find "$BUNDLE" -type f -exec shred -u {} \;
else
    find "$BUNDLE" -type f -exec rm -f {} \;
fi
rmdir "$BUNDLE" 2>/dev/null || true
info "bundle removed"

echo ""
echo -e "${GREEN}setup complete${NC} — previous config kept at ${BACKUP}"
echo "  humans:     step ca certificate me me.crt me.key --issuer keycloak-oidc"
echo "              step ssh certificate \"\$(whoami)\" ~/.ssh/id_ed25519 --issuer keycloak-oidc"
echo "  automation: step ca token --issuer admin-jwk --provisioner-password-file ${ADMIN_PW_FILE} ..."
