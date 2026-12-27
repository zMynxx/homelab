# ── Ansible — server maintenance, Proxmox LXC, Caddy routes ────────────────

INFRA_ANSIBLE_DIR := justfile_directory() + "/infra/ansible"

# Install required Ansible collections
ansible-deps:
	cd "{{INFRA_ANSIBLE_DIR}}" && ansible-galaxy collection install -r requirements.yaml -p ./collections --force

# Test connectivity to all inventory hosts
ansible-ping *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible all -m ping {{ARGS}}

# One-time bootstrap: admin user + SSH key + sudo + TinyCA trust, then SSH hardening (prompts for the host's password)
ansible-bootstrap host user="root":
	#!/usr/bin/env bash
	set -euo pipefail
	cd "{{INFRA_ANSIBLE_DIR}}"
	extra=(); [ "{{user}}" != "root" ] && extra+=(--ask-become-pass)
	SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/bootstrap.yaml \
	  --limit "{{host}}" -e bootstrap_user="{{user}}" --ask-pass ${extra[@]+"${extra[@]}"} --diff

# Run baseline config + package updates (e.g. just ansible-update --limit pve -e updates_allow_reboot=true)
ansible-update *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/maintenance.yaml --diff {{ARGS}}

# Dry-run of ansible-update
ansible-update-check *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/maintenance.yaml --diff --check {{ARGS}}

# Create Proxmox VMs listed in infra/ansible/vars/vm.yaml (one at a time: -e vm_names=talos-cp-1)
ansible-vm *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/vm.yaml --diff {{ARGS}}

# Create LXC containers listed in infra/ansible/vars/lxc.yaml
ansible-lxc *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/lxc.yaml --diff {{ARGS}}

# Configure oauth2-proxy (LXC 102, community-scripts install) for Caddy SSO via Keycloak
ansible-oauth2-proxy *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/oauth2-proxy.yaml --diff {{ARGS}}

# Configure Zot (LXC 103, community-scripts install): pull-through cache config
ansible-zot *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/zot.yaml --diff {{ARGS}}

# Configure Teleport (LXC 106, community-scripts install): v19 channel, teleport.yaml, admin invite
ansible-teleport *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/teleport.yaml --diff {{ARGS}}

# Configure Homarr (LXC 108, community-scripts install): app dashboard with Keycloak OIDC
ansible-homarr *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/homarr.yaml --diff {{ARGS}}

# Configure the media stack (LXC 114, community-scripts docker install): ZFS dataset + mounts on pve, then Compose (gluetun, qBittorrent, *arr, Bazarr+, Seerr)
ansible-media *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/media.yaml --diff {{ARGS}}

# Configure Jellyfin (LXC 115, community-scripts install): media mount + GPU on pve, then Intel QSV, first-run setup, Intro Skipper and libraries via the API
ansible-jellyfin *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/jellyfin.yaml --diff {{ARGS}}

# Configure NetBox (LXC 117, community-scripts install): IPAM/DCIM with Keycloak OIDC
ansible-netbox *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/netbox.yaml --diff {{ARGS}}

# Configure ntfy (LXC 118, community-scripts install): push notifications with ntfy's own users (deny-all)
ansible-ntfy *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/ntfy.yaml --diff {{ARGS}}

# Configure Grafana (LXC 120, community-scripts install): dashboards and alerting with Keycloak OIDC
ansible-grafana *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/grafana.yaml --diff {{ARGS}}

# Deploy Grafana Alloy agents (pve, running LXCs, OPNsense): host metrics -> VictoriaMetrics, logs -> VictoriaLogs
ansible-alloy *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/alloy.yaml --diff {{ARGS}}

# Sync NetBox from the repo (sites, devices, cables, VLANs, prefixes, IPs, LXCs/VMs): repo vars are the source of truth (use --check to preview)
ansible-netbox-sync *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/netbox-sync.yaml --diff {{ARGS}}

# Configure LLDAP (LXC 109, community-scripts install): config, admin from SOPS, users/groups from vars/identities.yaml (--check previews)
ansible-lldap *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/lldap.yaml --diff {{ARGS}}

# Configure Keycloak (LXC 113, community-scripts install): service, admin, homelab realm + LLDAP federation
ansible-keycloak *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/keycloak.yaml --diff {{ARGS}}

# Configure the Keycloak OpenID realm + group ACLs on the Proxmox web UI (run ansible-keycloak first; root@pam stays)
ansible-pve-oidc *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/pve-oidc.yaml --diff {{ARGS}}

# Create the PVE user/group/API token for Crossplane; the secret goes to a root-only file on pve (rotate: -e pve_crossplane_rotate=true)
ansible-pve-crossplane-token *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/pve-crossplane-token.yaml --diff {{ARGS}}

# Revoke Crossplane's PVE access: delete its user (and token), ACL and group
ansible-pve-crossplane-revoke *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/pve-crossplane-revoke.yaml --diff {{ARGS}}

# Install the os-openid-connect plugin + Keycloak login on the OPNsense web GUI (run ansible-keycloak and ansible-unbound first; local login stays; use --check to preview)
ansible-opnsense-oidc *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/opnsense-oidc.yaml {{ARGS}}

# Trust TinyCA SSH user certificates on sshd hosts (pve, Debian): user CA + principals per account
ansible-ssh-ca *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/ssh-ca.yaml --diff {{ARGS}}

# Install + join the Teleport SSH agent on hosts in the teleport_agents group (e.g. just ansible-teleport-agent --limit zot)
ansible-teleport-agent *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/teleport-agent.yaml --diff {{ARGS}}

