#!/usr/bin/env bash
# provisioners-bundle.sh — build the one-time secret bundle that provisioners-setup.sh
# consumes on the CA host. Run this on the workstation, never on the Pi.
#
#   ./infra/tinyca/provisioners-bundle.sh
#   scp /tmp/stepca-bundle-XXXX/* zmynx@192.168.10.37:/tmp/stepca-bundle/
#   ssh zmynx@192.168.10.37 'sudo bash /path/to/provisioners-setup.sh --bundle /tmp/stepca-bundle'
#
# Contents (all 0600): ssh_user_ca_key, ssh_host_ca_key, admin_jwk_password, keycloak_client_secret.
# Nothing is printed but the bundle path, so the secrets never land in shell history or logs.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SSH_CA_FILE="${REPO_ROOT}/infra/tinyca/pki/ssh-ca.sops.yaml"
KEYCLOAK_FILE="${REPO_ROOT}/infra/ansible/inventory/host_vars/keycloak/secrets.sops.yaml"
export SOPS_AGE_KEY_FILE="${SOPS_AGE_KEY_FILE:-${REPO_ROOT}/key.txt.secret}"
if [[ ! -f "$SOPS_AGE_KEY_FILE" && -f "${REPO_ROOT}/key.txt.secret" ]]; then
    SOPS_AGE_KEY_FILE="${REPO_ROOT}/key.txt.secret"
    export SOPS_AGE_KEY_FILE
fi

[[ -f "$SOPS_AGE_KEY_FILE" ]] || { echo "missing age key: $SOPS_AGE_KEY_FILE" >&2; exit 1; }
command -v sops >/dev/null || { echo "sops not installed" >&2; exit 1; }

OUT="$(mktemp -d "${TMPDIR:-/tmp}/stepca-bundle-XXXXXX")"
chmod 700 "$OUT"

sops -d --extract '["ssh_user_ca_key"]' "$SSH_CA_FILE" > "${OUT}/ssh_user_ca_key"
sops -d --extract '["ssh_host_ca_key"]' "$SSH_CA_FILE" > "${OUT}/ssh_host_ca_key"
sops -d --extract '["admin_jwk_password"]' "$SSH_CA_FILE" > "${OUT}/admin_jwk_password"
sops -d --output-type json --extract '["keycloak_secret_client_secrets"]' "$KEYCLOAK_FILE" \
    | python3 -c "import json,sys; print(json.load(sys.stdin)['step-ca'], end='')" \
    > "${OUT}/keycloak_client_secret"

chmod 600 "${OUT}"/*
for f in ssh_user_ca_key ssh_host_ca_key admin_jwk_password keycloak_client_secret; do
    [[ -s "${OUT}/${f}" ]] || { echo "empty extraction: ${f}" >&2; rm -rf "$OUT"; exit 1; }
done
grep -q 'BEGIN .*PRIVATE KEY' "${OUT}/ssh_user_ca_key" \
    || { echo "ssh_user_ca_key is not a PEM private key" >&2; rm -rf "$OUT"; exit 1; }

echo "bundle ready: ${OUT}"
echo "next:"
echo "  ssh zmynx@192.168.10.37 'install -d -m 700 /tmp/stepca-bundle'"
echo "  scp ${OUT}/* zmynx@192.168.10.37:/tmp/stepca-bundle/"
echo "  ssh -t zmynx@192.168.10.37 'sudo bash <repo>/infra/tinyca/provisioners-setup.sh --bundle /tmp/stepca-bundle'"
echo "remove locally afterwards: rm -rf ${OUT}"
