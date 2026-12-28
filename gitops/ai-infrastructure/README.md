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
│   ├── agentgateway/         # agentgateway v1.8.1 controller + Gateway ai-gateway (ClusterIP :80),
│   │                         # model-routing + llm-access + observability policies, API-key ConfigMap,
│   │                         # cloud backends, ai.opnsense.internal ingress, admin UI service
│   └── ai-ratelimit/         # envoyproxy/ratelimit + Dragonfly (same ns agentgateway-system): the
│                             # global rate-limit service behind the per-user daily token budgets
├── wave-2/
│   ├── llm-sim/              # ns llm: 3x llm-d-inference-sim + llm-d EPP, model qwen2.5-0.5b-sim
│   ├── vllm-cpu/             # ns llm: vLLM CPU, Qwen2.5-0.5B-Instruct + llm-d EPP
│   ├── kagent/               # kagent 1.1.1 on the existing Substrate + CNPG kagent-postgres
│   └── engram/               # Engram Cloud 3.9.0 (ns engram): shared agent-memory sync hub + CNPG engram-pg
└── wave-3/
    └── opencode/             # opencode 2.6.7 server (StatefulSet, gVisor), config as ConfigMaps
```

Charts and images come through the Zot pull-through cache (`oci://zot.opnsense.internal/<upstream>/…`
for charts; Kyverno `zot-image-rewrite` rewrites pod images, Git keeps upstream references).
`cr.agentgateway.dev` was added as a Zot upstream for this stack.

## Request paths

```mermaid
flowchart LR
  laptop[Laptop LAN / phone VPN] -->|TLS| caddy[Caddy on OPNsense<br/>SSO for kagent / agentgateway admin]
  caddy --> ing[istio-ingress 192.168.30.201]
  ing -->|ai.opnsense.internal/v1<br/>Bearer key| gw
  ing -->|ai.opnsense.internal/mcp<br/>Keycloak JWT, listener mcp| gw
  ing --> oc[opencode<br/>gVisor]
  ing --> kui[kagent UI]
  ing --> agwadmin[agentgateway admin UI]
  oc -->|svc-opencode key| gw[ai-gateway<br/>agentgateway-system]
  kui --> kctl[kagent-controller] -->|mTLS gRPC| api[ate-api-server]
  gw -->|MCP: kagent-mcp, X-User-Id from the token| kctl
  api --> actor[kagent agent actors<br/>gVisor, WorkerPool agents]
  actor -->|atenet-egress, svc-kagent key| gw
  gw -->|model = claude-* / gpt-5.5<br/>group agentgateway-cloud| cloud[Anthropic / OpenAI]
  gw -->|model = qwen2.5-0.5b-instruct| b1[AgentgatewayBackend vllm-qwen] --> p1[InferencePool vllm-qwen] --> vllm[vLLM CPU]
  gw -->|model = qwen2.5-0.5b-sim| b2[AgentgatewayBackend llm-sim] --> p2[InferencePool llm-sim] --> sim[3x simulator]
  p1 -. picks endpoint .-> epp1[EPP vllm-qwen-epp]
  p2 -. picks endpoint .-> epp2[EPP llm-sim-epp]
```

## Endpoints

