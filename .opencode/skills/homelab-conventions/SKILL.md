---
name: homelab-conventions
description: "Homelab Repository Conventions. Use when working on: convention, standard, layout, structure, naming, secret, sops, pattern, best practice, repo, directory, justfile."
---

# Homelab Repository Conventions

> Trigger: convention, standard, layout, structure, naming, secret, sops, pattern, best practice, repo, directory, justfile
>
> `AGENTS.md` and `CLAUDE.md` in the repo root are authoritative. If this skill disagrees with them, they win.

## Repository Structure

```
homelab/
├── .justfile                  # Task runner entry point (imports just/*.just, plus sops-* recipes)
├── .sops.yaml                 # SOPS creation rules (age recipient per path pattern)
├── .gitignore                 # Secrets (*secret*, *.tfvars, ...) excluded; *.sops.* re-included
├── .opencode/skills/          # AI agent skills (this directory)
├── AGENTS.md / CLAUDE.md      # Agent rules + operational runbook
├── README.md / LICENSE
├── renovate.json              # Dependency update config
│
├── docs/                      # Cross-cutting docs
│   ├── plans/                 # Dated design plans (YYYY-MM-DD-<topic>.md)
│   └── agents/                # Agent-skill config (issue tracker, domain docs)
│
├── gitops/                    # Everything ArgoCD syncs (see the gitops skill)
│   ├── bootstrap/             # root.yaml app-of-apps, ArgoCD self-management, Dragonfly cache
│   ├── apps/                  # Application / ApplicationSet CRDs (root app points here)
│   ├── infrastructure/        # CNI, mesh, policies; cilium/ istio/ kyverno-policies/ + wave-N/<app>
│   ├── platform/              # Observability, databases; wave-N/<app>
│   └── ai-infrastructure/     # AI stack; wave-N/<app>
│
├── infra/                     # Everything outside the cluster
│   ├── ansible/               # Proxmox, LXC apps, OPNsense, Caddy, DNS, identity (see infrastructure skill)
│   ├── talos/                 # Talos machine configs managed with topf (see talos-cluster skill)
│   ├── tinyca/                # step-ca on a Raspberry Pi + YubiKey (see pki-certificates skill)
│   └── docs/                  # Architecture notes, Talos/Cilium/Istio setup guides
│
├── just/                      # just recipes: ansible, talos, network, observability, ai
├── network/                   # OPNsense/VLAN/switch runbooks and backups (+ legacy network/ansible)
├── memory/                    # Agent memory (feedback, notes)
└── logos/                     # Logo assets
```

Kubernetes manifests live under `gitops/`, not under `infra/`. Host-level and appliance configuration (Proxmox,
LXC, OPNsense, AdGuard, Caddy) is Ansible in `infra/ansible/`. There is no Terraform in this repo.

## Physical Topology

```
                    Internet
                       │
              ┌────────┴────────┐
              │  Protectli Vault │  OPNsense (firewall, Caddy, AdGuard, Unbound, dnsmasq DHCP)
              └────────┬────────┘
                       │ VLANs: 10 Management · 20 DMZ · 30 Internal (192.168.<vlan>.0/24)
        ┌──────────────┼───────────────┬──────────────┐
   ┌────┴────┐   ┌─────┴─────┐   ┌─────┴─────┐  ┌─────┴─────┐
   │TuringPi2│   │  Proxmox  │   │    RPi    │  │ UniFi     │
   │ RK1     │   │ pve: LXC  │   │  step-ca  │  │ switch    │
   │ workers │   │ + Talos   │   │ (TinyCA)  │  │           │
   │         │   │ CP VMs    │   │           │  │           │
   └─────────┘   └───────────┘   └───────────┘  └───────────┘
```

Details and IPs: `CLAUDE.md` (Cluster Details), `network/README.md`, `infra/tinyca/README.md`.

## Naming Conventions

### Directories
- **Kubernetes (`gitops/`)**: `<lowercase-kebab>` component name; `wave-N/` subdirs set the ArgoCD sync wave.
- **Ansible (`infra/ansible/`)**: roles are `snake_case` (`proxmox_lxc`, `oauth2_proxy`); `inventory/`, `vars/`, `roles/`, `playbooks/` at the top level.

### Files
- **YAML**: `.yaml` (never `.yml`). Applies to Ansible playbooks, vars and tasks too.
- **Ansible playbooks**: `kebab-case.yaml` (`defguard-edge.yaml`, `certs-trust.yaml`).
- **Ansible vars**: `infra/ansible/vars/<topic>.yaml` (desired state, e.g. `lxc.yaml`, `firewall.yaml`, `routes.yaml`).
- **Ansible role layout**: `tasks/main.yaml`, `defaults/main.yaml`, plus `templates/*.j2`, `handlers/main.yaml` as needed.
- **Secrets**: `*.sops.yaml` (see below).
- **just recipes**: `just/<area>.just`, imported from `.justfile`. Ansible recipes are named `ansible-<thing>`.

### Kubernetes Resources
- **Labels** (required on every resource):
  - `app.kubernetes.io/name` — component name
  - `app.kubernetes.io/part-of` — parent application/system
  - `app.kubernetes.io/managed-by` — `argocd` for GitOps-managed resources
