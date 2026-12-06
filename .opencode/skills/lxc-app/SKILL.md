---
name: lxc-app
description: Add a new web app to the homelab as a Proxmox LXC installed by a community-scripts (ProxmoxVE) script, configured by Ansible, fronted by Caddy on OPNsense, with Kanidm OIDC SSO. Use when the user wants to deploy/add/onboard a new LXC app or service like zot, oauth2-proxy or defguard.
---

# New community-script LXC app

Reference implementation: **zot** (CT 103), which uses native OIDC. For an app with no
OIDC support, copy **oauth2-proxy** (CT 102) and use Caddy `sso: true` instead.
All paths below are relative to `infra/ansible/` unless they start with `just/` or `logos/`.

**Flow:** do all the work in an isolated worktree branched from `origin/main`. Open a PR
to `main` and stop there. The user reviews the PR and decides when to apply and merge.
Never merge yourself, and never push to `main`.

## 0. Create the worktree

Run these from the main checkout (`REPO` = its absolute path):
```bash
git -C "$REPO" fetch origin
WT="$REPO/../homelab-worktrees/<app>"
git -C "$REPO" worktree add -b feat/<app>-lxc "$WT" origin/main
# Gitignored items a fresh worktree lacks. Symlink them; never copy the age key.
ln -s "$(readlink "$REPO/key.txt.secret")" "$WT/key.txt.secret"
ln -s "$REPO/infra/ansible/collections" "$WT/infra/ansible/collections"
```
- If the branch or worktree already exists, reuse it: check `git worktree list` first.
- From here on, every read, edit, `just` and `git` command runs in `$WT`. In opencode, you
  can move the session there with `tools.opencode.session_move({directory: WT})`.
- Leave the main checkout alone. It may have unrelated uncommitted work.

## 1. Gather inputs (ask the user for anything missing)

| Input | How to pick it |
|---|---|
| `app` | lowercase-kebab. It is used as the hostname, inventory host, role, playbook and Kanidm client name. Roles use snake_case (`roles/oauth2_proxy`). |
| community script | The exact `ct/<name>.sh` name. Verify it exists: `curl -fsI https://raw.githubusercontent.com/community-scripts/ProxmoxVE/main/ct/<name>.sh`. The name may differ from the app (`zot-registry`). Read the matching `install/<name>-install.sh` to learn the install paths, the systemd unit, the config file and the port. |
| ctid | The next free number after the highest `ctid` in `vars/lxc.yaml`. |
| IP | The next free `192.168.30.6x` in `vars/dhcp.yaml` `dnsmasq_hosts` (VLAN30 Internal). Use the DMZ (VLAN 20) only if the app is public-facing. |
| hwaddr | Generate a unique `BC:24:11:xx:xx:xx` that is not already in `vars/lxc.yaml`. |
| cores / memory / disk | Start from the script's `var_cpu`/`var_ram`/`var_disk` defaults. |
| SSO mode | **native** if the app speaks OIDC. **forward-auth** (oauth2-proxy) if it doesn't. Use **none** only if the user says so. |
| VPN access | Ask whether Defguard VPN clients need it, and whether they need only the Caddy URL or also a direct port. If yes, do step 5a. |

**Parallel work:** other `feat/*-lxc` branches may already have claimed a ctid, IP or MAC
that `main` doesn't show yet. Before picking one, check the open PRs and branches:
`gh pr list --state open --search "lxc in:title"` and
`git grep -h -E 'ctid:|ip: 192.168.30|hwaddr' $(git branch -r --list 'origin/feat/*-lxc') -- infra/ansible/vars`.

Check the community-scripts page or the install script for app-specific OIDC quirks:
no PKCE, RS256-only, or required name claims. Search the app's docs if needed.

## 2. Declare the container

- `vars/lxc.yaml`: add an entry under `lxc_containers`:
  ```yaml
  - ctid: <ctid>
    hostname: <app>
    description: <App> — <purpose> — community-scripts
    community_script: <script-name>
    cores: <n>
    memory: <MiB>
    disk: <GiB>
    hwaddr: <BC:24:11:..>
  ```
- `inventory/hosts.yaml`: add `<app>: {proxmox_vmid: <ctid>}` under `lxc.hosts`.
- `vars/dhcp.yaml`: add
  `{host: <app>, ip: 192.168.30.<n>, hwaddr: "<lowercase mac>", descr: <App> LXC <ctid> on pve}`
  to `dnsmasq_hosts`.

## 3. Kanidm identity (skip for SSO mode none)

