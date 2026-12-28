---
name: cks-security
description: "CKS Security Stack — Cilium, Istio Ambient, Kyverno (Falco planned). Use when working on: cilium, cni, network policy, istio, service mesh, mtls, ingress, gateway, kyverno, policy, falco, runtime, security, cks, ebpf, sidecar, envoy."
---

# CKS Security Stack — Cilium, Istio Ambient, Kyverno (Falco planned)

> Trigger: cilium, cni, network policy, istio, service mesh, mtls, ingress, gateway, kyverno, policy, falco, runtime, security, cks, ebpf, sidecar, envoy

## Stack Overview

This cluster runs a CKS-aligned security stack. Every component has a specific role — no overlap.

| Component | Role | Layer |
|-----------|------|-------|
| **Cilium** | CNI + NetworkPolicy + L3/L4 enforcement | Network |
| **Istio (Ambient)** | mTLS via ztunnel + Ingress Gateway + L7 policies | Service Mesh |
| **Kyverno** | Admission controller + policy enforcement | Admission |
| **Falco** | Runtime threat detection + audit logging — **planned, not deployed** (nothing under `gitops/`) | Runtime |
| **cert-manager** | Certificate lifecycle automation | PKI |

## Cilium (CNI)

- **Role**: Pod networking, NetworkPolicy enforcement, eBPF dataplane.
- **Replaces**: kube-proxy (Cilium runs in kube-proxy replacement mode on Talos).
- **Talos integration**: Talos ships without a CNI (`cluster.proxy.disabled`, no Flannel). Cilium is bootstrapped once with `just talos-cilium`, then managed by ArgoCD from `gitops/infrastructure/cilium/`. The `talos-cilium` recipe still reads a values file from a removed directory; the real values are `gitops/infrastructure/cilium/values.yaml` (check the recipe before running it).
- **Load balancing**: Cilium LB IPAM + L2 announcements (`gitops/infrastructure/cilium/lb-ipam-pool.yaml`); there is no MetalLB.
- **Critical settings**: `kubeProxyReplacement: true` and `bpf.masquerade: false` (needed for Istio Ambient). See `CLAUDE.md` pitfalls #2 and #3.
- **Key config**: Enable Hubble for observability. Use CiliumNetworkPolicy (not just vanilla NetworkPolicy) for L7 filtering.

### Rules
- **Default deny** NetworkPolicy in every namespace. Explicit allow only.
- Use `CiliumNetworkPolicy` for advanced L7 rules; vanilla `NetworkPolicy` for basic L3/L4.
- Never disable eBPF — it's the dataplane.
- Hubble UI runs standalone (`gitops/infrastructure/wave-1/hubble-ui/`) and is exposed only internally behind the Istio ingress gateway.

## Istio (Service Mesh)

- **Role**: mTLS between all services, ingress gateway, L7 traffic management.
- **Mode**: **Ambient** (ztunnel + istio-cni, no sidecars). Installed as Helm charts by `gitops/infrastructure/istio/`.
- **Ingress**: `gitops/infrastructure/wave-0/istio-ingress/` (`Gateway` + `VirtualService`s per app); the LoadBalancer IP comes from Cilium LB IPAM.
- **Enrollment**: the Kyverno MutatingPolicy `add-istio-ambient-label` (`gitops/infrastructure/kyverno-policies/istio-ambient.yaml`) labels new namespaces on CREATE, with an exclusion list. Opt a namespace out with `istio.io/dataplane-mode: none`.
- **Certificates**: istio-csr signs through the `istio-ca` ClusterIssuer, chained to the TinyCA root (see `pki-certificates` skill).

### Rules
- Workload namespaces are enrolled via `istio.io/dataplane-mode: ambient` (applied by the Kyverno policy); there is no `istio-injection` label in Ambient mode.
- Prefer `AuthorizationPolicy` per service over wide-open service-to-service access (examples: `gitops/bootstrap/argocd/policies/`, `gitops/infrastructure/wave-0/istio-ingress/authorization-policy.yaml`). NetworkPolicies must allow HBONE (see `allow-hbone-in-networkpolicies.yaml`).
- Gateway definitions go in `gitops/infrastructure/wave-0/istio-ingress/` — not alongside app manifests.
- After bumping Istio, `kubectl -n istio-ingress rollout restart deploy/istio-ingressgateway` (`CLAUDE.md`).
- Use `DestinationRule` for circuit breaking and connection pool settings.

