#!/usr/bin/env bash
# step-ca-user.sh — run step-ca as the unprivileged `step` user instead of root.
#
# Run as root on the CA host (tinyca, 192.168.10.37):
#   sudo bash step-ca-user.sh             # preflight, switch, verify, auto-rollback on failure
#   sudo bash step-ca-user.sh --check     # preflight only, nothing changed
#   sudo bash step-ca-user.sh --rollback  # back to User=root from the saved state
#
# What changes:
#   1. polkit rule: pcsc-lite 2.x asks polkit before a process may use the card reader, and
#      its policy refuses background services (allow_any/allow_inactive = no). The rule allows
#      user `step` the two actions access_pcsc / access_card, so step-ca can reach the YubiKey.
#   2. ownership: config/ca.json, certs/, templates/ readable by group `step` (0640/0750);
#      db/ owned by `step` (badger writes there). secrets/ and the ca.json.bak.* backups stay
#      root-only: they hold the PIN/client secret and step-ca does not read them (systemd reads
#      secrets/env as root before switching user).
#   3. unit drop-in step-ca.service.d/20-user.conf: User=step, Group=step (+plugdev). The
#      ExecStartPre checks (YubiKey present, clock synced) run as step too, which doubles as an
#      early pcsc-access test.
#
# Verification after the restart: process user is `step`, health ok, a freshly signed serving
# certificate (intermediate, YubiKey slot 9c), provisioners, ACME 200, and an SSH host
# certificate renewal (slot 83). Any failure restores the saved state and restarts as root.

set -euo pipefail

STEPPATH="/etc/step-ca"
CA_URL="https://192.168.10.37:8443"
STEP_USER="step"
POLKIT_RULE="/etc/polkit-1/rules.d/50-step-ca-pcsc.rules"
DROPIN="/etc/systemd/system/step-ca.service.d/20-user.conf"
STATE_DIR="/root/step-ca-user-rollback"

MODE="apply"
ARMED=0
case "${1:-}" in
    "")         ;;
    --check)    MODE="check" ;;
    --rollback) MODE="rollback" ;;
    *) echo "usage: $0 [--check|--rollback]" >&2; exit 2 ;;
esac

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
hdr()   { echo -e "${CYAN}[STEP]${NC}  $*"; }

[[ $EUID -eq 0 ]] || error "Must be run as root: sudo bash $0"
id "$STEP_USER" >/dev/null 2>&1 || error "user ${STEP_USER} does not exist"

healthy() {
    local i
    for i in $(seq 1 15); do
        if systemctl is-active --quiet step-ca \
            && curl -sk --max-time 3 "${CA_URL}/health" | grep -q '"status":"ok"'; then
            return 0
        fi
        sleep 2
    done
    return 1
}

restore() {
    [[ -d "$STATE_DIR" ]] || error "no saved state in ${STATE_DIR}"
    rm -f "$DROPIN" "$POLKIT_RULE"
    # ownership.txt lines: "user:group mode path" — paths have no spaces under STEPPATH
    while read -r owner mode path; do
        [[ -e "$path" ]] || continue
        chown -h "$owner" "$path"; chmod "$mode" "$path"
    done < "${STATE_DIR}/ownership.txt"
    systemctl daemon-reload
    systemctl restart step-ca || true
    if healthy; then warn "restored: step-ca is running as root again"
    else warn "restored, but step-ca is NOT healthy — journalctl -u step-ca -n 50"; fi
}

if [[ $MODE == "rollback" ]]; then
    hdr "Rolling back to User=root"
    restore
    exit 0
fi

# ── Preflight (no service impact) ─────────────────────────────────────────────

hdr "Preflight"
grep -q '"/etc/step-ca/secrets/' "${STEPPATH}/config/ca.json" \
    && error "ca.json references files in secrets/ — step could not read them; aborting"
info "ca.json references nothing in secrets/"

python3 -c "import json,sys; json.load(open(sys.argv[1]))" "${STEPPATH}/config/ca.json" \
    || error "ca.json is not valid JSON"

# polkit check with the rule in place, evaluated against a real process owned by step
RULE_TMP=$(mktemp)
cat > "$RULE_TMP" <<EOF
// Managed by infra/tinyca/step-ca-user.sh — step-ca runs as ${STEP_USER} and signs with the
// YubiKey through pcscd; pcsc-lite 2.x refuses non-session processes by default.
polkit.addRule(function(action, subject) {
    if ((action.id == "org.debian.pcsc-lite.access_pcsc" ||
         action.id == "org.debian.pcsc-lite.access_card") &&
        subject.user == "${STEP_USER}") {
        return polkit.Result.YES;
    }
});
EOF

if [[ $MODE == "check" ]]; then
    info "would install ${POLKIT_RULE}:"; sed 's/^/        /' "$RULE_TMP"
    sudo -u "$STEP_USER" sleep 20 & probe=$!; sleep 1
    for a in access_pcsc access_card; do
        if pkcheck --action-id "org.debian.pcsc-lite.$a" --process "$probe" >/dev/null 2>&1; then
            info "polkit already allows ${STEP_USER}: $a"
        else
            info "polkit currently refuses ${STEP_USER}: $a (the rule fixes this)"
        fi
    done
    kill "$probe" 2>/dev/null || true; rm -f "$RULE_TMP"
    info "--check done; nothing changed"
    exit 0
fi

# ── Save state ────────────────────────────────────────────────────────────────

hdr "Saving current state to ${STATE_DIR}"
install -d -m 700 "$STATE_DIR"
find "$STEPPATH" -printf '%u:%g %m %p\n' > "${STATE_DIR}/ownership.txt"
info "$(wc -l < "${STATE_DIR}/ownership.txt") paths recorded"

