#!/usr/bin/env bash
# provisioners-setup.sh — enable the SSH CA and add the human/automation provisioners to an
# existing step-ca configuration. Idempotent: safe to re-run. Rolls itself back if step-ca
# does not come up healthy.
#
# Run as root on the CA host (tinyca, 192.168.10.37), after ssh-ca-yubikey.sh:
#   sudo bash provisioners-setup.sh --bundle /tmp/stepca-bundle
#   sudo bash provisioners-setup.sh --bundle /tmp/stepca-bundle --no-restart
#
# The bundle is built on the workstation from SOPS by provisioners-bundle.sh and holds:
#   admin_jwk_password  keycloak_client_secret
#
# What this does:
#   1. Backs up ca.json to ca.json.bak.<timestamp>
#   2. Points the `ssh` block at the YubiKey slots (82 user CA, 83 host CA) and sets
#      `claims.enableSSHCA` on JWK/OIDC provisioners. With a `kms` block, step-ca loads the
#      SSH keys through the KMS, so file paths are refused (they crash step-ca at startup)
#   3. Creates `admin-jwk` offline (encrypted with admin_jwk_password) if missing
#   4. Upserts `keycloak-oidc` (confidential client, group admins) from the bundle, with the
#      SSH user template templates/ssh/keycloak-oidc.tpl (installed under STEPPATH)
#   4b. Adds `sshpop` if missing: hosts renew their own SSH host certificate by proving
#      possession of the current one (`step ssh renew`), so no CA secret lives on hosts
#   5. Stops step-ca, checks slots 82/83 hold P-256 keys, restarts, verifies health, the
#      provisioner list and ACME — restoring the backup automatically on any failure
#   6. Removes the bundle
#
# Deliberately NOT touched: the `acme` provisioner (Caddy and cert-manager depend on it),
# the YubiKey KMS block, and an existing admin-jwk key. No secret is ever printed.

set -euo pipefail

# Overridable for a dry run against a copy of ca.json; the defaults are the live host.
STEPPATH_ETC="${STEPPATH_ETC:-/etc/step-ca}"
CA_CONFIG="${CA_CONFIG:-${STEPPATH_ETC}/config/ca.json}"
CA_URL="${CA_URL:-https://192.168.10.37:8443}"
CA_ROOT="${CA_ROOT:-${STEPPATH_ETC}/certs/root_ca.crt}"
OIDC_DISCOVERY="${OIDC_DISCOVERY:-https://keycloak.opnsense.internal/realms/homelab/.well-known/openid-configuration}"
ADMIN_PW_FILE="${ADMIN_PW_FILE:-/root/.stepca-admin-pw}"
YKMAN="${YKMAN:-ykman}"
SSH_USER_KEY="${SSH_USER_KEY:-yubikey:slot-id=82}"
SSH_HOST_KEY="${SSH_HOST_KEY:-yubikey:slot-id=83}"
# SSH user template (principals = username + ssh-* groups); shipped next to this script.
OIDC_SSH_TEMPLATE_SRC="${OIDC_SSH_TEMPLATE_SRC:-$(dirname "$0")/templates/ssh/keycloak-oidc.tpl}"
OIDC_SSH_TEMPLATE="${OIDC_SSH_TEMPLATE:-${STEPPATH_ETC}/templates/ssh/keycloak-oidc.tpl}"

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
for f in admin_jwk_password keycloak_client_secret; do
    [[ -s "${BUNDLE}/${f}" ]] || error "bundle is missing ${f}"
done

command -v step >/dev/null    || error "step CLI not found"
command -v step-ca >/dev/null || error "step-ca not found"
[[ -s "$OIDC_SSH_TEMPLATE_SRC" ]] || error "SSH template not found: ${OIDC_SSH_TEMPLATE_SRC}"
[[ -f "$CA_CONFIG" ]]         || error "no CA config at ${CA_CONFIG}"

# step-ca runs as `step` (step-ca-user.sh) once db/ is step-owned: ca.json must then stay
# root:step 0640, whoever rewrote it (this script, `step ca provisioner add`, or a rollback).
fix_ca_json_perms() {
    if id step >/dev/null 2>&1 && [[ "$(stat -c %U "${STEPPATH_ETC}/db" 2>/dev/null)" == "step" ]]; then
        chown root:step "$CA_CONFIG"; chmod 640 "$CA_CONFIG"
    fi
}

