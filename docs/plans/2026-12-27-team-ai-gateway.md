---
components: [ai-infrastructure, agentgateway, keycloak, kagent, vllm]
status: current
updated: 2026-12-27
---
# Plan: agentgateway as the team's AI front door

**Status:** approved — phases 1 and 2 merged (#213, #217) and local-model token accounting merged (#218), all verified live; phase 3 (MCP front door) implemented on `feat/ai-mcp-front-door`, awaiting merge, the Keycloak run and live verification
**Date:** 2026-12-27
**Owner:** Lior
**Scope:** `gitops/ai-infrastructure/wave-1/agentgateway`, Keycloak/LLDAP groups, Caddy route,
in-cluster consumers (opencode server, kagent), observability

---

## 1. Goal

Every developer keeps their own harness (opencode, Claude Code, Codex, Cursor, …). The platform
provides what the harnesses share:

1. **One model endpoint** — `https://ai.opnsense.internal/v1`, per-user identity, group-based
   model access, rate limits and token budgets, usage metrics and access logs; local models
   (vLLM) and cloud models (Anthropic, OpenAI) behind the same URL.
2. **One tool endpoint** — `https://ai.opnsense.internal/mcp`, Keycloak login, per-group tool
   authorization; kagent's team agents reachable as delegation targets.
3. **Shared agent behaviour in Git** — skills (`SKILL.md`), `AGENTS.md` conventions and subagent
   definitions consumed by every harness.

kagent hosts autonomous team agents; its UI is an operator console, not the developer entry
point. The in-cluster opencode server is an optional remote harness, not the team standard.

### Non-goals

- Proxying personal Claude/ChatGPT subscriptions. Anthropic's Consumer Terms forbid sharing
  account credentials; only Console/Platform API keys sit behind the gateway.
- Fixing the Caddy-only SSO bypass for the admin UIs (#208). The model and tool endpoints
  authenticate at the gateway, so they are not affected by it.

## 2. Decisions

| Decision | Choice | Why |
|---|---|---|
| Exposure | `ai.opnsense.internal` via Caddy (TLS) → istio-ingress → `ai-gateway`, LAN + VPN, **no** SSO cookie | Existing pattern; the gateway authenticates every request itself |
| LLM credentials | Per-user **virtual keys**: agentgateway `apiKeyAuthentication`, ConfigMap of `sha256:` hashes with `metadata.user_id` (= LLDAP username) and `metadata.groups` | Every harness accepts a static bearer key; opencode cannot refresh short-lived JWTs |
| In-cluster consumers | Service keys too (opencode server, kagent ModelConfig) | All traffic attributable and rate-limited; one auth policy |
| Cloud model access before budgets | Only group `agentgateway-cloud` | Request rate limits alone don't protect the bill |
| Cloud providers | Anthropic + OpenAI, API keys as SopsSecrets | — |
| MCP credentials | Keycloak OIDC JWT; agentgateway as MCP OAuth resource server (`jwtAuthentication.mcp`, **no** `provider: Keycloak`: clients get Keycloak itself as authorization server and use a pre-registered public client) | Standard MCP auth; per-group tool authz on `jwt.groups`. `provider` would make the proxy fetch Keycloak's discovery document and proxy dynamic client registration over TLS with its default trust store, which cannot trust the homelab CA declaratively |

Groups: `agentgateway-users` (local models), `agentgateway-cloud` (cloud models, new),
`agentgateway-admins` (admin UI).

## 3. Phases

### Phase 1 — authenticated front door + cloud models

- AgentgatewayPolicy with `apiKeyAuthentication` (`configMapSelector`
  `agentgateway.dev/apikey: "true"`), `authorization` (`Require`: local models need
  `agentgateway-users`, cloud models need `agentgateway-cloud`, on `llm.requestModel` +
  `apiKey.groups`), per-user local request rate limit. Must coexist with the existing PreRouting
  `model-routing` policy on the Gateway: overlapping policies on one target overwrite each other
  silently, so merge or attach by listener and verify live.
- ConfigMap of key hashes in Git (hashes of 32-byte random keys are not secret); recipe
  `just ai-key-create <user>` prints the raw key once and appends the hash entry.
- Service keys for the opencode server (provider `apiKey` from a SopsSecret) and kagent
  (`ModelConfig.apiKeySecret`).
- AgentgatewayBackends for Anthropic and OpenAI (keys in SopsSecrets), HTTPRoutes matching their
  model names on `X-Gateway-Base-Model-Name` like the local pools.
- `/v1/models` route so harnesses can list models.
- VirtualService + Caddy route `ai` (`vpn: true`, no `sso`), group `agentgateway-cloud` in
  `identities.yaml`.
- Docs: laptop opencode provider snippet in `gitops/ai-infrastructure/README.md`.

### Phase 2 — usage visibility + token budgets

Implemented on `feat/ai-gateway-usage`:

- AgentgatewayPolicy `ai-gateway-observability` (`frontend` only, so it overwrites nothing):
  `metrics.attributes` adds `user_id` (`apiKey.user_id`) to the proxy's Prometheus metrics;
  `accessLog.attributes` adds `user_id`, `model`, `total_tokens` to the stdout access log line.
  stdout already reaches VictoriaLogs through the collector's filelog receiver, so no OTLP
  access-log export. No separate `model` metric label: LLM metrics carry `gen_ai_request_model`,
  request metrics carry `route`, and a header-derived label would be client controlled.
- otel-collector scrape jobs `ai-gateway` (proxy :15020) and `vllm` (vLLM + llm-sim :8000,
  `vllm:*` only) → VictoriaMetrics; Grafana dashboard `ai-gateway.json` ("AI gateway").
- Global rate limit: app `wave-1/ai-ratelimit` (envoyproxy/ratelimit + Dragonfly, ns
  `agentgateway-system`), `llm-access` `rateLimit.conditional` entries now carry both `local` (per-minute
  requests, unchanged) and `global` (descriptor `[user_id, model_class]`, `unit: Tokens`, domain
  `ai-gateway`). Budgets: **cloud 200,000 tokens/day/user**, local 2,000,000 (UTC day). Failure mode:
  cloud FailClosed, local FailOpen. `conditional` cannot be combined with top-level `local`/`global`,
  hence the nesting.

Implemented on `feat/llm-aware-local-pools`:

- **Local-model token budgets and per-user local token metrics.** Verified live (after #217): tokens
  are only counted for LLM-aware backends (`AgentgatewayBackend` `ai`); the local InferencePools were
  plain HTTP backends (`protocol=http`, no `gen_ai_*` series), so the 2,000,000 local entry was
  dormant. Now one AgentgatewayBackend per pool in ns `llm` (`wave-2/{llm-sim,vllm-cpu}/backend.yaml`,
  `ai.provider.custom.backendRef` → InferencePool, `formats: [Completions]`, `ai.routes`
  `/v1/chat/completions: Completions`, `*: Passthrough`) and the HTTPRoutes point at the backend.
  EPP picking is preserved by construction (source, v1.8.1): the controller records the Backend →
  InferencePool reference (`BuildAgwBackendReferences`), attaches the pool's `:inference`
  InferenceRouting policy to the Gateway (`inference_plugin.go`), and the proxy looks that policy up
  for the provider's backend and runs the ext-proc exchange before connecting
  (`httpproxy.rs`, `build_simple_backend_call` → `apply_inference_routing`, comment: "policies indexed
  without a port -- like the InferenceRouting policy the controller attaches to an InferencePool's
  synthesized service -- are found for the provider backend"); upstream design 288 and the docs page
  "Use AI policies with InferencePools" describe the same flow. Alternatives rejected: a policy on the
  HTTPRoute (no policy field turns a plain HTTP backend into an LLM one) and `AgentgatewayModel`
  (same custom-provider mechanism, more moving parts). Token metrics, `llm.*` and streaming usage
  were reproduced with the 1.8.1 binary against a fake OpenAI server (custom provider, host
  override); the EPP exchange cannot be reproduced locally, so prefix affinity is a live check.

Still open in this phase:

- Then consider opening cloud models wider (once a week of real usage shows the budget fits).
- EPP (`:9090`) metrics need an authorized scrape; not collected.

### Phase 3 — MCP front door

Implemented on `feat/ai-mcp-front-door` (awaiting merge; live verification below):

- **Separate Gateway listener.** `ai-gateway` gets a second listener `mcp` (port 8080, routes of its own
  namespace only); `llm-access` and `model-routing` now target the listener `http` (`sectionName`).
  Reason, from the v1.8.1 source (`store/binds.rs`, `RoutePolicies`): policy fields merge across
  attachment levels with the more specific one (route) replacing the broader one (Gateway) per field,
  and `authorization` rules of all levels are ANDed, so on a shared listener an MCP route could neither
  drop the Gateway's `apiKeyAuthentication` (a request would need an API key AND a JWT) nor llm-access's
  `apiKey.groups` rule or rate limits. With separate listeners the credentials never meet: an LLM key on
  `/mcp` is 401, a Keycloak token on `/v1` is 401. Only the Gateway-wide `frontend` policy
  (observability, now `default(apiKey.user_id, jwt.preferred_username)`) is shared. The VirtualService
  `ai` sends `/mcp` and `/.well-known/oauth-protected-resource` to port 8080, the rest to 80; the
  NetworkPolicy admits 8080.
- **Backend and route** (`wave-1/agentgateway/mcp.yaml`): AgentgatewayBackend `kagent-mcp` (static host
  `kagent-controller.kagent.svc.cluster.local:8083/mcp`, StreamableHTTP, `prefixMode: Always`, stateless like
  kagent's server) and HTTPRoute `mcp` in `agentgateway-system` (no ReferenceGrant: the backend is
  reached by DNS name, the route is in the listener's namespace). kagent exposes `list_agents`,
  `invoke_agent`, `list_sessions`, session/task/checkpoint tools and sandbox tools.
- **Authentication:** route policy `mcp-access`, `jwtAuthentication` (issuer
  `https://keycloak.opnsense.internal/realms/homelab`, audience `agw-mcp`, required `exp`+`sub`) with the
  `mcp` extension (protected-resource metadata, `WWW-Authenticate`); `resource` pinned to
  `https://ai.opnsense.internal/mcp`. JWKS: fetched by the controller through AgentgatewayBackend
  `keycloak-jwks` with the homelab root CA from ConfigMap `homelab-root-ca`
  (`mcp-keycloak-jwks.yaml`); a failing fetch leaves the policy with no keys (fail closed).
- **Authorization:** HTTP gate on the route (`agentgateway-users` or `agentgateway-admins` in `jwt.groups`),
  and per-tool Require rule on the backend (`mcp-tools`): users get the list/invoke/session/task/checkpoint
  tools, admins everything; default deny for unlisted tools, prompts and resources. `tools/list` is
  filtered. `X-User-Id` is `set` from `jwt.preferred_username` (overwrites the client's; `remove` runs
  after `set` in this transformation, so it must not be used), `?user_id=` never reaches kagent, the token is
  not forwarded.
- **Keycloak:** public client `agw-mcp-opencode` (PKCE S256, redirect `http://127.0.0.1:19876/mcp/oauth/callback`
  and `/callback`, login limited to the two groups) with an audience protocol mapper (`agw-mcp`); the
  `groups` claim already exists (the realm's `groups` scope, `full.path=false`, default scope of every
  client). The `keycloak` role gained `public: true` and `audience:` per client (no secret handling for
  public clients, idempotent mapper reconcile).
- **NetworkPolicy** `wave-2/kagent/controller-networkpolicy.yaml`: the controller admits only kagent-ui,
  itself, the ai-gateway proxy pods (8083) and `ate-system/atenet-egress` (8083, 8444). Client set from the
  controller's gRPC log (UI + two generations of atenet-egress), a live Hubble capture (kubelet probes,
  self connection, replies) and the manifests (agents reach the controller through the egress gateway
  only). Closes `X-User-Id` spoofing from other pods.
- Docs: `gitops/ai-infrastructure/README.md` (MCP front door, opencode snippet, test commands).

Verified with the agentgateway 1.8.1 binary (standalone, local JWKS, fake MCP server; same route-level
JwtAuthentication+mcp object): 401 + `WWW-Authenticate` with the metadata URL, metadata document without
a token, bad audience/issuer/expired/no `sub` -> 401, wrong group or no `groups` claim -> 403, tool list and
call filtered per group, upstream sees only `X-User-Id=<username>`, an LLM key on the MCP listener -> 401 and a
Keycloak JWT on the model listener -> 401.

Post-merge (live): `just ansible-keycloak --check` then without; sync agentgateway and kagent; run the test
plan in the PR (401 matrix first: **the LLM paths must still answer 401 without a key** since `llm-access`
changed its target; then the OAuth login from opencode, `kagent_list_agents`, `kagent_invoke_agent`,
a non-member, `hubble observe --verdict DROPPED` on the controller during an agent run).

- Fallback for harnesses without MCP OAuth: none yet (no static MCP key; Keycloak tokens are short lived).

### Phase 4 — shared agent config

- A team source of skills, `AGENTS.md` conventions and subagent definitions; distributed to
  opencode (`skills` paths / config dir) and Claude Code (plugin marketplace); the in-cluster
  opencode server reads the same source.

### Later

- Anthropic `/v1/messages` and OpenAI `/v1/responses` translation in front of local models
  (Claude Code, Codex); model aliases (`AgentgatewayModel`).
- Short-lived Keycloak JWTs via a token helper (Claude Code `apiKeyHelper`, Codex `auth`)
  replacing static keys where the harness supports it.
- Real kagent authentication (trusted-proxy with a bearer JWT).

## 4. Open questions / unverified

Confirmed live (phase 2 and the local pools):

- Field placement of auth + authz + rate limit next to the `model-routing` PreRouting policy: second,
  PostRouting policy `llm-access` on the Gateway; the controller translated both and both attach.
- Controller translation of `frontend.metrics`/`accessLog` CEL (`apiKey.user_id`, routing header) and of the
  nested `conditional[].policy.{local,global}` of `llm-access`: confirmed.
- Local `rateLimit` `tokens` semantics: superseded by the global service (Dragonfly counter equals the
  metric sum, so the local models' tokens are charged).
- `InferencePool` as a `custom` provider `backendRef`: EPP prefix affinity confirmed (6/6 requests on the same
  pod, the EPP logs show the exchange); the local-pool token budget is charged. The 429 after the budget is
  only reproduced standalone (no live user has spent a local budget).

Still open:

- Phase 3 live: controller translation of `mcp-access` / `mcp-tools` (policy ACCEPTED/ATTACHED), the
  controller's JWKS fetch with the homelab CA (`describe agentgatewaypolicy mcp-access`), `llm-access` /
  `model-routing` attaching to the listener `http` (LLM paths 401 without a key), Keycloak accepting the
  opencode client and the RFC 8707 `resource` parameter opencode may send, the `groups`/`preferred_username`
  claims in the access token, opencode 2.x remote-MCP OAuth with a pre-registered client, the kagent
  `tasks/*` MCP extension (denied for users, not used by opencode as far as known), and that no
  legitimate kagent-controller client is missing from the NetworkPolicy.
- Claude Code `count_tokens` on a Completions-only custom backend.
- Cursor and OpenChamber remote-MCP OAuth support (opencode's is handled above).
- `InferencePool` as an `AgentgatewayModel` custom backend.
- `agentgateway-users` has no members in `identities.yaml` (only `agentgateway-cloud` and `-admins` have
  `lior`): add people there before expecting them to use MCP (the group gates the Keycloak login).

Sources: agentgateway v1.8.1 CRD types (`controller/api/v1alpha1/agentgateway/`) and
docs (`agentgateway.dev/docs/kubernetes/latest`: virtual keys, budget limits, custom providers,
MCP tool access, Keycloak MCP auth); Claude Code LLM gateway and MCP docs; Anthropic Consumer Terms.
