# AGENTS.md — Guidelines for AI Agents

Rules every agent (opencode, Claude Code, or otherwise) must follow when working
in this repository. This file complements — does not replace — `CLAUDE.md` (deep
operational runbook) and the skills under `.opencode/skills/`.

## Read first

- `CLAUDE.md` — cluster details, bootstrap order, and hard-won pitfalls (Cilium,
  Istio Ambient, Kyverno, Piraeus/DRBD, Talos upgrades). Treat its "Critical
  Pitfalls" as binding.
- `.opencode/skills/` — load the matching skill before acting:
  `homelab-conventions`, `talos-cluster`, `gitops`, `pki-certificates`,
  `cks-security`, `infrastructure`, `lxc-app`.
- `memory/MEMORY.md` — index of the only in-repo memory store (`memory/`): prior
  context and decisions. Check before re-solving something. Session history
  lives in Engram (MCP), not in the repo; it is shared across machines through
  the in-cluster Engram Cloud hub (project `homelab`).
- The [Routing index](#routing-index) below — jump straight to the right docs.

## Repository layout (actual)

```
homelab/
├── docs/       # plans/ (dated design plans), agents/ (issue-tracker + domain-doc config)
├── gitops/     # ArgoCD source of truth (all cluster manifests)
│   ├── apps/             # Application / ApplicationSet CRDs (root app points here)
│   ├── bootstrap/        # root.yaml, ArgoCD self-management, Dragonfly
│   ├── infrastructure/   # cilium, istio, kyverno-policies, wave-0/, wave-1/ (cert-manager, piraeus, spegel, …)
│   ├── platform/         # wave-0/, wave-1/ (databases, victoria-*, tempo, kiali, seaweedfs, …)
│   └── ai-infrastructure/# wave-0..3 (gateway, vLLM, kagent, opencode)
├── infra/      # Everything outside the cluster manifests
│   ├── ansible/  # Proxmox/OPNsense/LXC automation (playbooks/, roles/, vars/, docs/)
│   ├── docs/     # architecture + setup docs
│   ├── talos/    # topf machine configs (all/, control-plane/, worker/, class/rk1/)
│   └── tinyca/   # step-ca on Raspberry Pi (root CA, YubiKey, SSH CA)
├── network/    # OPNsense, VLANs, AdGuard, Defguard runbooks + config backups
├── just/       # just recipes (talos, ansible, network, observability, ai)
├── memory/     # the only in-repo agent memory store (index: MEMORY.md)
└── logos/      # images
```

There is no legacy-config directory, no manifest tree under `infra/` (manifests
live in `gitops/`), and no Terraform.

## Hard rules

1. **Secrets — never commit plaintext.** Anything matching `*secret*`
   or containing keys/tokens/passwords stays out of Git. Only
   `*.sops.yaml` / `*.sops.bin` (SOPS + age encrypted) may be committed. The age
   key `key.txt.secret` is gitignored — never print, move, or commit it.
   Decrypt with `SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt <file>`.
2. **Destructive cluster ops require confirmation.** `talosctl`, `kubectl
   delete`, node reboots/upgrades, and anything touching LINSTOR/DRBD volumes or the NVMe must be
   proposed and confirmed before running — never run speculatively.
3. **Talos upgrades:** verify the talosctl client cert is valid
   (`talosctl config info`) BEFORE any upgrade, and never re-run an upgrade
   against a node already at target. See the Talos section in `CLAUDE.md`.
4. **GitOps is the source of truth.** `main` is always deployable; ArgoCD syncs
   from it. Prefer changing manifests over imperative `kubectl apply`; call out
   any manual/imperative step explicitly.
5. **Respect Kyverno.** New workloads in system namespaces need the exemptions
   documented in `CLAUDE.md` pitfall #1, or they are silently blocked.

## Routing index

Pitfall numbers refer to the "Critical Pitfalls" in `CLAUDE.md`.

| Topic | Read first | Skill |
|---|---|---|
| Talos / nodes / upgrades | `CLAUDE.md` (Talos Version Tracking, upgrade pitfalls), `infra/talos/README.md`, `infra/talos/topf.yaml`, `just/talos.just` | `talos-cluster` |
| Cilium | `CLAUDE.md` pitfalls #2, #3; `gitops/infrastructure/cilium/`; `infra/docs/CILIUM_ISTIO_AMBIENT_SETUP.md` | `talos-cluster` |
| Istio Ambient | `CLAUDE.md` pitfalls #3, #4, #5; `gitops/infrastructure/istio/`; `gitops/infrastructure/wave-0/istio-ingress/`; `gitops/infrastructure/wave-1/cert-manager-istio-csr/`; `memory/project_cilium_istio_pitfalls.md` | `talos-cluster` |
| Kyverno | `CLAUDE.md` pitfalls #1, #1a; `gitops/infrastructure/kyverno-policies/`; `gitops/infrastructure/wave-0/kyverno/` | `cks-security` |
| ArgoCD / GitOps | `gitops/README.md`; `gitops/apps/`; `gitops/bootstrap/`; `memory/project_argocd_dragonfly_longhorn.md` | `gitops` |
| Storage (Piraeus/LINSTOR) | `CLAUDE.md` pitfall #6; `gitops/infrastructure/wave-0/piraeus/`; `infra/talos/class/rk1/10-nvme-storage.yaml` | `talos-cluster` |
| PKI / step-ca / TinyCA | `infra/tinyca/README.md`; `infra/tinyca/REBUILD.md`; `docs/plans/2026-12-09-stepca-oidc-ssh-mtls.md`; `gitops/infrastructure/wave-0/cert-manager/` | `pki-certificates` |
| Identity / SSO (Keycloak, LLDAP) | `infra/ansible/README.md`; `infra/ansible/roles/keycloak/`; `infra/ansible/roles/lldap/`; `infra/ansible/vars/keycloak.yaml`; `infra/ansible/vars/identities.yaml` | `lxc-app` |
| OPNsense / firewall / VLANs | `network/README.md`; `infra/ansible/docs/opnsense-bootstrap.md`; `infra/ansible/vars/firewall.yaml`; `infra/ansible/vars/vlans.yaml` | `infrastructure` |
| AdGuard / DNS | `network/ADGUARD_SETUP.md`; `infra/ansible/roles/adguard/`; `infra/ansible/vars/adguard.yaml`; `infra/ansible/vars/unbound.yaml`; `gitops/infrastructure/wave-0/externaldns/` | `infrastructure` |
| VPN (Defguard) | `network/DEFGUARD_VPN.md`; `infra/ansible/roles/defguard/`; `infra/ansible/roles/defguard_edge/`; `infra/ansible/vars/defguard_config.yaml` | `infrastructure` |
| Ansible / LXC apps | `infra/ansible/README.md`; `infra/ansible/playbooks/lxc.yaml`; `infra/ansible/vars/lxc.yaml`; `just/ansible.just` | `lxc-app` |
| AI infrastructure | `gitops/ai-infrastructure/README.md`; `docs/plans/2026-12-27-team-ai-gateway.md`; `just/ai.just` | `gitops` |
| Agent memory (Engram) | `memory/MEMORY.md`; `gitops/ai-infrastructure/wave-2/engram/`; `gitops/ai-infrastructure/README.md` (Engram Cloud section); `just/ai.just` (`engram-*`) | `gitops` |
| Secrets / SOPS | `gitops/README.md` (Secrets Management: SOPS + age); `.sops.yaml`; `CLAUDE.md` (Secrets Management) | `homelab-conventions` |
| Observability | `gitops/platform/wave-0/victoria-metrics/`; `gitops/platform/wave-1/` (tempo, victoria-logs, otel-collector); `infra/ansible/roles/alloy/`; `just/observability.just` | `infrastructure` |
| Plans / design history | `docs/plans/`; `infra/docs/ARCHITECTURE.md` | `homelab-conventions` |

## Doc metadata

Runbook and reference docs (`network/*.md`, `infra/docs/*.md`, `infra/ansible/`,
`infra/talos/README.md`, `infra/tinyca/*.md`, `docs/plans/*.md`) start with YAML
front-matter:

```yaml
---
components: [lowercase, list]
status: current | historical | unverified
updated: YYYY-MM-DD
---
```

- `current` — referenced paths and components exist today.
- `historical` — about replaced tech or a one-off past state; do not follow as instructions.
- `unverified` — not yet checked against the repo; confirm before relying on it.
- For `docs/plans/`, `current` means the plan is still the design in force (it
  may be only partly implemented); `historical` means superseded or abandoned.
- `updated` — last git commit date of the file, not a review date.

Filter with grep, e.g. `grep -l "status: historical" -r network infra docs` or
`grep -l "components:.*opnsense" -r network infra docs`.

## Conventions

- YAML uses `.yaml` (never `.yml`), 2-space indent.
- Kubernetes: lowercase-kebab names matching the component directory; one
  namespace per app; required `app.kubernetes.io/{name,part-of,managed-by}`
  labels (`managed-by: argocd` for GitOps resources).
- Operational tasks belong in a `just/*.just` recipe, not ad-hoc scripts.
- Conventional commits (`feat:`, `fix:`, `chore:`, `docs:`, `refactor:`);
  feature branches `<type>/<short-desc>`; no force-push to `main`.

## Working style

- Prefer editing existing files over creating new ones; do not create docs unless
  asked.
- Verify state before acting (`kubectl get`, `talosctl ... version`) and report
  outcomes honestly — if a step was skipped or a check failed, say so.
- When a task matches a skill's trigger, load that skill first.
- After changing any opencode config, agents, or skills, remind the user to
  restart opencode for changes to take effect.
