#!/usr/bin/env bash
# ssh-ca-host.sh — let the CA host itself accept TinyCA SSH user certificates for `zmynx`.
# The Pi is in the Ansible `offline` group (decision D7), so this mirrors roles/ssh_ca by hand.
#
#   scp infra/tinyca/pki/ssh_user_ca.pub infra/tinyca/ssh-ca-host.sh zmynx@192.168.10.37:/tmp/
#   ssh -t zmynx@192.168.10.37 'sudo bash /tmp/ssh-ca-host.sh /tmp/ssh_user_ca.pub'
#
# Additive: zmynx's authorized_keys stay — if the CA is down, the CA host must still be
# reachable. Idempotent. The drop-in is validated with `sshd -t` before sshd is reloaded.

set -euo pipefail

CA_PUB="${1:-/tmp/ssh_user_ca.pub}"
ACCOUNT="zmynx"
PRINCIPALS="ssh-admins"
DROPIN="/etc/ssh/sshd_config.d/20-homelab-ssh-ca.conf"

[[ $EUID -eq 0 ]] || { echo "run as root: sudo bash $0 [ssh_user_ca.pub]" >&2; exit 1; }
grep -q '^ecdsa-sha2-nistp256 ' "$CA_PUB" || { echo "not an SSH CA public key: $CA_PUB" >&2; exit 1; }
grep -q '^Include /etc/ssh/sshd_config.d/\*.conf' /etc/ssh/sshd_config \
    || { echo "sshd_config does not include sshd_config.d — refusing" >&2; exit 1; }

install -m 644 -o root -g root "$CA_PUB" /etc/ssh/homelab_user_ca.pub
install -d -m 755 -o root -g root /etc/ssh/auth_principals
printf '%s\n' "$PRINCIPALS" > /etc/ssh/auth_principals/${ACCOUNT}
chmod 644 /etc/ssh/auth_principals/${ACCOUNT}

cat > "${DROPIN}.new" <<'EOF'
# Managed by infra/tinyca/ssh-ca-host.sh — TinyCA SSH user certificates
TrustedUserCAKeys /etc/ssh/homelab_user_ca.pub
AuthorizedPrincipalsFile /etc/ssh/auth_principals/%u
EOF
chmod 644 "${DROPIN}.new"
mv "${DROPIN}.new" "$DROPIN"

if sshd -t; then
    systemctl reload ssh
    echo "ok: sshd reloaded"
    sshd -T | grep -iE '^(trustedusercakeys|authorizedprincipalsfile) '
else
    rm -f "$DROPIN"
    echo "sshd -t failed — drop-in removed, sshd untouched" >&2
    exit 1
fi
