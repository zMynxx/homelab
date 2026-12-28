---
name: Homelab GitOps
description: Rules for changing the homelab cluster. Use before editing manifests, secrets or Kyverno policies in the homelab repository.
---
The cluster is managed through GitOps: Argo CD syncs from `main`, so change manifests in Git and
open a pull request instead of applying anything with `kubectl`.

- Never commit plaintext secrets. Only `*.sops.yaml` / `*.sops.bin` (SOPS + age) may be committed.
- YAML uses `.yaml` (never `.yml`) and 2-space indent. Kubernetes resources carry the labels
  `app.kubernetes.io/name`, `app.kubernetes.io/part-of` and `app.kubernetes.io/managed-by: argocd`.
- One namespace per app; resource names are lowercase-kebab and match the component directory.
- Kyverno baseline policies are in Audit; new workloads in system namespaces need the documented
  exemptions or they are silently blocked.
- Manifests live under `gitops/` (`bootstrap`, `apps`, `infrastructure`, `platform`, `ai-infrastructure`);
  Talos machine config lives under `infra/talos/` and is applied with topf, not Argo CD.
- Conventional commits (`feat:`, `fix:`, `chore:`, `docs:`, `refactor:`), feature branches
  `<type>/<short-desc>`, never force-push `main`.
