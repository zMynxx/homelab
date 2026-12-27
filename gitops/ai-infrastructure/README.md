# AI infrastructure

A CPU-only AI stack on the Turing Pi cluster (arm64 RK1 workers, no GPU): an OpenAI-compatible
gateway in front of a small local model, agent runtimes sandboxed with gVisor, and two ways to run
agents (opencode, kagent). Everything here is synced by the `ai-infrastructure` ApplicationSet
(`gitops/apps/ai-infrastructure.yaml`): one Argo CD Application per `wave-N/<app>` directory, the
app name is the directory name, the sync wave comes from `wave-N`. `prune: false`, `selfHeal: true`,
`CreateNamespace=true`.

Each app's `kustomization.yaml` header documents its details (versions, why, gaps); this file is
the map.

## Layout

```
ai-infrastructure/
├── wave-0/
│   ├── gvisor-runtimeclass/  # RuntimeClass gvisor (handler runsc, Talos gvisor extension on the RK1s)
│   └── gateway-api-crds/     # sole owner of Gateway API v1.6.1 (standard), Inference Extension v1.6.2,
│                             # llm-d-router v1.1.0 CRDs (ServerSideApply, Prune/Delete=false)
├── wave-1/
│   ├── agent-substrate/      # Agent Substrate v1.1.0 (ns ate-system) + CNPG substrate-postgres,
│   │                         # atenet-egress, WorkerPool agents (ns opencode-actors)
│   └── agentgateway/         # agentgateway v1.8.1 controller + Gateway ai-gateway (ClusterIP :80),
│                             # model-routing policy, admin UI service
├── wave-2/
│   ├── llm-sim/              # ns llm: 3x llm-d-inference-sim + llm-d EPP, model qwen2.5-0.5b-sim
│   ├── vllm-cpu/             # ns llm: vLLM CPU, Qwen2.5-0.5B-Instruct + llm-d EPP
│   └── kagent/               # kagent 1.1.1 on the existing Substrate + CNPG kagent-postgres
└── wave-3/
    └── opencode/             # opencode 2.6.7 server (StatefulSet, gVisor), config as ConfigMaps
```

Charts and images come through the Zot pull-through cache (`oci://zot.opnsense.internal/<upstream>/…`
for charts; Kyverno `zot-image-rewrite` rewrites pod images, Git keeps upstream references).
`cr.agentgateway.dev` was added as a Zot upstream for this stack.

## Request paths

```mermaid
flowchart LR
  laptop[Laptop LAN / phone VPN] -->|TLS| caddy[Caddy on OPNsense<br/>SSO for kagent / agentgateway]
  caddy --> ing[istio-ingress 192.168.30.201]
  ing --> oc[opencode<br/>gVisor]
  ing --> kui[kagent UI]
  ing --> agwadmin[agentgateway admin UI]
  oc --> gw[ai-gateway<br/>agentgateway-system]
  kui --> kctl[kagent-controller] -->|mTLS gRPC| api[ate-api-server]
  api --> actor[kagent agent actors<br/>gVisor, WorkerPool agents]
  actor -->|atenet-egress| gw
  gw -->|model = qwen2.5-0.5b-instruct| p1[InferencePool vllm-qwen] --> vllm[vLLM CPU]
  gw -->|model = qwen2.5-0.5b-sim| p2[InferencePool llm-sim] --> sim[3x simulator]
  p1 -. picks endpoint .-> epp1[EPP vllm-qwen-epp]
  p2 -. picks endpoint .-> epp2[EPP llm-sim-epp]
```

## Endpoints

| What | URL | Access |
|---|---|---|
| opencode web UI + API | `https://opencode.opnsense.internal` | LAN + VPN; Basic auth user `opencode`, password: `kubectl -n opencode get secret opencode-auth -o jsonpath='{.data.OPENCODE_PASSWORD}' \| base64 -d` |
| kagent UI | `https://kagent.opnsense.internal` | LAN + VPN; Keycloak SSO, groups `kagent-admins`, `kagent-users` |
| agentgateway admin UI (read-only) | `https://agentgateway.opnsense.internal` | LAN + VPN; Keycloak SSO, group `agentgateway-admins` |
| OpenAI-compatible LLM API | `http://ai-gateway.agentgateway-system.svc.cluster.local/v1` | in-cluster only, no auth |
| kagent A2A | `http://kagent-controller.kagent:8083/agents/<ns>/<agent>` | in-cluster only |

`agentgateway-users` exists but is reserved for future (authenticated) gateway API access.