| What | URL | Access |
|---|---|---|
| opencode web UI + API | `https://opencode.opnsense.internal` | LAN + VPN; Basic auth user `opencode`, password: `kubectl -n opencode get secret opencode-auth -o jsonpath='{.data.OPENCODE_PASSWORD}' \| base64 -d` |
| kagent UI | `https://kagent.opnsense.internal` | LAN + VPN; Keycloak SSO, groups `kagent-admins`, `kagent-users` |
| agentgateway admin UI (read-only) | `https://agentgateway.opnsense.internal` | LAN + VPN; Keycloak SSO, group `agentgateway-admins` |
| Engram Cloud (agent-memory sync hub) | `https://engram.opnsense.internal` | LAN + VPN; bearer token (managed per-user token), no SSO; see [Engram Cloud](#engram-cloud-shared-agent-memory) |
| Model API (OpenAI-compatible; local + cloud models) | `https://ai.opnsense.internal/v1` | LAN + VPN; `Authorization: Bearer <personal key>` (see [Onboarding a developer](#onboarding-a-developer)), no SSO |
| Model API, in-cluster | `http://ai-gateway.agentgateway-system.svc.cluster.local/v1` | in-cluster; service key required (opencode: `svc-opencode`, kagent: `svc-kagent`) |
| MCP (kagent's agents as tools) | `https://ai.opnsense.internal/mcp` | LAN + VPN; Keycloak OAuth (client `agw-mcp-opencode`), groups `agentgateway-users` / `agentgateway-admins`, see [MCP front door](#mcp-front-door) |
| kagent A2A | `http://kagent-controller.kagent:8083/agents/<ns>/<agent>` | only from the kagent UI, Substrate's egress gateway and the ai-gateway (NetworkPolicy); from a laptop/debug shell: `kubectl -n kagent port-forward svc/kagent-controller 8083` |

Model access is by group, carried in the API key's metadata (not by Keycloak): `agentgateway-users`
= local models, `agentgateway-cloud` = also the cloud models. Both also get the Defguard VPN rule `ai`.
`agentgateway-admins` = admin UI.

> **Known gap — [#208](https://github.com/zMynxx/homelab/issues/208):** SSO is enforced only at
> Caddy. Clients that can reach the Istio ingress `192.168.30.201` directly (all of VLAN 30) can
> skip it with a `Host` header. Applies to every `sso: true` route, not just these.

## Components

### LLM gateway and models

- **ai-gateway** (agentgateway, own controller, GatewayClass `agentgateway`; Istio's Gateway API
  support is untouched). The `model-routing` AgentgatewayPolicy (PreRouting) copies the request
  body's `model` into `X-Gateway-Base-Model-Name`; each model's HTTPRoute matches that header, so
  all models share one `/v1` base URL. Unknown model → 404; `GET /v1/models` is answered by the
  gateway itself with a static list of all five models (not filtered by group).
- **llm-access** (second AgentgatewayPolicy on the Gateway, PostRouting phase): every request needs a
  per-user API key (`apiKeyAuthentication`, sha256 hashes in the ConfigMap `llm-api-keys`, 401
  otherwise); a `Require` rule on `X-Gateway-Base-Model-Name` + the key's groups (403); rate limits
  per `apiKey.user_id`: a local request limit (60/min local models, 20/min cloud models; 429) plus a
  global daily token budget (see [Usage and budgets](#usage-and-budgets)). The header
  is the one `model-routing` writes before routing, so a client can't reach a backend its group
  doesn't cover. `model-routing` (PreRouting), `llm-access` (PostRouting) and
  `ai-gateway-observability` (`frontend`: metric labels, access log fields) set disjoint fields and
  don't overwrite each other.
- **Cloud models** (`llm-cloud.yaml`): AgentgatewayBackends `anthropic` (`claude-sonnet-5-5`,
  `claude-haiku-5-5`) and `openai` (`gpt-5.5`), routed on the same header; `/v1/chat/completions`
  only (agentgateway translates it to Anthropic's Messages API). Provider keys are SopsSecrets
  `anthropic-api-key` / `openai-api-key` (key `Authorization`); API keys of the providers' platforms
  only, never a personal subscription.
- **Local pools are LLM-aware**: each pool (`llm-sim`, `vllm-qwen`) is fronted by an
  AgentgatewayBackend of the same name in ns `llm` (`wave-2/*/backend.yaml`, provider `custom`,
  `backendRef` → the InferencePool) and its HTTPRoute points at that backend, not at the pool. The
  proxy parses `/v1/chat/completions` (token metrics, `llm.*`, the local token budget) and the llm-d
  EPP still picks the pod. Other `/v1/*` paths pass through unmetered.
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

- `atenet-egress` (envoy dataplane) gives actors network access; without it they have none. Its
  bundled Kubernetes Secrets credential provider (`k8s-credential-provider`, off `turingpi-4`) lets
  egress rules inject a Secret value as a header (`ate-secret://k8s.io/...`, how kagent agents
  authenticate to the LLM gateway). Default-deny: only atespace `kagent` may resolve Secrets, in
  namespace `kagent`, labelled `ate.dev/credential-injection=true`
  (`k8s-credential-provider-namespace-policy.yaml`).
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
ModelConfig `qwen-local` (and the chart's `default-model-config`) point at ai-gateway with the service
key `svc-kagent` (SopsSecret `kagent-llm-key`).
`hello-agent` is the smoke-test agent. Auth mode is `insecure`: kagent cannot tell users apart
(see #208 for the follow-up) and trusts `?user_id=` / `X-User-Id`, so `wave-2/kagent/controller-networkpolicy.yaml`
admits only the UI, Substrate's egress gateway (agents) and the ai-gateway (MCP) to the controller.

### opencode

opencode 2.6.7 `serve` as a StatefulSet under `runtimeClassName: gvisor`, non-root, read-only
root filesystem. State on PVCs (`/data`, `/workspace`). Configuration lives in Git:

- `wave-3/opencode/config/opencode.jsonc` → providers (gateway key `svc-opencode` via
  `{env:OPENCODE_LLM_API_KEY}`, local models only), default model, agents, commands, MCP servers
- `wave-3/opencode/config/skills/<id>.md` → skills

Merging a change restarts the pod (Reloader). The model `limit` in the config must match vLLM's
`--max-model-len`. A 0.5B model proves the plumbing; it is not a useful coding model.

## Engram Cloud (shared agent memory)

[Engram](https://github.com/Gentleman-Programming/engram) is the agent-memory tool: each machine
keeps a local store (SQLite) that agents read and write through its MCP server. Engram Cloud
3.9.0 is the hub that replicates those local stores through Postgres, so what an agent learns on
one laptop shows up on the others. The local stores stay the source of truth for their machine; the
hub is a replica and rendezvous point, not a replacement. Only project `homelab` is allowed
(`ENGRAM_CLOUD_ALLOWED_PROJECTS`, an explicit allowlist).

It lives in `wave-2/engram/` (ns `engram`): Deployment `engram-cloud` (1 replica, Recreate, non-root,
read-only root FS), CNPG `engram-pg` (PostgreSQL 16, 2Gi), SopsSecret `engram-cloud` (sync token,
JWT secret, token pepper), VirtualService `engram.opnsense.internal` and a NetworkPolicy that admits
only the Istio ingress gateway. Design notes are in that `kustomization.yaml` header.

**What is exposed:** the hub stores the full text of every synced memory and prompt, and its dashboard
shows them. So the Caddy route is `vpn: true` only (LAN + Defguard), without SSO (the clients are
CLI/MCP processes with a bearer token), and access is per-user managed tokens. TLS ends at Caddy:
the server speaks plain HTTP and the engram clients refuse to send the token over HTTP.

**First-time setup:**

1. Merge the PR. Argo CD creates the `engram` app (CNPG, then the Deployment); check
   `kubectl -n engram get cluster,pods`.
2. Apply the Caddy route + DNS: Semaphore does it from `main` on its own; to do it by hand,
   `just ansible-routes` (`infra/ansible/vars/routes.yaml`, entry `engram`).
3. Create the first admin and its token (printed once):
   `just engram-bootstrap-admin lior` (`just/ai.just`; runs `engram cloud bootstrap admin` in the pod).
4. Put the token into the macOS keychain: `security add-generic-password -s engram-cloud -a "$USER" -w`
   (prompts for it).
5. Enroll the laptop: `just engram-enroll` (writes `~/.engram/cloud.json`, checks status, enrolls
   `homelab`, pushes and pulls once). Later syncs: `just engram-sync`.

Go on macOS ignores `SSL_CERT_FILE`: the Caddy local root CA must be in the System keychain. It
already is if the other `*.opnsense.internal` sites open without a warning.

**Optional autosync:** set `ENGRAM_CLOUD_AUTOSYNC=1`, `ENGRAM_CLOUD_SERVER=https://engram.opnsense.internal`
and `ENGRAM_CLOUD_TOKEN` (from the keychain) in the environment of the local `engram serve` /
`engram mcp` process, so it syncs in the background instead of on `just engram-sync`.

**Operations:** a lost token is re-issued with
`kubectl -n engram exec deploy/engram-cloud -- engram cloud bootstrap recover-token --name lior-laptop --revoke-existing`.
Rotating a value in `engram-cloud.sops.yaml` restarts the pod (Reloader); rotate the pepper only
together with re-issuing the managed tokens. The pod answers 503 on every path while it migrates at
startup; `GET /health` is 200 once ready.

**Planned follow-up:** an in-cluster Engram replica for kagent agents that syncs with this hub.

## Onboarding a developer

Everyone keeps their own harness; the platform gives them one model endpoint,
`https://ai.opnsense.internal/v1` (OpenAI-compatible, LAN or Defguard VPN), authenticated by a
personal API key.

1. **Identity.** Add the person to `infra/ansible/vars/identities.yaml` (`agentgateway-users`,
   plus `agentgateway-cloud` if they may use the cloud models) so they get the VPN rule `ai` and
   an LLDAP username. The same group lets them log in to the [MCP front door](#mcp-front-door).
2. **Key.** On a machine with the repo: `just ai-key-create <lldap-username> agentgateway-users[,agentgateway-cloud]`.
   It writes the raw key once to a `0600` file under `$TMPDIR/ai-keys/` (only the path is printed) and
   adds the hash to `wave-1/agentgateway/llm-api-keys.yaml`. Commit and merge that file (the
   gateway reloads it without a restart), hand the key over through a password manager, delete the
   file. Revoke or rotate with `just ai-key-revoke <user>` / `ai-key-create` again.
3. **Laptop.** Export the key and add a provider to the opencode config (`~/.config/opencode/opencode.jsonc`
   or a project's `opencode.jsonc`):

   ```sh
   export AGW_API_KEY=agw_...   # your personal key
   ```

   ```jsonc
   {
     "providers": {
       "homelab": {
         "name": "Homelab AI gateway",
         "package": "@opencode/ai/providers/openai-compatible",
         "settings": {
           "baseURL": "https://ai.opnsense.internal/v1",
           "apiKey": "{env:AGW_API_KEY}"
         },
         "models": {
           "qwen2.5-0.5b-instruct": { "name": "Qwen2.5 0.5B (local)", "limit": { "context": 32768, "output": 4096 } },
           // cloud models: only with group agentgateway-cloud, otherwise 403
           "claude-sonnet-5-5": { "name": "Claude Sonnet 5.5" },
           "claude-haiku-5-5": { "name": "Claude Haiku 5.5" },
           "gpt-5.5": { "name": "GPT-5.5" }
         }
       }
     }
   }
   ```

   Any other OpenAI-compatible harness works the same way: base URL `https://ai.opnsense.internal/v1`,
   key as bearer token, model name as listed by `GET /v1/models`. The `limit` of a local model must
   match its server (see opencode above). Anthropic `/v1/messages` (Claude Code) and OpenAI
   `/v1/responses` (Codex) are not routed yet.
4. **Limits.** 60 requests/min on local models and 20/min on cloud models per user (HTTP 429 with
   `Retry-After`), and a budget of 200,000 cloud-model tokens per day (UTC; also 429 once used up; the
   request that crosses it still completes); a request to a model outside your groups gets 403, a
   missing or revoked key 401.

## MCP front door

`https://ai.opnsense.internal/mcp` is kagent's own MCP server (Streamable HTTP) behind the ai-gateway:
`kagent_list_agents`, `kagent_invoke_agent`, sessions, tasks and checkpoints, so any harness that
speaks MCP can delegate to the team's agents. Tool names carry the target prefix (`kagent_`).

- **Authentication:** Keycloak OAuth. The gateway is the resource server (`wave-1/agentgateway/mcp.yaml`):
  no token gets `401` with `WWW-Authenticate: Bearer resource_metadata="https://ai.opnsense.internal/.well-known/oauth-protected-resource/mcp"`;
  that document names Keycloak (realm `homelab`) as the authorization server, so clients log in at
  Keycloak directly and send the access token (audience `agw-mcp`). The LLM API keys do **not** work
  here, and Keycloak tokens do not work on `/v1`: the two live on separate Gateway listeners (`http`
  80 / `mcp` 8080; `mcp.yaml` explains why a route-level override of the Gateway-wide key policy is
  impossible).
- **Authorization:** members of `agentgateway-users` and `agentgateway-admins` only (everybody else gets no
  Keycloak login and, with someone else's token, `403`). Users get the read/invoke tools (list agents,
  invoke an agent, own sessions/tasks/checkpoints); deleting, sandbox tools, prompts and resources are
  admins only. New kagent tools are admin-only until added to the list in `mcp.yaml` (`mcp-tools`).
- **Identity:** the gateway sets `X-User-Id` to the token's `preferred_username` (the LLDAP username)
  and drops the client's; kagent sessions started here belong to that name. They do not appear in the
  kagent UI's lists (the UI's principal is `admin@kagent.dev`).
- **Keycloak client:** `agw-mcp-opencode` in `infra/ansible/vars/keycloak.yaml`: public, PKCE S256, login
  limited to the two groups, redirect `http://127.0.0.1:19876/mcp/oauth/callback` (and `/callback`).
  Another harness needs a client of its own with `audience: agw-mcp` (no secret to share: public clients).
- **Trust:** the *controller* fetches Keycloak's signing keys over HTTPS using the homelab CA
  (`mcp-keycloak-jwks.yaml`: ConfigMap `homelab-root-ca` + AgentgatewayBackend `keycloak-jwks`); the proxy
  never calls Keycloak. If the fetch fails the policy stays installed with no keys, i.e. every token is
  rejected (fail closed); look at `kubectl -n agentgateway-system describe agentgatewaypolicy mcp-access`.

### opencode

Add to `~/.config/opencode/opencode.jsonc` (opencode 2.x reads this `mcp.<name>` form; in the newer
`mcp.servers.<name>` form the fields are `client_id` and `redirect_uri` instead of `clientId`/`redirectUri`):

```jsonc
{
  "mcp": {
    "homelab-agents": {
      "type": "remote",
      "url": "https://ai.opnsense.internal/mcp",
      "oauth": { "clientId": "agw-mcp-opencode" }   // public client: no secret; callback 127.0.0.1:19876
    }
  }
}
```

Then `opencode mcp auth homelab-agents` (or `/mcps` in the TUI): the browser opens Keycloak, log in with
the LLDAP account, and opencode stores and refreshes the token (re-run after a refresh token expires).
Tools show up as `homelab-agents_kagent_invoke_agent` etc. Keep the callback port free; opencode listens on
19876 by default and the Keycloak client only registers that port.
**Fallback:** a harness without MCP OAuth support has none today: the route accepts only Keycloak
access tokens (5 minutes by default) and there is no static MCP key. Pasting a token into a `headers.Authorization`
works only for tests (see Operations).

## Usage and budgets

**Who used what.** The policy `ai-gateway-observability` adds the caller (`user_id` = LLDAP username
or `svc-<consumer>`) to the proxy's Prometheus metrics and its stdout access log. The otel-collector
scrapes the proxy (job `ai-gateway`, pod port 15020) and the model servers (job `vllm`, `:8000`, only
`vllm:*`) into VictoriaMetrics; the Grafana dashboard **AI gateway** (folder Homelab, uid
`homelab-ai-gateway`, `infra/ansible/roles/grafana/files/dashboards/homelab/ai-gateway.json`) shows
tokens per user and model, the cloud budget used, requests by status/user/route, 401/403/429 rates,
latency p50/p95 and vLLM running/waiting requests.

| Metric (VictoriaMetrics) | Labels | Notes |
|---|---|---|
| `agentgateway_gen_ai_client_token_usage_{sum,count,bucket}` | `user_id`, `gen_ai_token_type` (`input`/`output`), `gen_ai_request_model`, `gen_ai_system`, `route` | tokens per request; LLM-aware backends only = the **cloud models** and the **local pools** (`gen_ai_system` = `vllm` / `llm-d-inference-sim`) |
| `agentgateway_gen_ai_server_request_duration_*`, `agentgateway_gen_ai_client_cost_usd_total` | same | LLM-aware backends; cost only for the cloud models (the local providers have no price) |
| `agentgateway_requests_total`, `agentgateway_request_duration_seconds_*`, `agentgateway_response_bytes_total` | `user_id`, `status`, `reason` (`APIKeyAuth`, `Authorization`, `RateLimit`, `Upstream`, ...), `route`, `backend`, `method` | every request; the model of a local request is its `route` (`llm/vllm-qwen`, `llm/llm-sim`) |
| `vllm:num_requests_running`, `vllm:num_requests_waiting`, `vllm:kv_cache_usage_perc`, `vllm:{prompt,generation}_tokens_total` | `model_server`, `pod`, `model_name` | all users together, local models |

Requests without a valid key have `user_id="unknown"`. The llm-d EPPs' metrics (`:9090`) answer 401 to an
unauthenticated scrape and are not scraped yet.

**Access log.** The proxy writes one line per request to stdout (`gateway=... route=... http.status=...
protocol=llm gen_ai.usage.input_tokens=... duration=...`); the policy appends `user_id="..."`,
`model="..."` and (LLM backends) `total_tokens=...`. The collector's filelog receiver already ships
stdout to VictoriaLogs, so no OTLP access-log export is configured (one sink is enough). In Grafana
Explore (VictoriaLogs) filter by phrase, e.g. `"user_id=\"lior.dux\"" "protocol=llm"` on the
`agentgateway-system` namespace; fields are plain `key=value` text in the log body, not indexed fields.

**Daily token budgets.** `llm-access` sends `[user_id, model_class]` with `unit: Tokens` to the
global rate-limit service (`wave-1/ai-ratelimit`: envoyproxy/ratelimit pinned to a commit tag, counters in a
one-replica Dragonfly). Budgets live in `ai-ratelimit-config.yaml`: **cloud 200,000 tokens/day/user**,
local 2,000,000 tokens/day/user. Day = UTC calendar day (reset 00:00 UTC). Tokens are billed after the
response, so the request that crosses the budget completes and the next ones get 429. A user with a
different budget gets a `value: <user_id>` entry in that file (merge; the pod restarts via Reloader).
If the service is down, cloud models fail closed (500), local models fail open. Counters are in memory:
a Dragonfly restart resets the day's usage.

- **Local models count tokens only through their AgentgatewayBackend.** agentgateway only knows
  token counts of LLM-aware backends. A route straight to an InferencePool is a plain HTTP backend
  (`protocol=http`, no `gen_ai_*` series) and the 2,000,000 local budget is never charged, so
  **every local pool route must point at an AgentgatewayBackend** (`provider.custom.backendRef` →
  InferencePool) as `wave-2/llm-sim` and `wave-2/vllm-cpu` do; a new pool needs the same
  `backend.yaml`. Check: `protocol="llm"` and `agentgateway_gen_ai_client_token_usage_sum` with
  `gen_ai_system="vllm"` for `user_id`. Only chat completions are metered (a `Passthrough` route
  covers the rest of `/v1`), and a streaming response gets one extra `usage` chunk, as on the cloud
  models. The EPP keeps picking the endpoint (the controller attaches the pool's InferenceRouting
  policy through the Backend → InferencePool reference); re-check prefix affinity after changing
  these backends: six same-prefix requests to `qwen2.5-0.5b-sim` must report one pod in the
  `X-Inference-Pod` response header of the simulator.
- **Check the plumbing** after a change: `kubectl -n agentgateway-system get agentgatewaypolicy`
  (all Accepted/Attached), `kubectl -n agentgateway-system get dragonfly,deploy,pods`
  (`ai-ratelimit-cache`, `ai-ratelimit`), and
  `kubectl get --raw /api/v1/namespaces/agentgateway-system/pods/<ai-gateway pod>:15020/proxy/metrics | grep user_id`.
- **Test a budget** without waiting for 200,000 tokens: temporarily lower `requests_per_unit` of the
  `cloud` entry in `ai-ratelimit-config.yaml` to e.g. 200 (merge, wait for the pod restart), create a
  test key (`just ai-key-create test-budget agentgateway-users,agentgateway-cloud`, merge), send two cloud
  requests (a small `max_tokens` still bills the prompt): expect 200, then 429 with `x-ratelimit-*` /
  `retry-after`. Then restore the value and `just ai-key-revoke test-budget`. Usage of a day can only
  be reset by deleting the Dragonfly pod (that resets everybody's counters).
- **Test the local budget** the same way with the `local` entry (`requests_per_unit`, e.g. 100) and
  a key with only `agentgateway-users`: two `qwen2.5-0.5b-sim` requests (the simulator reports
  usage; ~20-50 tokens each) → 200, then 429. Restore 2000000 afterwards.

## Operations

```sh
# Smoke test the LLM path from inside the cluster (needs a key, e.g. your personal one: $AGW_API_KEY)
kubectl -n llm run curl --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- \
  curl -s http://ai-gateway.agentgateway-system/v1/chat/completions -H 'content-type: application/json' \
  -H "Authorization: Bearer $AGW_API_KEY" \
  -d '{"model":"qwen2.5-0.5b-instruct","max_tokens":20,"messages":[{"role":"user","content":"hi"}]}'

# Access matrix against the public endpoint (expect 401 / 200 / 403 / 429)
curl -s -o /dev/null -w '%{http_code}\n' https://ai.opnsense.internal/v1/chat/completions \
  -H 'content-type: application/json' -d '{"model":"qwen2.5-0.5b-instruct","messages":[]}'            # 401, no key
curl -s https://ai.opnsense.internal/v1/models -H "Authorization: Bearer $AGW_API_KEY"                 # model list

# Keys (hashes live in wave-1/agentgateway/llm-api-keys.yaml; commit + merge after each)
just ai-key-create alice agentgateway-users            # add `,agentgateway-cloud` for cloud models
just ai-key-revoke alice

# MCP front door (expect 401 + resource_metadata / metadata JSON / 401 for an LLM key). Add -k or
# --cacert <homelab root CA> if the laptop does not trust the Caddy CA.
curl -si -X POST https://ai.opnsense.internal/mcp -H 'content-type: application/json' -H 'accept: application/json, text/event-stream' -d '{}' | head -5
curl -s https://ai.opnsense.internal/.well-known/oauth-protected-resource/mcp
curl -s -o /dev/null -w '%{http_code}\n' -X POST https://ai.opnsense.internal/mcp -H "Authorization: Bearer $AGW_API_KEY" -H 'content-type: application/json' -d '{}'   # 401
# Same, with a token (a Keycloak access token of a group member, e.g. copied from a debug proxy): tools/list
curl -s -X POST https://ai.opnsense.internal/mcp -H "Authorization: Bearer $KC_TOKEN" -H 'content-type: application/json' \
  -H 'accept: application/json, text/event-stream' -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
# Proxy logs: every MCP call is one line with mcp.method.name, mcp.target, jwt.sub and user_id
kubectl -n agentgateway-system logs deploy/ai-gateway --since=10m | grep 'protocol=mcp'

# Talk to a kagent agent (A2A v1, insecure auth mode); the controller is only reachable from the UI,
# Substrate's egress gateway and the ai-gateway, so go through a port-forward:
#   kubectl -n kagent port-forward svc/kagent-controller 8083 &   (then use http://localhost:8083)
curl -s http://localhost:8083/agents/kagent/hello-agent \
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
- Real kagent auth, and #208.