In `vars/kanidm.yaml`:
- Add the groups `{name: <app>-users, members: []}` and `{name: <app>-admins, members: [lior]}`.
- Add the client to `kanidm_oauth2_clients`:
  ```yaml
  - name: <app>
    displayname: <App>
    landing: https://<app>.opnsense.internal
    image: <app>.png              # file in repo-root logos/; omit and leave a comment if there is none
    redirects: [https://<app>.opnsense.internal/<app-specific callback path>]
    scope_maps:
      <app>-users: [openid, email, profile, groups]
      <app>-admins: [openid, email, profile, groups]
  ```
  Add `pkce: false`, `legacy_crypto: true`, `prefer_short_username: true` or `claim_maps`
  **only** when the app needs them, and leave a comment explaining why. The `zot` and
  `defguard` entries show the pattern.
- With forward-auth, the oauth2-proxy client already covers the app. Add a client only if
  you need per-app group gating.

## 4. Ansible role + playbook

- `roles/<app_snake>/`:
  - `defaults/main.yaml`: start with a comment that names the community-script install
    paths. Then add the port, the dirs and the OIDC vars:
    ```yaml
    <app>_external_url: "https://<app>.{{ homelab_domain }}"
    <app>_oidc_issuer: "https://kanidm.{{ homelab_domain }}/oauth2/openid/<app>"
    <app>_oidc_client_id: <app>
    <app>_oidc_client_secret: "{{ hostvars['kanidm'].kanidm_oauth2_secrets[<app>_oidc_client_id] }}"
    <app>_oidc_group_suffix: "kanidm.{{ homelab_domain }}"   # groups claim = <group>@<suffix>
    ```
  - `tasks/main.yaml`: follow `roles/zot/tasks/main.yaml`. Each task should:
    - Create the data dirs.
    - Trust the Caddy local CA (`files/caddy-local-ca.crt`, copied from `roles/zot/files/`).
      This step stays until TinyCA is back.
    - Template the config and secrets. Use `mode: "0600"` and `no_log: true` for anything
      that holds a secret, and `validate:` if the app has a config checker.
    - Start and enable the systemd unit.
    - `meta: flush_handlers`.
    - Poll a local health URL with `ansible.builtin.uri` until it returns 200.
  - **Do not reinstall the app.** The community script installs it once. The role only
    configures it.
  - `templates/`, plus `handlers/main.yaml` with `Restart <app>` (systemd) and, if the CA
    is copied, `Update CA certificates`.
- `playbooks/<app>.yaml`:
  ```yaml
  ---
  # <App> in LXC <ctid> (created by the community script via just ansible-lxc)
  - name: <App>
    hosts: <app>
    gather_facts: false
    roles:
      - <app_snake>
  ```
- App-local secrets (not the Kanidm client secret) go in
  `inventory/host_vars/<app>/secrets.sops.yaml`, created with `sops`. Never write plaintext.

## 5. Route + DNS

Add to `vars/routes.yaml`:
```yaml
  # <App> in LXC <ctid> (native Kanidm OIDC | oauth2-proxy forward_auth)
  - host: <app>
    upstream: http://192.168.30.<n>:<port>
    # sso: true      # forward-auth mode only
    # vpn: true      # if VPN clients need it
```
Add `tls_skip_verify: true` only when the upstream is HTTPS with a self-signed cert.

### 5a. Defguard VPN access (only if VPN access = yes)

VPN clients need two things: a Caddy route with `vpn: true` (above), which also gives
them an AdGuard answer, and a Defguard rule for the app's groups. The OPNsense `opt3`
(wg0) rule hands everything to the Defguard ACL anchor, so `vars/firewall.yaml` needs no
change. This step needs `vars/defguard_config.yaml`. If that file isn't on `origin/main`
yet, skip the step and list it as a manual follow-up in the PR.

All Caddy-fronted apps reuse the shared `Caddy` destination (192.168.30.1:443) and the
`DNS` destination. Don't create a new destination per app. Add only the rule to
`defguard_config_acl_rules` in `vars/defguard_config.yaml`:
```yaml
  <app>-vpn:
    enabled: true
    locations: [homelab]
    allowed_groups: [<app>-users, <app>-admins]   # Kanidm mirror groups
    allow_all_network_devices: true
    destinations: [DNS, Caddy]
    # Unused manual fields the API still stores; mirror the destinations (see zot-vpn)
    addresses: [192.168.30.1, 192.168.40.1]
    protocols: [tcp, udp]
    any_address: true
    any_port: true
    any_protocol: true
```
- The groups come from step 3. The `defguard_config` role mirrors every `kanidm_groups`
  entry into Defguard, so don't add Defguard groups by hand.
- The `Caddy` destination opens every Caddy-fronted site, not just this app. The rule
  decides who may use the VPN for this app. What limits access per site is the route's
  `vpn: true` and the app's own OIDC login. Say this in the PR.