> **Known gap — [#208](https://github.com/zMynxx/homelab/issues/208):** SSO is enforced only at
> Caddy. Clients that can reach the Istio ingress `192.168.30.201` directly (all of VLAN 30) can
> skip it with a `Host` header. Applies to every `sso: true` route, not just these.

## Components

### LLM gateway and models

- **ai-gateway** (agentgateway, own controller, GatewayClass `agentgateway`; Istio's Gateway API
  support is untouched). The `model-routing` AgentgatewayPolicy (PreRouting) copies the request
  body's `model` into `X-Gateway-Base-Model-Name`; each model's HTTPRoute matches that header, so
  all models share one `/v1` base URL. Unknown model or `GET /v1/models` → 404.
- **vllm-cpu**: `vllm/vllm-openai-cpu:v0.36.0-arm64`, `Qwen/Qwen2.5-0.5B-Instruct` served as
  `qwen2.5-0.5b-instruct`. `--dtype float32` (RK3588 has no bf16), `--max-model-len 32768`,
  1 GiB KV cache, `--enable-auto-tool-choice --tool-call-parser hermes` (required by coding
  agents), OpenMP threads pinned to the A76 cores. Weights and compile caches on a PVC. ~6 GiB
  RSS; ~7 s for 30 tokens.
- **llm-sim**: llm-d-inference-sim, model `qwen2.5-0.5b-sim` (4k context, no tool calling) — for
  routing experiments; the llm-d EPP routes by prefix-cache and load (verified: same-prefix
  prompts stick to one pod).
- Namespaces `llm` and `agentgateway-system` stay **out of Ambient** (istio/istio#62618:
  InferencePool ignores the EPP when the pool namespace is in Ambient).

### Agent Substrate

Upstream v1.1.0 in `ate-system`, installed from pinned upstream manifests with patches that mirror
`ate-setup` (see the app header for every omission and substitution). gVisor sandbox class,
snapshots to SeaweedFS S3 (`ate-snapshots`). atelet and worker pods run only on `turingpi-4`
(`node-role=heavy`).

- `atenet-egress` (envoy dataplane, no credential provider) gives actors network access; without
  it they have none.
- `--preview=PerTemplateSnapshotLocation,GoldenEgressPolicy` and the kagent controller in the
  authz bootstrap owners / router allowlist exist for kagent.
- WorkerPool `agents` (ns `opencode-actors`, 2 CPU / 4 GiB) is shared by kagent and the planned
  opencode-on-Substrate spike.
- One-time imperative bootstrap: `just substrate-bootstrap` (`just/ai.just`) creates the CA/JWT
  pools, the egress MITM CA and the API authentication config. Idempotent.

### kagent

kagent 1.1.1 reusing the Substrate above (no second install; kagent's fork has an identical API).
Agents are YAML (`Agent`, `AgentTemplate`, `ModelConfig`, `RemoteMCPServer`, … in
`api.kagent.dev/v1alpha3`); each runs as a Substrate actor that is suspended when idle.
ModelConfig `qwen-local` (and the chart's `default-model-config`) point at ai-gateway.
`hello-agent` is the smoke-test agent. Auth mode is `insecure`: kagent cannot tell users apart
(see #208 for the follow-up).

### opencode

opencode 2.6.7 `serve` as a StatefulSet under `runtimeClassName: gvisor`, non-root, read-only
root filesystem. State on PVCs (`/data`, `/workspace`). Configuration lives in Git:

- `wave-3/opencode/config/opencode.jsonc` → providers, default model, agents, commands, MCP servers
- `wave-3/opencode/config/skills/<id>.md` → skills

Merging a change restarts the pod (Reloader). The model `limit` in the config must match vLLM's
`--max-model-len`. A 0.5B model proves the plumbing; it is not a useful coding model.

## Operations

```sh
# Smoke test the LLM path from inside the cluster
kubectl -n llm run curl --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- \
  curl -s http://ai-gateway.agentgateway-system/v1/chat/completions -H 'content-type: application/json' \
  -d '{"model":"qwen2.5-0.5b-instruct","max_tokens":20,"messages":[{"role":"user","content":"hi"}]}'

# Talk to a kagent agent (A2A v1, insecure auth mode)
curl -s http://kagent-controller.kagent:8083/agents/kagent/hello-agent \
  -H 'content-type: application/json' -H 'A2A-Version: 1.0' -H 'X-User-Id: lior' \
  -d '{"jsonrpc":"2.0","id":"1","method":"SendMessage","params":{"message":{"messageId":"m1","role":"ROLE_USER","parts":[{"text":"hi"}]}}}'

# Router (EPP) decisions / gateway logs
kubectl -n llm logs deploy/vllm-qwen-epp -f
kubectl -n agentgateway-system logs deploy/ai-gateway -f
```

## Pitfalls hit while building this

- **New namespaces and Ambient:** the Kyverno `istio-ambient` mutation is CREATE-only and can win
  the race against the app's own `istio.io/dataplane-mode: none` label. Every namespace here is in
  the policy's exclusion list *and* labelled explicitly; if a fresh namespace still shows
  `ambient`, relabel it to match Git.
- **Istio VirtualService `timeout: 0s` is rejected** by the CRD. Omit `timeout` — routes have none
  by default — for SSE/WebSocket apps.
- **gVisor pods and `kubectl port-forward`:** returns nothing; test through the Service/ingress.
- **Zot cold pulls** of big images (vLLM ~1.4 GB) fail with `NotFound` a few times before Zot has
  synced; kubelet retries on its own.
- **A sync stuck retrying a bad revision** won't pick up a fix; terminate the operation
  (`status.operationState.phase: Terminating`) and refresh.
- **Chart defaults that don't fit an RK1:** the llm-d EPP chart requests 8 CPU / 8 GiB; every
  chart here is sized down in its `values.yaml`.
- **turingpi-4 is the busy node** (Substrate, atelet, workers, most controllers): CPU limits
  there are overcommitted; prefer other nodes for new workloads.

## Next steps

- opencode as a Substrate actor (idle snapshots): needs a template/actor reconciler, a suspend
  driver, an mTLS front proxy for browsers, and proof that Bun survives a gVisor memory snapshot.
- Cloud providers (Anthropic/OpenAI) on ai-gateway with SOPS-held keys and token rate limits.
- Authenticated gateway API access (`agentgateway-users`), real kagent auth, and #208.