# From here on, any non-zero exit (including error()) restores the saved state.
ARMED=1
on_exit() { local rc=$?; if [[ $ARMED -eq 1 && $rc -ne 0 ]]; then warn "failure — rolling back"; restore; fi; }
trap on_exit EXIT

# ── 1. polkit rule ────────────────────────────────────────────────────────────

hdr "Installing the polkit rule"
install -m 644 -o root -g root "$RULE_TMP" "$POLKIT_RULE"; rm -f "$RULE_TMP"
sleep 2   # polkitd picks up rules.d changes automatically
sudo -u "$STEP_USER" sleep 20 & probe=$!; sleep 1
for a in access_pcsc access_card; do
    pkcheck --action-id "org.debian.pcsc-lite.$a" --process "$probe" >/dev/null 2>&1 \
        || { kill "$probe" 2>/dev/null; error "polkit still refuses ${STEP_USER}: $a"; }
done
kill "$probe" 2>/dev/null || true
info "polkit allows ${STEP_USER} to use pcscd"

# ── 2. ownership ──────────────────────────────────────────────────────────────

hdr "Setting ownership"
chown root:"$STEP_USER" "$STEPPATH"; chmod 750 "$STEPPATH"
for d in config certs templates; do
    [[ -d "${STEPPATH}/$d" ]] || continue
    find "${STEPPATH}/$d" -type d -exec chown root:"$STEP_USER" {} + -exec chmod 750 {} +
    find "${STEPPATH}/$d" -type f -exec chown root:"$STEP_USER" {} + -exec chmod 640 {} +
done
# backups of ca.json hold the same secrets; step-ca never reads them
find "${STEPPATH}/config" -name 'ca.json.bak.*' -exec chown root:root {} + -exec chmod 600 {} +
chown -R root:root "${STEPPATH}/secrets"; chmod 700 "${STEPPATH}/secrets"

for f in config/ca.json certs/root_ca.crt certs/intermediate_ca.crt; do
    sudo -u "$STEP_USER" test -r "${STEPPATH}/$f" || error "${STEP_USER} cannot read $f"
done
info "${STEP_USER} can read config/certs"

# ── 3. unit drop-in and restart ───────────────────────────────────────────────

hdr "Switching the unit to User=${STEP_USER}"
install -d -m 755 "$(dirname "$DROPIN")"
cat > "$DROPIN" <<EOF
# Managed by infra/tinyca/step-ca-user.sh — run step-ca unprivileged.
# Rollback: sudo bash step-ca-user.sh --rollback
[Service]
User=${STEP_USER}
Group=${STEP_USER}
SupplementaryGroups=plugdev
EOF
systemctl daemon-reload

# db/ is handed over only while step-ca is stopped: a running (root) step-ca writes new badger
# files on shutdown, which would be root-owned and unreadable for step (first attempt failed so).
systemctl stop step-ca
chown -R "$STEP_USER":"$STEP_USER" "${STEPPATH}/db"; chmod 700 "${STEPPATH}/db"
sudo -u "$STEP_USER" test -w "${STEPPATH}/db" || error "${STEP_USER} cannot write db/"
[[ -z "$(find "${STEPPATH}/db" ! -user "$STEP_USER" -print -quit)" ]] || error "db/ still has files not owned by ${STEP_USER}"
info "db/ owned by ${STEP_USER}"
systemctl start step-ca

# ── Verify ────────────────────────────────────────────────────────────────────

hdr "Verifying"
healthy || error "step-ca did not become healthy"
pid=$(systemctl show -p MainPID --value step-ca)
user=$(ps -o user= -p "$pid" | tr -d ' ')
[[ "$user" == "$STEP_USER" ]] || error "step-ca runs as '${user}', expected ${STEP_USER}"
info "step-ca pid ${pid} runs as ${user}, health ok"

# step-ca signs a fresh serving certificate at startup with the intermediate (slot 9c)
nb=$(echo | openssl s_client -connect 127.0.0.1:8443 2>/dev/null | openssl x509 -noout -startdate | cut -d= -f2)
(( $(date +%s) - $(date -d "$nb" +%s) < 300 )) || error "serving certificate not freshly signed (notBefore ${nb})"
info "fresh serving certificate (notBefore ${nb}) — YubiKey slot 9c signs"

names=$(curl -sk --max-time 8 "${CA_URL}/provisioners" \
    | python3 -c "import json,sys; print(' '.join(p['name'] for p in json.load(sys.stdin)['provisioners']))")
for want in acme admin-jwk keycloak-oidc sshpop; do
    case " ${names} " in *" ${want} "*) ;; *) error "provisioner ${want} missing" ;; esac
done
info "provisioners: ${names}"

code=$(curl -sk --max-time 8 -o /dev/null -w '%{http_code}' "${CA_URL}/acme/acme/directory")
[[ "$code" == "200" ]] || error "ACME directory returned ${code}"
info "acme directory: 200"

if systemctl cat ssh-host-cert-renew.service >/dev/null 2>&1; then
    before=$(ssh-keygen -L -f /etc/ssh/ssh_host_ed25519_key-cert.pub | awk '/Serial:/ {print $2}')
    systemctl start ssh-host-cert-renew.service
    after=$(ssh-keygen -L -f /etc/ssh/ssh_host_ed25519_key-cert.pub | awk '/Serial:/ {print $2}')
    [[ "$before" != "$after" ]] || error "SSH host certificate renewal did not produce a new certificate"
    info "SSH host certificate renewed (serial ${after}) — YubiKey slot 83 signs"
fi

ARMED=0
echo ""
echo -e "${GREEN}step-ca now runs as ${STEP_USER}.${NC} Rollback: sudo bash $0 --rollback"
echo "Saved state: ${STATE_DIR}"
