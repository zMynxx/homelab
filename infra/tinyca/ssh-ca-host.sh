#!/usr/bin/env bash
# ssh-ca-host.sh — let the CA host itself use TinyCA SSH certificates: accept user certificates
# for `zmynx`, and present a host certificate that renews itself weekly.
# The Pi is in the Ansible `offline` group (decision D7), so this mirrors roles/ssh_ca by hand.
#
#   scp infra/tinyca/pki/ssh_user_ca.pub infra/tinyca/ssh-ca-host.sh zmynx@192.168.10.37:/tmp/
#   ssh -t zmynx@192.168.10.37 'sudo bash /tmp/ssh-ca-host.sh /tmp/ssh_user_ca.pub'
#
# Additive: zmynx's authorized_keys stay — if the CA is down, the CA host must still be
# reachable. Idempotent. The drop-in is validated with `sshd -t` before sshd is reloaded.
# The initial host certificate is signed with admin-jwk (password already on this host at
# /root/.stepca-admin-pw); renewals use SSHPOP (`step ssh renew`).

set -euo pipefail

CA_PUB="${1:-/tmp/ssh_user_ca.pub}"
ACCOUNT="zmynx"
PRINCIPALS="ssh-admins"
DROPIN="/etc/ssh/sshd_config.d/20-homelab-ssh-ca.conf"
CA_URL="https://192.168.10.37:8443"
CA_ROOT="/usr/local/share/ca-certificates/homelab-root-ca.crt"
ADMIN_PW_FILE="/root/.stepca-admin-pw"
HOST_KEY="/etc/ssh/ssh_host_ed25519_key"
HOST_CERT="${HOST_KEY}-cert.pub"
HOST_PRINCIPALS=(tinyca tinyca.opnsense.internal 192.168.10.37)

[[ $EUID -eq 0 ]] || { echo "run as root: sudo bash $0 [ssh_user_ca.pub]" >&2; exit 1; }
grep -q '^ecdsa-sha2-nistp256 ' "$CA_PUB" || { echo "not an SSH CA public key: $CA_PUB" >&2; exit 1; }
grep -q '^Include /etc/ssh/sshd_config.d/\*.conf' /etc/ssh/sshd_config \
    || { echo "sshd_config does not include sshd_config.d — refusing" >&2; exit 1; }

# ── User certificates for zmynx ───────────────────────────────────────────────

install -m 644 -o root -g root "$CA_PUB" /etc/ssh/homelab_user_ca.pub
install -d -m 755 -o root -g root /etc/ssh/auth_principals
printf '%s\n' "$PRINCIPALS" > /etc/ssh/auth_principals/${ACCOUNT}
chmod 644 /etc/ssh/auth_principals/${ACCOUNT}

# ── Host certificate (issue if missing or expiring within 7 days) ─────────────

need_cert=1
if [[ -f "$HOST_CERT" ]]; then
    until=$(ssh-keygen -L -f "$HOST_CERT" | sed -n 's/.*Valid: from [^ ]* to \([^ ]*\).*/\1/p')
    if [[ -n "$until" ]] && (( $(date -d "$until" +%s) - $(date +%s) > 7*86400 )); then
        need_cert=0
        echo "host certificate valid until ${until} — kept"
    fi
fi
if [[ $need_cert -eq 1 ]]; then
    [[ -s "$ADMIN_PW_FILE" ]] || { echo "missing ${ADMIN_PW_FILE} (admin-jwk password)" >&2; exit 1; }
    args=()
    for p in "${HOST_PRINCIPALS[@]}"; do args+=(--principal "$p"); done
    step ssh certificate --host --sign --issuer admin-jwk --provisioner-password-file "$ADMIN_PW_FILE" \
        --ca-url "$CA_URL" --root "$CA_ROOT" --not-after 720h --force "${args[@]}" \
        tinyca.opnsense.internal "${HOST_KEY}.pub"
    chmod 644 "$HOST_CERT"
fi

cat > /etc/systemd/system/ssh-host-cert-renew.service <<EOF
# Managed by infra/tinyca/ssh-ca-host.sh
[Unit]
Description=Renew the SSH host certificate from TinyCA (SSHPOP)
After=network-online.target step-ca.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/step ssh renew --force --ca-url ${CA_URL} --root ${CA_ROOT} ${HOST_CERT} ${HOST_KEY}
ExecStartPost=/bin/systemctl reload ssh
EOF
cat > /etc/systemd/system/ssh-host-cert-renew.timer <<'EOF'
# Managed by infra/tinyca/ssh-ca-host.sh
[Unit]
Description=Weekly SSH host certificate renewal

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
systemctl enable --now ssh-host-cert-renew.timer >/dev/null

# ── sshd drop-in ──────────────────────────────────────────────────────────────

cat > "${DROPIN}.new" <<EOF
# Managed by infra/tinyca/ssh-ca-host.sh — TinyCA SSH user and host certificates
TrustedUserCAKeys /etc/ssh/homelab_user_ca.pub
AuthorizedPrincipalsFile /etc/ssh/auth_principals/%u
HostCertificate ${HOST_CERT}
EOF
chmod 644 "${DROPIN}.new"
cp -a "$DROPIN" "${DROPIN}.bak" 2>/dev/null || true
mv "${DROPIN}.new" "$DROPIN"

if sshd -t; then
    systemctl reload ssh
    echo "ok: sshd reloaded"
    sshd -T | grep -iE '^(trustedusercakeys|authorizedprincipalsfile|hostcertificate) '
    ssh-keygen -L -f "$HOST_CERT" | grep -E 'Valid|Principals' -A3 | grep -v '^--'
else
    if [[ -f "${DROPIN}.bak" ]]; then mv "${DROPIN}.bak" "$DROPIN"; else rm -f "$DROPIN"; fi
    echo "sshd -t failed — previous drop-in restored, sshd untouched" >&2
    exit 1
fi
rm -f "${DROPIN}.bak"
