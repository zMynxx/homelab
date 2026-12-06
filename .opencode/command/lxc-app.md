---
description: Scaffold a new community-script LXC app (Ansible + Kanidm OIDC + Caddy route) in a worktree and open a PR to main
---

Load the `lxc-app` skill and follow it to add this app: $ARGUMENTS

1. Create or reuse the `feat/<app>-lxc` worktree from `origin/main` (skill step 0), and
   work only inside it.
2. Resolve the inputs (step 1). Verify the community script, read its install script, and
   check open `feat/*-lxc` branches for ctid/IP/MAC collisions. Use the question tool for
   anything you can't derive.
3. Write the repo changes (steps 2–6, including the Defguard destination and rule in 5a if
   VPN access is wanted), validate offline, commit, push, and open a PR to
   `main` (step 7). Reply with the PR URL and the apply plan, then stop.
4. Do not apply anything to live infrastructure (step 8) or merge until the user says so.