- **Namespaces**: One per application/service. Infrastructure in dedicated namespaces (`istio-system`, `kyverno`, `piraeus-datastore`, ...).
- **Resource names**: lowercase kebab-case, matching the directory name.

## Secrets Handling

### What's Gitignored (`.gitignore`)
```
**/**/*.tfvars          # legacy pattern, kept as a safety net
**/**/*.pub             # Public keys
**/**/logs              # Log files
**/**/*secret*          # Anything with 'secret' in the name (key.txt.secret, ...)
!**/**/*.sops.*         # ...except SOPS-encrypted files
```
The legacy provisioning tree was removed from the repo; do not reintroduce it.

### Rules
1. **Never commit plaintext secrets** — no passwords, tokens, keys, or certificates in Git.
2. **SOPS-encrypted secrets** (`*.sops.yaml`, `*.sops.bin`) → safe to commit. Encrypted with an age post-quantum key (ML-KEM + X25519).
3. **Ansible secrets** → `secrets.sops.yaml` next to the vars they belong to: `inventory/group_vars/<group>/secrets.sops.yaml` or `inventory/host_vars/<host>/secrets.sops.yaml`. The `community.sops` vars plugin decrypts them at runtime (`SOPS_AGE_KEY_FILE`); the `just ansible-*` recipes set it for you.
4. **Kubernetes secrets** → SOPS-encrypted `*.sops.yaml` manifests under `gitops/` (decrypted in-cluster by `sops-secrets-operator`); never raw `kind: Secret` in Git.
5. **Certificates** → Private keys never in Git. Public certs (CA bundle) are acceptable.
6. If a file path contains `secret`, `credential`, `password`, `token`, or `key` — **do not commit it** unless it matches `*.sops.*`.

### SOPS + age

- **Config**: `.sops.yaml` at repo root — defines the age recipient for each path pattern (`*.env`, `*.sops.yaml`, `*.sops.bin`, `gitops/**/*secret*.yaml`).
- **Private key**: `key.txt.secret` at repo root (gitignored; never print, move or commit it). Standard location on each machine: `~/.config/sops/age/keys.txt`.
- **Encrypt**: `just sops-encrypt <file>` — in-place. Binary files: `just sops-encrypt-binary <src> <dst.sops.bin>`.
- **Decrypt**: `just sops-decrypt <file>` — to stdout. Or `SOPS_AGE_KEY_FILE=key.txt.secret sops --decrypt <file>`.
- **Edit**: `just sops-edit <file>` — decrypt → `$EDITOR` → re-encrypt on save.
- **Key rotation**: `sops updatekeys <file>` after updating the recipient in `.sops.yaml`.
- Full workflow: `gitops/README.md`.

## YAML Style Guide

- **Indentation**: 2 spaces (never tabs)
- **Quotes**: Use quotes only when needed (strings that look like numbers, booleans, or contain special chars)
- **Comments**: Inline comments for non-obvious values. Block comments above complex sections.
- **Multi-line strings**: Use `|` for literal blocks, `>` for folded. Prefer `|` for scripts and commands.
- **Empty lines**: One blank line between top-level sections. No trailing blank lines.

## Git Workflow

- **Main branch**: `main` — always deployable, ArgoCD syncs from here. No force push.
- **Feature branches**: `<type>/<short-description>` (e.g., `feat/add-grafana`, `fix/cilium-config`).
- **Commits**: Conventional commits — `feat:`, `fix:`, `chore:`, `docs:`, `refactor:`.
- **PRs**: Changes land on `main` through PRs (see recent history, e.g. `feat(scope): ... (#NNN)`). New LXC apps: open a PR and stop; the user decides when to apply and merge (see `lxc-app` skill).

## Versions

Do not hardcode versions in skills; they go stale. Source of truth:
- Talos / Kubernetes: `infra/talos/topf.yaml` (and `CLAUDE.md` "Talos Version Tracking")
- Helm chart versions: the `helmCharts` block in each component's `kustomization.yaml` under `gitops/`
- Ansible collections: `infra/ansible/requirements.yaml`
- Dependency bumps: `renovate.json`

When upgrading a component, change the version in the file that owns it, not in a doc.

## Adding New Components

**Kubernetes component**
1. Pick the layer: `gitops/infrastructure/wave-N/`, `gitops/platform/wave-N/`, or `gitops/ai-infrastructure/wave-N/`. The matching ApplicationSet discovers `wave-N/<app>` directories automatically.
2. Add a `kustomization.yaml` (usually a `helmCharts` block + `values.yaml`, plus any extra manifests).
3. Add Kyverno exemptions if the namespace is a system namespace (`CLAUDE.md` pitfall #1/#1a).
4. Add a `just` recipe in the matching `just/*.just` if it needs manual operational steps.
5. Document any new IP allocations, ports, or DNS entries.

**LXC / appliance service**: use the `lxc-app` skill. Declare the container in `infra/ansible/vars/lxc.yaml`, inventory, `vars/dhcp.yaml`, add a role + playbook + `just ansible-<app>` recipe.