### Gateway API (preferred over Istio VirtualService for new work)
```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata:
  name: homelab-gateway
  namespace: istio-system
spec:
  gatewayClassName: istio
  listeners:
    - name: https
      port: 443
      protocol: HTTPS
      tls:
        mode: Terminate
        certificateRefs:
          - name: wildcard-tls
```

## Kyverno (Policy Engine)

- **Role**: Kubernetes admission controller — validate and mutate resources.
- **Version quirk**: Kyverno 1.20 only runs CEL policies (`policies.kyverno.io/v1` `ValidatingPolicy` / `MutatingPolicy`). Legacy `kyverno.io/v1` `ClusterPolicy` is silently not enforced. Read `CLAUDE.md` pitfall #1 before writing a policy.
- **Replaces**: OPA/Gatekeeper (Kyverno is more Kubernetes-native).

### Current Policies (`gitops/infrastructure/kyverno-policies/`)
- `baseline.yaml`: `require-non-root`, `disallow-privileged`, `disallow-latest-tag`, `require-resource-limits`, `disallow-nodeport`, ... (Audit; system namespaces exempted via `namespaceSelector`)
- `istio-ambient.yaml`: auto-enrol new namespaces in the Ambient mesh
- `zot-image-rewrite.yaml` / `require-zot-images.yaml`: pull images through Zot (`CLAUDE.md` pitfall #1a)
- `allow-hbone-in-networkpolicies.yaml`

Ideal baseline, not all enforced yet: no privileged containers, resource limits, no `:latest`, non-root, no host namespaces, no NodePort, trusted registries only.

### Rules
- Policies go in `gitops/infrastructure/kyverno-policies/` (one Argo CD Application, `kyverno-policies`); the Kyverno install itself is `gitops/infrastructure/wave-0/kyverno/`.
- Use CEL `ValidatingPolicy` / `MutatingPolicy` (`policies.kyverno.io/v1`), not `ClusterPolicy`.
- New policies start in Audit; exempt system namespaces via `namespaceSelector`. Under Deny, missing exemptions block pod creation silently.
- Test with the Kyverno CLI (`kyverno apply … --values-file`) and `kubectl apply --dry-run=server -k`.

## Falco (Runtime Security) — planned, not deployed

Nothing for Falco exists under `gitops/` today. The notes below are the intended design; create it as a new app under
`gitops/infrastructure/wave-N/falco/` when it is built.

- **Role**: Detect anomalous behavior at runtime — shell in containers, unexpected network connections, file access violations.
- **Dataplane**: eBPF driver (NOT kernel module — Talos doesn't support kernel modules).
- **Output**: Forward alerts to stdout → collected by the logging stack (VictoriaLogs via the OpenTelemetry collector).

### Rules
- Custom Falco rules go with the Falco app directory (`gitops/infrastructure/wave-N/falco/`).
- Never disable default rules — only add custom ones or tune sensitivity.
- Falco must run as a DaemonSet with host PID namespace access.
- Alert on: shell spawned in container, unexpected outbound connections, sensitive file reads (`/etc/shadow`, `/etc/kubernetes/pki/*`).
- Integration: Falco alerts should reach VictoriaMetrics/VictoriaLogs alerting (the cluster has no Prometheus/Loki).

## Cross-Cutting Concerns

- **Defense in depth**: Cilium (network) → Istio Ambient (service) → Kyverno (admission) → Falco (runtime, planned).
- **Pod Security**: Talos configures the PodSecurity admission plugin (`infra/talos/control-plane/10-controlplane.yaml`: enforce `baseline`, audit/warn `restricted`) in addition to the Kyverno baseline policies.
- **Secrets**: Never mount ServiceAccount tokens automatically. Set `automountServiceAccountToken: false` by default (enforced by Kyverno).