healthy() {
    local i
    for i in $(seq 1 10); do
        if systemctl is-active --quiet step-ca \
            && curl -sk --max-time 3 "${CA_URL}/health" | grep -q '"status":"ok"'; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# ── Backup ─────────────────────────────────────────────────────────────────────

hdr "Backing up ca.json"
BACKUP="${CA_CONFIG}.bak.$(date +%Y%m%d-%H%M%S)"
install -m 600 -o root -g root "$CA_CONFIG" "$BACKUP"
info "backup: ${BACKUP}"

rollback() {
    warn "$1 — restoring ${BACKUP}"
    install -m 640 -o root -g root "$BACKUP" "$CA_CONFIG"
    fix_ca_json_perms
    if [[ $RESTART -eq 1 ]]; then
        systemctl restart step-ca || true
        healthy && warn "step-ca is back on the previous configuration" \
                || warn "step-ca is NOT healthy even on the backup — journalctl -u step-ca -n 50"
    fi
    error "setup aborted; nothing else was changed"
}

# ── SSH user template ─────────────────────────────────────────────────────────

hdr "Installing the keycloak-oidc SSH template"
install -d -m 755 "$(dirname "$OIDC_SSH_TEMPLATE")"
install -m 644 -o root -g root "$OIDC_SSH_TEMPLATE_SRC" "$OIDC_SSH_TEMPLATE"
info "template: ${OIDC_SSH_TEMPLATE}"

# ── ca.json: ssh block, enableSSHCA, keycloak-oidc ─────────────────────────────

hdr "Updating ca.json (ssh block, enableSSHCA, keycloak-oidc)"
CLIENT_SECRET="$(cat "${BUNDLE}/keycloak_client_secret")" python3 - \
    "$CA_CONFIG" "$OIDC_DISCOVERY" "$SSH_USER_KEY" "$SSH_HOST_KEY" "$OIDC_SSH_TEMPLATE" <<'PY' || rollback "ca.json edit failed"
import json, os, sys

path, discovery, user_key, host_key, ssh_template = sys.argv[1:6]
client_secret = os.environ["CLIENT_SECRET"]

with open(path) as f:
    ca = json.load(f)

# With a KMS, step-ca resolves every signing key through it — including ssh.*Key. A file
# path there is read as a KMS key name and step-ca exits at startup (2026-12-13).
kms_type = (ca.get("kms") or {}).get("type")
if kms_type:
    for k in (user_key, host_key):
        if not k.startswith(f"{kms_type}:"):
            sys.exit(f"refusing ssh key {k!r}: ca.json uses the {kms_type} KMS, "
                     f"so SSH keys must be {kms_type}: URIs")

ca["ssh"] = {"userKey": user_key, "hostKey": host_key}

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
    "options": {"x509": {}, "ssh": {"templateFile": ssh_template}},
}

provisioners = [p for p in provisioners if p.get("name") != "keycloak-oidc"]
provisioners.append(oidc)

# SSH host certificate renewal (step ssh renew). Initial host certs come from admin-jwk.
if not any(p.get("type") == "SSHPOP" for p in provisioners):
    provisioners.append({
        "type": "SSHPOP",
        "name": "sshpop",
        "claims": {
            "enableSSHCA": True,
            "minHostSSHCertDuration": "1h",
            "defaultHostSSHCertDuration": "720h",
            "maxHostSSHCertDuration": "2160h",
        },
    })
ca["authority"]["provisioners"] = provisioners

tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(ca, f, indent=2)
    f.write("\n")
os.replace(tmp, path)

print("ssh: " + json.dumps(ca["ssh"]))
print("provisioners: " + ", ".join(p["name"] for p in provisioners))
PY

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
        --ssh-host-min-dur 1h --ssh-host-default-dur 720h --ssh-host-max-dur 2160h \
        || rollback "adding admin-jwk failed"
    info "admin-jwk created; password also in infra/tinyca/pki/provisioners.sops.yaml"
fi

python3 -c "import json,sys; json.load(open(sys.argv[1]))" "$CA_CONFIG" \
    || rollback "ca.json is not valid JSON after the edit"
fix_ca_json_perms

# ── Slot check (needs step-ca stopped: it holds the PIV interface) ─────────────

check_slots() {
    local slot meta
    for slot in 82 83; do
        meta=$("$YKMAN" piv keys info "$slot" 2>/dev/null) \
            || { warn "slot ${slot} is empty — run ssh-ca-yubikey.sh first"; return 1; }
        echo "$meta" | grep -qiE 'algorithm:[[:space:]]*ECCP256' \
            || { warn "slot ${slot} does not hold a P-256 key"; return 1; }
    done
    info "slots 82/83 hold P-256 keys"
}

if [[ $RESTART -eq 1 ]]; then
    hdr "Stopping step-ca to check the YubiKey slots"
    systemctl stop step-ca
    check_slots || rollback "SSH CA slots are not ready"

    hdr "Starting step-ca"
    systemctl start step-ca
    healthy || rollback "step-ca did not become healthy within 20 s"
    info "step-ca is running, health ok"

    hdr "Verifying"
    NAMES=$(curl -sk --max-time 8 "${CA_URL}/provisioners" | python3 -c "
import json,sys
print(' '.join(p['name'] for p in json.load(sys.stdin)['provisioners']))") \
        || rollback "could not read the provisioner list"
    info "provisioners: ${NAMES}"
    for want in acme admin-jwk keycloak-oidc sshpop; do
        case " ${NAMES} " in *" ${want} "*) ;; *) rollback "provisioner ${want} is missing" ;; esac
    done

    ACME_CODE=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' "${CA_URL}/acme/acme/directory")
    [[ "$ACME_CODE" == "200" ]] || rollback "ACME directory returned ${ACME_CODE}"
    info "acme directory: 200"

    echo ""
    journalctl -u step-ca --since "-2 min" --no-pager 2>/dev/null \
        | grep -oE 'SSH (User|Host) CA Key: .*' | tail -2 | sed 's/^/  /' || true
else
    if systemctl is-active --quiet step-ca 2>/dev/null; then
        warn "step-ca is running, so slots 82/83 were not checked; restart it to apply"
    else
        check_slots || rollback "SSH CA slots are not ready"
    fi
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
