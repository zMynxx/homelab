---
type: todo
components: [sso, oidc, caddy, tinyca, externaldns, adguard, zot, proxmox, kyverno]
status: current
date: 2026-12-16
---

> Note: Kanidm and Longhorn UI references are historical — Kanidm was replaced by Keycloak + LLDAP (PR #105); storage is now Piraeus/LINSTOR (see CLAUDE.md pitfall #6). Old `infra/k8s/...` paths now live under `gitops/`.

# Homelab TODO — Future Sessions

## SSO / OIDC
1. ~~Set logo for oauth2-proxy on Kanidm~~ ✓
2. Verify AdGuard OIDC works
3. Set up OIDC for the rest of the services (Longhorn UI, Cilium Hubble, Grafana UI, Istio UI, Zot UI, etc — everything with a UI)
4. Set homelab CA certs for OPNsense behind Caddy, and set up OIDC

## Caddy / PKI
5. Make sure Caddy is using our homelab's TinyCA certificate
6. Set client certificate validations on Caddy
7. Make sure we have each of Caddy's services/servers config in a separate file, tracked by git
8. Make sure we have the Caddyfile config (should be basic + import) tracked by git

## DNS / Networking
9. Finish setting up AdGuard provider for ExternalDNS
17. ~~Resolve the VLAN30 overlap between the dnsmasq DHCP range and the Cilium LB IPAM pool~~ Fixed in `fix/lb-pool-kanidm-cleanup`: pool is an explicit `start: .200 / stop: .215` block (the old `192.168.30.200/28` was not a network address), VLAN30 DHCP ends at .199.

## Resilience / Ops
10. Make sure we have all the crucial stuff in HA using DaemonSets / multiple pods
11. Ensure stability and usage
12. Make sure we can take it all apart and back to the same status with ease (scripts, justfiles, etc — everything well documented and re-usable)
13. Improve

## Proxmox / Storage
15. Explore Cockpit (CT 100) warnings: boot is `degraded` — `proc-fs-nfsd.mount` / `run-rpc_pipefs.mount` fail (kernel NFS can't run in an unprivileged LXC; decide: privileged CT, NFS from the pve host, or drop NFS). Before the 2026-12-04 upgrade smbd/polkit/udisks2 also hit start timeouts — confirm they stay gone. Bring CT 100's config (net, Samba shares, users, cockpit.conf) under Ansible.

## Registry
16. ~~Done 2026-12-08 (PRs #71–#84): Talos mirror, Kyverno rewrite/validation, Helm charts via zot.~~ Remaining: switch `require-zot-images` and the baseline validations to Deny once the reports are clean; Kyverno image signature verification against the official signatures zot now stores. Original item: Point the Talos registry mirrors at the Zot LXC (`http://192.168.30.63:5000`, `infra/talos/patches/all-nodes.yaml` → talhelper regen → apply to all 3 nodes), and add a Kyverno policy that rewrites workload image registries to Zot and validates images (allowed registries, no `:latest`, optional signature verification).

## Experimental
14. Test out OpenChoreo usage for homelab
