---
components: [cilium, istio, kyverno, cert-manager, talos, argocd]
status: current
updated: 2026-12-28
---
# Cilium + Istio Ambient on Talos

How the CNI and the mesh are configured today, in what order they come up, and what to check when
Ambient breaks. Versions and IPs: `CLAUDE.md` ("Cluster Details" is authoritative). Everything here is
declared in `gitops/`; the pitfalls are numbered as in `CLAUDE.md` ("Critical Pitfalls" #2–#5).

```
Talos (kube-proxy disabled, no Flannel)           infra/talos/control-plane/{10-controlplane,20-no-cni}.yaml
  └── Cilium (eBPF kube-proxy replacement, LB IPAM + L2)   gitops/infrastructure/cilium/
        └── Istio Ambient (istio-cni, ztunnel L4 mTLS)     gitops/infrastructure/istio/
              └── cert-manager-istio-csr (workload certs)  gitops/infrastructure/wave-1/cert-manager-istio-csr/
                    └── ClusterIssuer istio-ca (intermediate)  gitops/infrastructure/wave-0/cert-manager/istio-ca-issuer.yaml
                          └── Homelab Root CA (offline, YubiKey)  infra/tinyca/
```

Cilium owns service routing and L3/L4 policy. Istio Ambient owns mTLS and L7. They coexist without CNI
chaining.

## Bootstrap order

Cilium is the only part installed imperatively; ArgoCD adopts it afterwards.

1. **Talos**: `just talos-apply`, `just talos-bootstrap`, `just talos-kubeconfig` (see `infra/talos/README.md`).
   Nodes stay `NotReady` until a CNI exists.
2. **Cilium**: `just talos-cilium` (`just/talos.just`) runs `helm upgrade --install cilium` in `kube-system`
   with `gitops/infrastructure/cilium/values.yaml`. Bootstrap only: from here on the same chart and values
   are synced by the ArgoCD Application `cilium` (`gitops/apps/cilium.yaml`, `gitops/infrastructure/cilium/kustomization.yaml`).
3. **ArgoCD** (`gitops/bootstrap/argocd/`), then the root app-of-apps `gitops/bootstrap/root.yaml`
   (applied once; it points at `gitops/apps/`). There is no `just` recipe for this step.
4. ArgoCD syncs the rest by wave (`gitops/apps/infrastructure.yaml`, directory `gitops/infrastructure/wave-N/*`):
   - wave 0: `kyverno`, `cert-manager`, `istio-ingress`, `piraeus`, `spegel`, … plus the single Applications
     `cilium`, `istio` (`gitops/apps/istio.yaml`) and `kyverno-policies`
   - wave 1: `cert-manager-istio-csr`, `hubble-ui`, …
5. **By hand, not in Git** (the `istio-ca` ClusterIssuer is not Ready without them, see `istio-ca-issuer.yaml`):
   - TLS Secret `istio-ca` in `cert-manager` (the intermediate CA, signed by the Homelab Root CA)
   - Secret `istio-root-ca` in `cert-manager` (root PEM as `ca.pem`, mounted by istio-csr, see its `values.yaml`)

istiod and ztunnel point at istio-csr (`caAddress`), so a fresh `istio` app only turns Healthy once step 5 is
done and istio-csr (wave 1) is serving.

## Cilium (`gitops/infrastructure/cilium/values.yaml`)

| Setting | Value | Why |
|---|---|---|
| `kubeProxyReplacement` | `true` | Talos runs no kube-proxy (`KubeProxyConfig enabled: false`); pitfall #2 |
| `k8sServiceHost` / `k8sServicePort` | VIP `192.168.30.99` / `6443` | agents reach the API through the control-plane VIP (`infra/talos/control-plane/05-vip.yaml`) |
| `routingMode` / `autoDirectNodeRoutes` | `native` / `true` | no tunnel; all nodes share VLAN 30 |
| `ipv4NativeRoutingCIDR` | `10.244.0.0/16` | pod CIDR (`CLAUDE.md`) |
| `ipam.mode` | `kubernetes` | node pod CIDRs come from the Kubernetes controller manager |
| `bpf.masquerade` / `enableIPv4Masquerade` | `false` / `true` | BPF masquerade rewrites ztunnel's TPROXY mark and breaks Ambient health checks; iptables SNAT instead (pitfall #3) |
| `socketLB.hostNamespaceOnly` | `true` | socket-LB inside pods would bypass ztunnel |
| `cni.exclusive` | `false` | lets istio-cni install its own plugin next to Cilium |
| `l7Proxy` | `false` | Istio does L7; Cilium stays L3/L4 |
| `l2announcements.enabled` | `true` | ARP for LoadBalancer IPs |
| `securityContext.privileged`, `cgroup.autoMount.enabled: false`, `cgroup.hostRoot: /sys/fs/cgroup` | | Talos needs a privileged agent for BPF and manages cgroups itself |
| `hubble.relay`, `hubble.ui.enabled: false` | | Relay stays with the agents; the UI is its own app (`gitops/infrastructure/wave-1/hubble-ui/`) |

**LB IPAM + L2** (replaces any external load-balancer controller): `gitops/infrastructure/cilium/lb-ipam-pool.yaml`
defines `CiliumLoadBalancerIPPool homelab-pool` = `192.168.30.200`–`.215` and `CiliumL2AnnouncementPolicy homelab-l2`.
The DHCP range on VLAN 30 stops at `.199` (`infra/ansible/vars/dhcp.yaml`), so the pool cannot collide with leases.
Services pick an address with the `lbipam.cilium.io/ips` annotation, e.g. the ingress gateway gets
`192.168.30.201` (`gitops/infrastructure/wave-0/istio-ingress/values.yaml`).

The kernel modules and sysctls Cilium needs are in `infra/talos/all/10-all-nodes.yaml`.

## Istio Ambient (`gitops/infrastructure/istio/`)

Helm charts, not IstioOperator/`istioctl`. `kustomization.yaml` renders four charts from
`https://blob.istio.io/istio-release/charts` into `istio-system`, all pinned to the same version:
`base`, `istiod`, `cni` (release `istio-cni`) and `ztunnel`. Upgrade **one minor at a time**, bumping all four
together, then `kubectl -n istio-ingress rollout restart deploy/istio-ingressgateway`.

| File | Key settings |
|---|---|
| `values-istiod.yaml` | `profile: ambient`; `global.caAddress: cert-manager-istio-csr.cert-manager.svc:443`; `pilot.env.ENABLE_CA_SERVER: "false"` and `ISTIO_META_CERT_SIGNER: istio-ca` (istiod's built-in CA is off); `meshConfig.trustDomain: cluster.local`; `extensionProviders` `otel-tracing` and `oauth2-proxy` (ext-authz to LXC 102) |
| `values-ztunnel.yaml` | `profile: ambient`, same `caAddress` |
| `values-cni.yaml` | `profile: ambient` |
| `values-base.yaml` | `defaultRevision: ""` (istiod's own validator is used) |
| `telemetry.yaml` | mesh-wide `Telemetry` sampling 10% to `otel-tracing` (Envoy only; ztunnel emits no spans) |
| `namespace.yaml` | `istio-system`, opted out of the Zot image rewrite (`registry.homelab.internal/rewrite: disabled`) |

`gitops/apps/istio.yaml` ignores the webhook `failurePolicy` / `caBundle` fields istiod rewrites at runtime.

**Mesh enrollment**: the Kyverno `MutatingPolicy add-istio-ambient-label` (`gitops/infrastructure/kyverno-policies/istio-ambient.yaml`)
labels every **new** namespace `istio.io/dataplane-mode: ambient`, except an explicit exclusion list (system,
Piraeus, Kyverno, the AI gateway namespaces, …). Existing namespaces keep their enrolment. No
`PeerAuthentication` exists: mTLS between enrolled pods is used but not enforced
(`docs/plans/2026-12-09-stepca-oidc-ssh-mtls.md`, Phase 5).

**NetworkPolicies**: Cilium enforces pod-level policies against HBONE (port 15008) before ztunnel decrypts it, so
`allow-hbone-in-networkpolicies` (same directory) adds a 15008 ingress rule to every NetworkPolicy created in an
Ambient namespace.

**Ingress**: `gitops/infrastructure/wave-0/istio-ingress/` — gateway chart (2 replicas, LB IP `192.168.30.201`),
`Gateway main` for `*.opnsense.internal`, wildcard `Certificate istio-ingress-tls` issued by `ClusterIssuer istio-ca`.

## Certificates

`istio-csr` (`gitops/infrastructure/wave-1/cert-manager-istio-csr/values.yaml`) signs workload certs through
`ClusterIssuer istio-ca` (both `app.certmanager.issuer` and `app.runtimeConfiguration.issuer`), trusts the root
from Secret `istio-root-ca`, and accepts CSRs from `istio-system/ztunnel` (`caTrustedNodeAccounts`). The
`istio-ca` issuer is a CA issuer backed by the intermediate Secret (`istio-ca-issuer.yaml`); a second
`ClusterIssuer step-ca-issuer` (`step-issuer.yaml`) talks ACME to step-ca on the Raspberry Pi. PKI details:
`infra/tinyca/README.md`.

## Troubleshooting

Cross-check `CLAUDE.md` pitfalls #2–#5 and `memory/project_cilium_istio_pitfalls.md` (the five issues that broke
Ambient for 27 h).

**Cilium / nodes**
```bash
kubectl -n kube-system exec ds/cilium -- cilium-dbg status | grep KubeProxyReplacement   # Expected: True
```
Services unreachable on a fresh cluster → `kubeProxyReplacement` is not `true` (pitfall #2). Ambient health checks
failing → `bpf.masquerade` got switched on (pitfall #3).

**Pods missing, no events (ReplicaSet `DESIRED=1, CURRENT=0`)** — admission block, not scheduling. Kyverno 1.20
runs only CEL policies (`policies.kyverno.io/v1`); `gitops/infrastructure/kyverno-policies/baseline.yaml` is in
`Audit` today with system namespaces exempted via `namespaceSelector`. If a policy is ever switched to Deny, a
missing exemption blocks pods silently. See `CLAUDE.md` pitfall #1.

**`istiod` / istio-csr certificates**
- The `istiod` Certificate (created by istio-csr, `app.certmanager.issuer`) must reference `kind: ClusterIssuer`, never
  `Issuer`: a namespaced Issuer in `cert-manager` cannot sign for `istio-system` (pitfall #4). The chart default is
  `Issuer`; the values file overrides it.
  ```bash
  kubectl get certificate -n istio-system -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.issuerRef}{"\n"}{end}'
  kubectl get clusterissuer istio-ca   # READY must be True; needs Secret istio-ca in cert-manager
  ```
- Renewals failing with "Referenced Issuer not found" → same cause (`memory/project_argocd_dragonfly_longhorn.md`).
- istio-csr `0/1 Ready` with `watcher channel closed; will retry`: usually self-heals once cert-manager is healthy;
  otherwise `kubectl -n cert-manager rollout restart deploy/cert-manager-istio-csr`.

**ztunnel `tcp connect error` to `istiod:15012`** (pitfall #5) — not a network or Cilium problem. Chain:
`istiod-tls` Secret missing → istiod reads an empty optional mount → `could not decode pem` → istiod never starts
gRPC TLS on :15012.
```bash
kubectl -n istio-system logs deploy/istiod | grep -iE "pem|cert|tls|error"
kubectl -n istio-system get secret istiod-tls
kubectl -n cert-manager get pods            # controller/istio-csr running? if no pod: Kyverno admission
kubectl -n istio-system rollout restart deploy/istiod   # after the Secret exists
```

**HBONE `Connection refused` on 15008 for a pod ztunnel knows** — stale TPROXY rules after many restarts of that
pod; `kubectl rollout restart` its workload (`memory/project_argocd_dragonfly_longhorn.md`).

**`istio` app `Progressing` after a worker reboot** — dead `ContainerStatusUnknown` DaemonSet pods keep ztunnel at
5/6 ready; delete them (`CLAUDE.md`, "Upgrade pitfalls").

## Verification

```bash
kubectl -n kube-system exec ds/cilium -- cilium-dbg status | grep KubeProxyReplacement
kubectl get ciliumloadbalancerippool,ciliuml2announcementpolicy
kubectl get clusterissuer; kubectl get certificate -A
kubectl -n istio-system get pods        # istiod, istio-cni-node and ztunnel (one per worker) all Ready
kubectl -n argocd get applications cilium istio cert-manager-istio-csr
```

## Reference files

| Path | Purpose |
|---|---|
| `gitops/infrastructure/cilium/values.yaml`, `lb-ipam-pool.yaml`, `kustomization.yaml` | Cilium chart, LB IPAM pool, L2 policy |
| `gitops/infrastructure/istio/` | Istio Ambient charts + values, `Telemetry` |
| `gitops/infrastructure/wave-1/cert-manager-istio-csr/values.yaml` | istio-csr |
| `gitops/infrastructure/wave-0/cert-manager/` | cert-manager, `istio-ca` and `step-ca-issuer` ClusterIssuers |
| `gitops/infrastructure/wave-0/istio-ingress/` | ingress gateway, wildcard cert |
| `gitops/infrastructure/kyverno-policies/` | baseline (CEL), Ambient enrolment, HBONE NetworkPolicy patch, Zot rewrite |
| `gitops/apps/cilium.yaml`, `gitops/apps/istio.yaml`, `gitops/bootstrap/root.yaml` | ArgoCD wiring |
| `infra/talos/control-plane/10-controlplane.yaml`, `20-no-cni.yaml`, `all/10-all-nodes.yaml` | kube-proxy off, Flannel off, kernel modules |
| `just/talos.just` | `talos-cilium` (bootstrap-only Cilium install) |