# Configure Semaphore UI (LXC 107, community-scripts install): Ansible automation UI with Keycloak OIDC
ansible-semaphore *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/semaphore.yaml --diff {{ARGS}}

# Install/register the Semaphore global runner (LXC 116) that runs every Semaphore task
ansible-semaphore-runner *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/semaphore-runner.yaml --diff {{ARGS}}

# Print a Semaphore task's log, read-only from the server's SQLite DB (latest task if no id;
# e.g. just semaphore-log 4, or just semaphore-log 4 'fatal|FAILED' to filter lines)
semaphore-log id="" filter="":
	#!/usr/bin/env bash
	set -euo pipefail
	cd "{{INFRA_ANSIBLE_DIR}}"
	SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ANSIBLE_LOAD_CALLBACK_PLUGINS=1 ANSIBLE_STDOUT_CALLBACK=ansible.builtin.json \
	  ansible semaphore -m ansible.builtin.script \
	  -a "roles/semaphore/files/semaphore-log.py '{{id}}' '{{filter}}'" \
	  | jq -r '.plays[0].tasks[0].hosts.semaphore | (.stdout // .msg | gsub("\r"; "")), (.stderr // "" | gsub("\r"; "") | select(. != ""))'

# Deploy/update Defguard Core (2.2.1) in LXC 104 (see roles/defguard for the manual UI steps)
ansible-defguard *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/defguard.yaml --diff {{ARGS}}

# Deploy/update the public Defguard Edge + Caddy (Dynu DNS-01) in DMZ LXC 105 (see roles/defguard_edge for the manual Core steps)
ansible-defguard-edge *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/defguard-edge.yaml --diff {{ARGS}}

# Apply AdGuard Home config from infra/ansible/vars/adguard.yaml (restarts AdGuard only on change; use --check to preview)
ansible-adguard *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/adguard.yaml {{ARGS}}

# Apply OPNsense aliases + firewall rules from infra/ansible/vars/firewall.yaml (exclusive, auto-restore on failure; use --check to preview)
ansible-firewall *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/firewall.yaml {{ARGS}}

# Apply DHCP (dnsmasq) + Unbound local-name forwarding from infra/ansible/vars/dhcp.yaml (auto-restore on failure; use --check to preview)
ansible-dhcp *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/dhcp.yaml {{ARGS}}

# Apply OPNsense VLAN devices from infra/ansible/vars/vlans.yaml (add/update only; use --check to preview)
ansible-vlans *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/vlans.yaml {{ARGS}}

# Apply OPNsense interface assignments from infra/ansible/vars/interfaces.yaml (use --check to preview; WAN/opt5 need -e opnsense_legacy_force=true)
ansible-interfaces *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/interfaces.yaml --diff {{ARGS}}

# Apply CrowdSec + Q-Feeds settings from infra/ansible/vars/security.yaml (use --check to preview)
ansible-security *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/security.yaml {{ARGS}}

# Apply Unbound DNS config from infra/ansible/vars/unbound.yaml (restarts Unbound only on change; use --check to preview)
ansible-unbound *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/unbound.yaml {{ARGS}}

# Apply Dynu DDNS (os-ddclient) from infra/ansible/vars/ddclient.yaml (use --check to preview)
ansible-ddclient *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/ddclient.yaml {{ARGS}}

# Install/configure the Defguard Gateway plugin on OPNsense (vars/defguard_gateway.yaml)
ansible-defguard-gateway *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/defguard-gateway.yaml {{ARGS}}

# Keep OPNsense built-in WireGuard empty (vars/wireguard.yaml; use --check to preview)
ansible-wireguard *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/wireguard.yaml {{ARGS}}

# AdGuard DNS answers for the routes in infra/ansible/vars/routes.yaml, then the Caddy routes on
# OPNsense. DNS first: Caddy requests the certificate right away and step-ca must resolve the name.
ansible-routes *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/adguard.yaml playbooks/routes.yaml --diff {{ARGS}}

# LLDAP users/groups then Keycloak realm/clients, behind the SOPS guard, with an OIDC health check:
# what the Semaphore "Reconcile identity" schedule runs (use --check to preview)
reconcile-identity *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/reconcile-identity.yaml --diff {{ARGS}}

# Install/verify the Homelab Root CA (pinned fingerprint) on every host that trusts it (use --check to preview)
ansible-certs-trust *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/certs-trust.yaml --diff {{ARGS}}

# Read-only certificate health check (the daily Semaphore job): routes, step-ca, pve, CA expiry, trust anchors, SSH host certs; fails and notifies via ntfy on findings
ansible-certs-check *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/certs-check.yaml {{ARGS}}

# Force Caddy to re-issue certificates: deletes the stored cert of the failing routes (or -e certs_renew_hosts=grafana,keycloak) and restarts Caddy once; manual only
ansible-certs-renew *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/certs-renew.yaml {{ARGS}}

# Apply Defguard Core config (groups from vars/identities.yaml, location, MFA, ACLs) from infra/ansible/vars/defguard_config.yaml (use --check to preview)
ansible-defguard-config *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/defguard-config.yaml --diff {{ARGS}}

# List pending Teleport access requests (e.g. kube-admin break-glass)
teleport-requests:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible teleport -m ansible.builtin.command -a "/usr/local/bin/tctl requests ls"

# Approve a Teleport access request by ID (requests can't be self-approved in the UI)
teleport-approve id reason="approved via just":
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible teleport -m ansible.builtin.command -a "/usr/local/bin/tctl requests approve {{id}} --reason '{{reason}}'"
