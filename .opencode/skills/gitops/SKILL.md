---
name: gitops
description: "GitOps — ArgoCD + Kustomize. Use when working on: argocd, argo, gitops, kustomize, kustomization, application, applicationset, deploy, manifest, helmcharts, sync, sync wave, app of apps."
---

# GitOps — ArgoCD + Kustomize

> Trigger: argocd, argo, gitops, kustomize, kustomization, application, applicationset, deploy, manifest, helmcharts, sync, sync wave, app of apps
>
> `gitops/README.md` has the SOPS workflow, but its directory tree is partly outdated; trust the real tree under `gitops/` and `gitops/apps/`.

## Architecture

- **GitOps Engine**: ArgoCD — single source of truth for cluster state
- **Templating**: Kustomize. Helm charts are consumed through Kustomize `helmCharts:` (ArgoCD runs `kustomize --enable-helm`, see `gitops/bootstrap/argocd/values.yaml`).
- **Repository**: This repo (`homelab`) is the GitOps repo; ArgoCD watches `main`.
- **Cluster**: Talos Linux (see `talos-cluster` skill)
- **Registry**: charts come from `oci://zot.opnsense.internal/<upstream-registry>/<path>` (Zot pull-through cache, LXC 103); pod images are rewritten by Kyverno (`CLAUDE.md` pitfall #1a).

## Directory Convention

```
gitops/
├── bootstrap/
│   ├── root.yaml                # Root Application: path gitops/apps (applied once by hand)
│   ├── argocd/                  # ArgoCD self-management (values.yaml, OIDC, RBAC policies)
│   ├── dragonfly-operator/      # ArgoCD cache operator
│   └── dragonfly/               # ArgoCD cache CR
├── apps/                        # Application / ApplicationSet CRDs the root app syncs
│   ├── bootstrap.yaml           # ApplicationSet (list generator): dragonfly-operator, dragonfly, argocd-oidc, argocd-policies
│   ├── infrastructure.yaml      # ApplicationSet (git dirs): gitops/infrastructure/*/*
│   ├── platform.yaml            # ApplicationSet (git dirs): gitops/platform/*/*
│   ├── ai-infrastructure.yaml   # ApplicationSet (git dirs): gitops/ai-infrastructure/*/*
│   ├── argocd.yaml, cilium.yaml, istio.yaml, kyverno-policies.yaml   # standalone Applications
│   └── repositories.yaml        # ArgoCD repository Secrets (e.g. Spegel OCI chart repo)
├── infrastructure/
│   ├── cilium/  istio/  kyverno-policies/   # standalone Applications (own files in apps/)
│   ├── wave-0/<app>/            # cert-manager, cnpg, crossplane, externaldns, istio-ingress, kyverno,
│   │                            # metrics-server, piraeus, reloader, sops-secrets-operator, spegel
│   └── wave-1/<app>/            # cert-manager-istio-csr, crossplane-proxmox, crossview, hubble-ui
├── platform/
│   ├── wave-0/<app>/            # databases, victoria-metrics
│   └── wave-1/<app>/            # kiali, otel-collector, seaweedfs, teleport-kube-agent, tempo, victoria-logs
└── ai-infrastructure/wave-N/<app>/   # see gitops/ai-infrastructure/README.md
```

There are no `base/` + `overlays/prod/` trees. Each app is one flat directory, usually:
`kustomization.yaml` (a `helmCharts:` block) + `values.yaml` + extra manifests (`namespace.yaml`, `virtualservice.yaml`, ...).

### How apps are discovered
- A directory `gitops/<layer>/wave-N/<app>/` is picked up automatically by the layer's ApplicationSet. The Application name is the **directory name** and the sync wave is **N** (from the `wave-N` path segment). No Application file to write.
- `cilium`, `istio`, `kyverno-policies` and `argocd` are explicit Applications in `gitops/apps/` pointing at `gitops/infrastructure/cilium`, `gitops/infrastructure/istio`, `gitops/infrastructure/kyverno-policies` and `gitops/bootstrap/argocd`.
- To add a new app: create the directory in the right layer/wave and merge to `main`. Add to `gitops/apps/bootstrap.yaml` only for bootstrap-layer items.

## Kustomize Rules

1. **Every app directory MUST have a `kustomization.yaml`**.
2. Helm charts: use `helmCharts:` with an `oci://zot.opnsense.internal/...` repo, a pinned `version`, `releaseName`, `namespace` and `valuesFile: values.yaml` (see `gitops/infrastructure/cilium/kustomization.yaml`).
3. Pin chart versions; Renovate tracks them. Bump one minor at a time for Istio/Kubernetes-adjacent components.
4. **Never use `kubectl apply` directly** for anything ArgoCD manages — changes go through Git → sync. If an imperative step is unavoidable (e.g. a bootstrap Secret), call it out explicitly and put it in a `just` recipe.
5. Namespaces: declare a `namespace.yaml` with the three required labels (`app.kubernetes.io/{name,part-of,managed-by}`) when the app needs one. Core infra namespaces add `registry.homelab.internal/rewrite: disabled` and `argocd.argoproj.io/sync-options: Delete=false` (see `gitops/infrastructure/wave-0/kyverno/namespace.yaml`).
6. Put a header comment in each `kustomization.yaml` explaining versions, why, and known gaps (the ai-infrastructure apps do this).

## ArgoCD Behaviour (from the ApplicationSets)

- `project: default`, `repoURL: https://github.com/zmynxx/homelab.git`, `targetRevision: main`.
- `syncPolicy.automated`: `selfHeal: true`, **`prune: false`** for infrastructure/platform/ai-infrastructure and the root app (removing a manifest from Git does NOT delete the resource; delete it by hand with confirmation). The bootstrap ApplicationSet uses `prune: true`.
- `syncOptions`: `CreateNamespace=true`; infrastructure also `ServerSideApply=true`.
- Sync waves: `argocd` is `-1`; `cilium` and `istio` are `0`; ApplicationSet apps take their wave from the `wave-N` directory. Wave-0 infra comes up before wave-1 infra/platform.
- All Applications live in the `argocd` namespace; `resources-finalizer.argocd.argoproj.io` finalizer on each.
- Use `ignoreDifferences` for fields controllers mutate (see `gitops/apps/istio.yaml` webhooks, `gitops/apps/cilium.yaml` CA secrets).

## Secrets in GitOps

- Encrypted manifests are `*.sops.yaml` (SOPS + age). Kubernetes secrets are `SopsSecret` resources (`isindir.github.com/v1alpha3`) decrypted in-cluster by **sops-secrets-operator** (`gitops/infrastructure/wave-0/sops-secrets-operator/`); ArgoCD does not decrypt anything itself.
- `.sops.yaml` creation rules cover `gitops/.*secret.*\.yaml$` and `*.sops.yaml`; edit with `just sops-edit <file>`.
- Never commit a plaintext `kind: Secret`. See `homelab-conventions` for the full secrets rules.

## Hard Rules

- **No `kubectl apply`** for anything managed by ArgoCD. Git is the only interface.
- `main` is always deployable; ArgoCD syncs from it.
- New workloads in system namespaces need Kyverno exemptions (`CLAUDE.md` pitfall #1) or are silently blocked.
- All ArgoCD Applications live in the `argocd` namespace.
