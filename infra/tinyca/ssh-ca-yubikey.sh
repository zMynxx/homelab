#!/usr/bin/env bash
# ssh-ca-yubikey.sh — generate the SSH CA keys inside the YubiKey (PIV retired slots 82/83).
#
# Run as root on the CA host (tinyca, 192.168.10.37), interactively:
#   sudo bash ssh-ca-yubikey.sh
#
# Slot map: 9a root CA, 9c intermediate CA (both untouched), 82 SSH user CA, 83 SSH host CA.
# Keys are ECDSA P-256 (firmware 5.4.3 has no PIV Ed25519), PIN policy ONCE, touch NEVER so
# step-ca can sign unattended. They are generated on the device and cannot be exported or
# backed up: losing the YubiKey means a new SSH CA and redistributing its public keys.
#
# What this does:
#   1. Stops step-ca (it holds the PIV interface); a trap restarts it on any exit if it was running
#   2. For each slot: skip if it already holds a P-256 key with touch NEVER; abort if it holds
#      anything else; otherwise generate (ykman prompts for the PIN or management key)
#   3. Prints both public keys in OpenSSH format — commit them as pki/ssh_{user,host}_ca.pub
#
# ykman asks for the PIN when the management key is PIN-protected (as on this YubiKey), or
# for the management key itself otherwise. step-ca signs with the PIN already in ca.json. No slot certificate is written; step-ca reads the public
# key from slot metadata (firmware >= 5.3).

set -euo pipefail

YKMAN="${YKMAN:-ykman}"
OUT_DIR="${OUT_DIR:-/root/ssh-ca-pub}"
declare -A SLOT_NAME=([82]="user" [83]="host")

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'
info()  { echo -e "${GREEN}[INFO]${NC}  $*"; }
warn()  { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }
hdr()   { echo -e "${CYAN}[STEP]${NC}  $*"; }

[[ $EUID -eq 0 ]] || error "Must be run as root: sudo bash ssh-ca-yubikey.sh"
command -v "$YKMAN" >/dev/null || error "ykman not found"
command -v ssh-keygen >/dev/null || error "ssh-keygen not found"

# ── Stop step-ca, always restore its previous state ───────────────────────────

WAS_ACTIVE=0
systemctl is-active --quiet step-ca && WAS_ACTIVE=1
restore_service() {
    if [[ $WAS_ACTIVE -eq 1 ]]; then
        systemctl start step-ca || true
        sleep 3
        systemctl is-active --quiet step-ca \
            && info "step-ca restarted (configuration unchanged)" \
            || warn "step-ca did not come back — journalctl -u step-ca -n 50"
    fi
}
trap restore_service EXIT

if [[ $WAS_ACTIVE -eq 1 ]]; then
    hdr "Stopping step-ca (it holds the YubiKey PIV interface)"
    systemctl stop step-ca
fi

"$YKMAN" piv info >/dev/null 2>&1 || error "YubiKey PIV not reachable (is it plugged in, is pcscd running?)"

# ── Slots ─────────────────────────────────────────────────────────────────────

install -d -m 700 "$OUT_DIR"

for slot in 82 83; do
    name="${SLOT_NAME[$slot]}"
    hdr "Slot ${slot} — SSH ${name} CA"

    if meta=$("$YKMAN" piv keys info "$slot" 2>/dev/null); then
        echo "$meta" | sed 's/^/        /'
        echo "$meta" | grep -qiE 'algorithm:[[:space:]]*ECCP256' \
            || error "slot ${slot} holds a non-P-256 key — refusing to overwrite; inspect it by hand"
        echo "$meta" | grep -qiE 'touch[^:]*:[[:space:]]*NEVER' \
            || error "slot ${slot} key requires touch — step-ca cannot sign unattended; fix by hand"
        info "slot ${slot} already provisioned — left untouched"
    else
        info "slot ${slot} is empty — generating (enter the PIV PIN / management key when asked)"
        "$YKMAN" piv keys generate --algorithm ECCP256 \
            --pin-policy ONCE --touch-policy NEVER \
            "$slot" "${OUT_DIR}/ssh_${name}_ca.pem"
    fi

    "$YKMAN" piv keys export "$slot" "${OUT_DIR}/ssh_${name}_ca.pem"
    ssh-keygen -i -m PKCS8 -f "${OUT_DIR}/ssh_${name}_ca.pem" \
        | sed "s/\$/ Homelab SSH ${name^} CA/" > "${OUT_DIR}/ssh_${name}_ca.pub"
done

# ── Report ────────────────────────────────────────────────────────────────────

echo ""
echo -e "${GREEN}SSH CA keys are on the YubiKey.${NC} Public keys (commit as infra/tinyca/pki/*.pub):"
for name in user host; do
    echo "  ssh_${name}_ca.pub: $(cat "${OUT_DIR}/ssh_${name}_ca.pub")"
done
echo ""
echo "Next: sudo bash provisioners-setup.sh --bundle DIR"
