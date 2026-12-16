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
17. Resolve the VLAN30 overlap between the dnsmasq DHCP range (`infra/ansible/vars/dhcp.yaml`, .130–.200) and the Cilium LB IPAM pool `homelab-pool` 192.168.30.200/28 (`gitops/infrastructure/cilium/lb-ipam-pool.yaml`, .200–.215): .200 can be leased and announced at once. Worse, 192.168.30.200/28 is not a network address: the /28 that contains .200 is 192.168.30.192/28 (.192–.207), so if Cilium normalises it the overlap is .192–.200 (NetBox rejected the CIDR as written and records .192/28). Live (2026-12-16): no PoolConflict, IPsTotal 16, IPsUsed 2 (.201, .202): that doesn't tell which /28 Cilium uses, so make it explicit. Fix the pool CIDR (e.g. `start/stop` blocks or an aligned CIDR) and/or end the DHCP range below the pool, then re-run `just ansible-dhcp` and `just ansible-netbox-sync` (update `vars/netbox.yaml` netbox_sync_prefixes).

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
