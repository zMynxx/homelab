# Plan: agentgateway as the team's AI front door

**Status:** approved — phase 1 merged (#213); phase 2 implemented (`feat/ai-gateway-usage`), awaiting merge and live verification; local-model token budgets still open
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
| MCP credentials | Keycloak OIDC JWT; agentgateway as MCP OAuth resource server (`jwtAuthentication.mcp`, provider `Keycloak`) | Standard MCP auth; per-group tool authz on `jwt.groups` |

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

Still open in this phase:

- **Local-model token budgets and per-user local token metrics.** Verified live and with the 1.8.1
  binary: tokens are only counted for LLM-aware backends (`AgentgatewayBackend` `ai`); the local
  InferencePools are plain HTTP backends (`protocol=http`, no `gen_ai_*` series), so the 2,000,000
  local entry is dormant. Next: AgentgatewayBackend per pool with `ai.provider.custom.backendRef` →
  InferencePool and HTTPRoutes pointing at it; test that the llm-d EPP still picks the endpoint.
- Then consider opening cloud models wider (once a week of real usage shows the budget fits).
- EPP (`:9090`) metrics need an authorized scrape; not collected.

### Phase 3 — MCP front door

- Keycloak clients (`agw-mcp` audience + groups mapper `full.path=false`; pre-registered client
  IDs instead of open DCR), `jwtAuthentication.mcp` policy on the MCP route.
- AgentgatewayBackend `mcp` with kagent's Streamable HTTP endpoint
  (`kagent-controller.kagent:8083/mcp`, `prefixMode: Always`), per-group tool authorization,
  client `X-User-Id` stripped and set from `jwt.sub`.
- NetworkPolicy: only agentgateway and the kagent UI may reach kagent-controller (closes
  `X-User-Id` spoofing in kagent's insecure auth mode).
- Verify opencode's remote-MCP OAuth; fallback is a static header.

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

- Field placement of auth + authz + rate limit next to the `model-routing` PreRouting policy: implemented as a
  second, PostRouting policy `llm-access` on the Gateway (phases are independent; CEL and ordering
  verified with the agentgateway 1.8.1 binary in standalone mode, controller translation to be verified live).
- Local `rateLimit` `tokens` semantics (docs conflict) — superseded: token budgets use the global service
  (verified end to end with the 1.8.1 binary, envoyproxy/ratelimit and Dragonfly).
- Controller translation of `frontend.metrics`/`accessLog` CEL (`apiKey.user_id`, routing header) and of
  nested `conditional[].policy.{local,global}` (CRD dry-run only; the CEL, the Tokens descriptor and the
  429 after the budget were exercised end to end in standalone mode), to be confirmed live after merge.
- `InferencePool` as a `custom` provider `backendRef`: schema accepted by the 1.8.1 CRD, behavior untested.
- Claude Code `count_tokens` on a Completions-only custom backend.
- opencode, Cursor and OpenChamber remote-MCP OAuth support.
- `InferencePool` as an `AgentgatewayModel` custom backend.

Sources: agentgateway v1.8.1 CRD types (`controller/api/v1alpha1/agentgateway/`) and
docs (`agentgateway.dev/docs/kubernetes/latest`: virtual keys, budget limits, custom providers,
MCP tool access, Keycloak MCP auth); Claude Code LLM gateway and MCP docs; Anthropic Consumer Terms.
