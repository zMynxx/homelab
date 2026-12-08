# SSO Operations - Kanidm (LXC 101) + oauth2-proxy (LXC 102)
#
# Persons, groups and group members are declared in infra/ansible/vars/identities.yaml,
# OAuth2 clients and logos in infra/ansible/vars/kanidm.yaml; both are reconciled by `just ansible-kanidm` (which
# also stores client secrets in host_vars/kanidm/secrets.sops.yaml). Members not
# listed there are removed on the next run, so edit that file instead of using
# the kanidm CLI. These recipes cover read-only and one-off operations only.
#
# Prerequisites:
#   - kanidm client configured (~/.config/kanidm/config with uri + verify_ca)
#   - logged in: kanidm login --name idm_admin

# Usage: just sso-reset-credentials lior
# The printed link uses KANIDM_URL; open it at https://kanidm.opnsense.internal/ui/reset?token=…
# Generate a one-time credential reset link for a user
sso-reset-credentials username:
	kanidm person credential create-reset-token --name idm_admin {{username}}

# Usage: just sso-list-users zot
# List members of an app's <app>-users and <app>-admins groups
sso-list-users app:
	kanidm group get --name idm_admin {{app}}-users
	kanidm group get --name idm_admin {{app}}-admins

# List all SSO apps registered in Kanidm
sso-list-apps:
	kanidm system oauth2 list --name idm_admin

# Usage: just sso-rotate-secret zot  (then re-run the app's playbook, e.g. just ansible-zot)
# Rotate an app's OAuth2 client secret, then store the new one in SOPS via ansible-kanidm
sso-rotate-secret app:
	kanidm system oauth2 reset-secrets --name idm_admin {{app}}
	just ansible-kanidm
	@echo "Secret rotated for {{app}}. Re-deploy its consumer (just ansible-{{app}} or the gitops SopsSecret)."
