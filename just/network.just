# ── OPNsense Network Management ───────────────────────────────────────────────
# Legacy flow (network/ansible); infra/ansible (just/ansible.just, `just ansible-firewall` etc.) is the primary flow.

ANSIBLE_DIR   := HOMELAB_DIR + "/network/ansible"

# Install Ansible collections (run once or after updating requirements.yaml)
network-install:
	cd "{{ANSIBLE_DIR}}" && \
	  pip3 install --upgrade httpx && \
	  ansible-galaxy collection install -r requirements.yaml

# Apply all OPNsense config (VLANs → aliases → firewall rules)
network-apply:
	cd "{{ANSIBLE_DIR}}" && \
	  SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/site.yaml

# Apply firewall aliases only
network-aliases:
	cd "{{ANSIBLE_DIR}}" && \
	  SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/aliases.yaml

# Apply firewall rules only
network-rules:
	cd "{{ANSIBLE_DIR}}" && \
	  SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/firewall_rules.yaml

# Apply VLAN definitions only
network-vlans:
	cd "{{ANSIBLE_DIR}}" && \
	  SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/vlans.yaml

# Encrypt the newest UniFi controller backup (.unf from autobackup or ~/Downloads) into the repo (or pass a .unf path)
unifi-backup file="":
	#!/usr/bin/env bash
	set -euo pipefail
	src="{{file}}"
	if [ -z "$src" ]; then
	  src=$(ls -t "$HOME/Library/Application Support/UniFi/data/backup/autobackup/"*.unf \
	    "$HOME/Downloads/"*.unf 2>/dev/null | head -1 || true)
	fi
	[ -n "$src" ] && [ -f "$src" ] || { echo "No .unf found — enable Auto Backup or run: just unifi-backup <path-to.unf>"; exit 1; }
	mkdir -p "{{HOMELAB_DIR}}/network/unifi-backups"
	out="{{HOMELAB_DIR}}/network/unifi-backups/unifi-config.sops.bin"
	cd "{{HOMELAB_DIR}}"
	SOPS_AGE_KEY_FILE="{{AGE_KEY}}" sops --encrypt --input-type binary --output-type binary \
	  --filename-override "$out" "$src" > "$out.tmp" && mv "$out.tmp" "$out"
	echo "Encrypted $src → $out"

# Dry-run (check mode) — show what would change without applying
network-check:
	cd "{{ANSIBLE_DIR}}" && \
	  SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/site.yaml --check --diff
