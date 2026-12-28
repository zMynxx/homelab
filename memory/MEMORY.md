# Memory Index

This is the only in-repo agent memory store (`memory/`); Engram holds session history, not repo notes, and is shared across machines through the in-cluster Engram Cloud hub (project `homelab`).
New notes need YAML front-matter (`type`, `components`, `status`, `date`) and a line in this index.

## Current

- **[START HERE — Handoff 2026-12-05](handoff-2026-12-05.md)** — *dated 2026-12-05, may be stale.* State then: OPNsense/Proxmox/LXC under Ansible, oauth2-proxy/zot in LXCs (Kanidm since replaced by Keycloak + LLDAP, #105), environment gotchas, PR flow, next steps (zot OIDC, backlog)
- [Cilium + Istio Ambient pitfalls](project_cilium_istio_pitfalls.md) — 5 non-obvious issues that silently broke Istio Ambient for 27h: Kyverno admission blocking cert-manager, istiod Certificate wrong issuer kind, bpf.masquerade breaking ztunnel health checks
- [ArgoCD, DragonflyDB, CNPG, Reloader, Cilium and Talos pitfalls](project_argocd_dragonfly_longhorn.md) — DragonflyDB as Redis, istiod cert renewal, CNPG large CRDs, Reloader Kyverno exclusion, stale HBONE rules, talosctl cert expiry, Cilium IP pool v2; argocd-self and Longhorn sections are historical
- [Ghost pod cascade + gateway 502 fix 2026-09-15](project_ghost_pod_cascade.md) — 212 ContainerStatusUnknown ghosts caused a node crash loop and a 502; also Kyverno ambient labeling of istio-ingress and DestinationRule + PASSTHROUGH double-TLS (Kanidm specifics are historical)
- [Always use Kubernetes FQDNs](feedback_fqdn.md) — Use full `<svc>.<ns>.svc.cluster.local` form everywhere, never bare short service names
- [Homelab TODO — Future Sessions](project_homelab_todo.md) — SSO/OIDC for all UIs, Caddy/TinyCA PKI, ExternalDNS AdGuard, HA, Cockpit CT 100, zot/Kyverno registry enforcement, OpenChoreo eval

## Historical

- [ExternalDNS AdGuard integration TODO](project_externaldns_todo.md) — ArgoCD app deployed (chart 1.22.0, webhook provider), 5 remaining steps; paths are pre-move `infra/k8s/` (now `gitops/`)
- [Longhorn NVMe fix 2026-09-14](project_longhorn_nvme_fix-2026-09-14.md) — disk-mount DaemonSet was wiping NVMe on every restart; Talos UserVolumeConfig now handles NVMe; Longhorn since replaced by Piraeus/LINSTOR