- **Exception, direct CT port.** If VPN clients also need a port directly on the CT (like
  Zot's `:5000` registry), add an app-specific destination with `192.168.30.<n>` and that
  port, and include it in the rule's `destinations`. Also add `192.168.30.<n>/32` to
  `defguard_config_locations.homelab.allowed_ips`. The tunnel is split, so traffic to an IP
  that isn't listed there never enters the VPN.

## 6. just recipe

Add the recipe to `just/ansible.just`, next to the other app recipes:
```just
# Configure <App> (LXC <ctid>, community-scripts install): <one-line purpose>
ansible-<app> *ARGS:
	cd "{{INFRA_ANSIBLE_DIR}}" && SOPS_AGE_KEY_FILE="{{AGE_KEY}}" ansible-playbook playbooks/<app>.yaml --diff {{ARGS}}
```

## 7. Validate, commit, open the PR

1. Validate offline in `$WT`: `ansible-playbook --syntax-check playbooks/<app>.yaml`, plus
   `ansible-lint` if it is installed and `yamllint` on the changed files.
2. Run `git status`. Only the files from steps 2–6 should have changed. Confirm that no
   plaintext secret, `key.txt.secret` or the `collections` symlink is staged.
3. Commit (`feat(<app>): add <App> LXC with Kanidm OIDC`) and
   `git push -u origin feat/<app>-lxc`.
4. Write the PR body (load the `pr` skill if it is available) and run
   `gh pr create --base main --head feat/<app>-lxc --title "feat(<app>): add <App> LXC app" --body-file <tmpfile>`.
   The body must include:
   - What the app is, the community script and the SSO mode.
   - The chosen ctid, IP, MAC and sizing.
   - Any Kanidm quirks you set, with the reasons.
   - VPN access: the Defguard rule, plus the note that the `Caddy` destination is shared
     (or the follow-up, if step 5a was skipped).
   - The ordered apply plan from step 8, as a checklist.
   - Manual follow-ups, such as a missing logo.
5. Give the user the PR URL, and **stop**. The user reviews the PR and tells you whether
   to apply it, change it, or close it.

## 8. Apply (only after the user approves the PR)

Applying changes live infrastructure. Run from `$WT` (the PR branch) and **confirm the
commands with the user first**. Run them in this order, and check `--check` output where
it is supported:

1. `just ansible-dhcp`: adds the static lease. It must exist before the CT boots.
2. `just ansible-lxc --limit pve`: runs the community script unattended, which takes
   minutes. The role only creates missing CTs.
3. `just ansible-kanidm`: creates the groups and the client, and writes
   `kanidm_oauth2_secrets.<app>` into SOPS.
4. `just ansible-<app>`: configures the app.
5. `just ansible-routes`: deploys the Caddy vhost and the AdGuard answers.
6. VPN only: `just ansible-defguard-config --check`, then the same command without
   `--check`. This mirrors the new Kanidm groups and creates the rule. It
   must run after `ansible-kanidm`.

Then verify:
- `curl -skI https://<app>.opnsense.internal` returns a response.
- The CT answers at its static IP.
- A browser login through Kanidm works. Ask the user to test it.
- VPN only: ask the user to open the app from a connected Defguard client.

`just ansible-kanidm` re-encrypts `inventory/host_vars/kanidm/secrets.sops.yaml` with
the new client secret. Commit that file and any fixes to the same PR branch, then push
and tick off the checklist in the PR. Tell the user it's ready to merge. They do the
merge.

## 9. Clean up (after the user merges)

`git -C "$REPO" worktree remove "$WT"` and `git -C "$REPO" branch -d feat/<app>-lxc`.
If the user closes the PR without merging, ask before removing the worktree.

## Gotchas

- The role reads the client secret through `hostvars['kanidm']`, so the kanidm SOPS vars
  must load. Run `ansible-kanidm` before `ansible-<app>`. The kanidm host doesn't have to be in the play,
  because the vars plugin loads host_vars.
- Kanidm 1.12 enforces PKCE and signs ID tokens with ES256. Many apps need
  `pkce: false` and/or `legacy_crypto: true`.
- Kanidm's `groups` claim contains SPNs (`<group>@kanidm.opnsense.internal`), not bare names.
- Kanidm group members are reconciled from `vars/kanidm.yaml`, so imperative
  `kanidm group add-members` changes get reverted. `just/sso.just` only has read-only
  recipes, credential reset and `sso-rotate-secret`.
- Containers are unprivileged and use the `pct exec` connection with no SSH inside.
  Kernel NFS servers and some device access won't work.
- Never print `key.txt.secret` or decrypted SOPS output.
- Two parallel app PRs both edit the same vars files, so the second one to merge needs a
  rebase on `origin/main`. Resolve the conflicts by keeping both entries.
