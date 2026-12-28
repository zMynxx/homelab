# ── AI infrastructure — gitops/ai-infrastructure ────────────────────────────────
# Imperative steps the ai-infrastructure apps cannot express in Git.

SUBSTRATE_VERSION := "v1.1.0"
SUBSTRATE_SRC     := env("SUBSTRATE_SRC", env("HOME") + "/.cache/homelab/substrate-" + SUBSTRATE_VERSION)

# One-time Agent Substrate bootstrap (after the agent-substrate app's first sync): generates the actor-identity JWT/CA pools, the egress MITM CA pool and the podcertificate-controller CAs (existing ones are kept, never rotated) and the ate-api-server authentication config (issuer read from the cluster). Needs Go and a direct kube context (default admin@turingpi from `just talos-kubeconfig`; Teleport's proxy context does not work for Go clients).
substrate-bootstrap:
	#!/usr/bin/env bash
	set -euo pipefail
	command -v go >/dev/null || { echo "go not found (brew install go); ate-setup is only shipped as source" >&2; exit 1; }
	kubectl --context "{{KUBE_CONTEXT}}" get namespace ate-system >/dev/null \
	  || { echo "namespace ate-system missing: sync the agent-substrate Argo CD app first" >&2; exit 1; }
	if [ ! -d "{{SUBSTRATE_SRC}}/.git" ]; then
	  git clone --quiet --depth 1 --branch "{{SUBSTRATE_VERSION}}" https://github.com/agent-substrate/substrate.git "{{SUBSTRATE_SRC}}"
	fi
	cd "{{SUBSTRATE_SRC}}"
	# Same Secrets/ConfigMap `ate-setup deploy ate-system` would create (see the header of
	# gitops/ai-infrastructure/wave-1/agent-substrate/kustomization.yaml). Each step is idempotent.
	for step in jwt-authority-pool actor-id-ca-pool actor-id-ca-certs egress-mitm-ca-pool podcertificate-controller-cas api-authentication-config; do
	  echo "==> ate-setup create $step"
	  go run ./cmd/ate-setup --context "{{KUBE_CONTEXT}}" create "$step"
	done
	kubectl --context "{{KUBE_CONTEXT}}" -n ate-system get secret actor-id-jwt-pool actor-id-ca-pool actor-id-ca-certs egress-mitm-ca-pool
	kubectl --context "{{KUBE_CONTEXT}}" -n ate-system get configmap ate-api-authentication
	kubectl --context "{{KUBE_CONTEXT}}" -n podcertificate-controller-system get secret service-dns-ca-pool pod-identity-ca-pool postgres-ca-pool

AI_KEYS_FILE := HOMELAB_DIR + "/gitops/ai-infrastructure/wave-1/agentgateway/llm-api-keys.yaml"

# Create (or rotate) a user's API key for the AI gateway (https://ai.opnsense.internal/v1). `user` is the LLDAP username (or svc-<consumer> for an in-cluster service), `groups` a comma-separated list of agentgateway-users (local models) and/or agentgateway-cloud (cloud models; keep in line with vars/identities.yaml). Generates a 32-byte random key, writes the raw key ONCE to a 0600 file under $TMPDIR (only the path is printed) and sets the sha256 hash entry in llm-api-keys.yaml. Commit and merge that file; the gateway picks the change up without a restart. Usage: just ai-key-create alice agentgateway-users,agentgateway-cloud
ai-key-create user groups:
	#!/usr/bin/env bash
	set -euo pipefail
	dir="${TMPDIR:-/tmp}/ai-keys"
	keyfile="$dir/{{user}}.key"
	mkdir -p "$dir" && chmod 700 "$dir"
	[ ! -e "$keyfile" ] || { echo "$keyfile exists: delete it first (it holds an earlier raw key) if you really want to rotate" >&2; exit 1; }
	umask 077
	python3 -I - "{{AI_KEYS_FILE}}" "$keyfile" "{{user}}" "{{groups}}" <<'PY'
	import hashlib, json, os, re, secrets, sys
	path, keyfile, user, groups = sys.argv[1:5]
	groups = [g for g in groups.split(",") if g]
	allowed = ("agentgateway-users", "agentgateway-cloud")
	if not re.fullmatch(r"[a-z0-9][a-z0-9._-]*", user):
	    sys.exit("invalid user id " + repr(user) + " (LLDAP username: lowercase letters, digits, . _ -)")
	if not groups or any(g not in allowed for g in groups):
	    sys.exit("groups must be a comma-separated subset of " + ", ".join(allowed))
	text = open(path).read()
	head, sep, body = text.partition("\ndata:\n")
	if not sep:
	    sys.exit("no `data:` section in " + path)
	entries = {}
	rest = re.sub(r"^  ([A-Za-z0-9._-]+): \|\n    (\{.*\})\n", lambda m: entries.__setitem__(m.group(1), m.group(2)) or "", body, flags=re.M)
	if rest.strip():
	    sys.exit("unexpected content in the data section (expected one single-line JSON object per key); fix by hand")
	key = "agw_" + secrets.token_urlsafe(32)
	entry = {"keyHash": "sha256:" + hashlib.sha256(key.encode()).hexdigest(), "metadata": {"user_id": user, "groups": groups}}
	existed = user in entries
	entries[user] = json.dumps(entry, separators=(",", ":"))
	fd = os.open(keyfile, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
	with os.fdopen(fd, "w") as f:
	    f.write(key)
	out = head + sep + "".join("  %s: |\n    %s\n" % (k, v) for k, v in entries.items())
	open(path, "w").write(out)
	print("%s key for %s (groups: %s)" % ("rotated" if existed else "created", user, ",".join(groups)))
	PY
	echo "raw key (shown nowhere else): $keyfile"
	echo "next: git add {{AI_KEYS_FILE}} && git commit && merge; hand the key over, then delete $keyfile"
	case "{{user}}" in
	  svc-opencode) echo "also: SOPS_AGE_KEY_FILE=key.txt.secret sops set gitops/ai-infrastructure/wave-3/opencode/opencode-llm-key.sops.yaml '[\"spec\"][\"secretTemplates\"][0][\"stringData\"][\"OPENCODE_LLM_API_KEY\"]' \"\\\"\$(cat $keyfile)\\\"\"" ;;
	  svc-kagent) echo "also: SOPS_AGE_KEY_FILE=key.txt.secret sops set gitops/ai-infrastructure/wave-2/kagent/kagent-llm-key.sops.yaml '[\"spec\"][\"secretTemplates\"][0][\"stringData\"][\"LLM_API_KEY\"]' \"\\\"\$(cat $keyfile)\\\"\"" ;;
	esac

# Revoke a user's API key for the AI gateway: removes the entry from llm-api-keys.yaml. Commit and merge it; the key stops working at the gateway within seconds (401). Also remove the person from the agentgateway-* groups in infra/ansible/vars/identities.yaml. Usage: just ai-key-revoke alice
ai-key-revoke user:
	#!/usr/bin/env bash
	set -euo pipefail
	python3 -I - "{{AI_KEYS_FILE}}" "{{user}}" <<'PY'
	import re, sys
	path, user = sys.argv[1:3]
	text = open(path).read()
	head, sep, body = text.partition("\ndata:\n")
	if not sep:
	    sys.exit("no `data:` section in " + path)
	entries = {}
	rest = re.sub(r"^  ([A-Za-z0-9._-]+): \|\n    (\{.*\})\n", lambda m: entries.__setitem__(m.group(1), m.group(2)) or "", body, flags=re.M)
	if rest.strip():
	    sys.exit("unexpected content in the data section (expected one single-line JSON object per key); fix by hand")
	if user not in entries:
	    sys.exit("no key for " + repr(user) + " (have: " + ", ".join(entries) + ")")
	del entries[user]
	open(path, "w").write(head + sep + "".join("  %s: |\n    %s\n" % (k, v) for k, v in entries.items()))
	print("revoked " + user)
	PY
	echo "next: git add {{AI_KEYS_FILE}} && git commit && merge"

ENGRAM_SERVER   := "https://engram.opnsense.internal"
ENGRAM_PROJECT  := "homelab"
ENGRAM_KEYCHAIN := "engram-cloud"

# One-time Engram Cloud bootstrap (after the engram Argo CD app is Healthy): creates the first admin principal `user` with access to project homelab and issues it a managed token `<user>-laptop`, by running `engram cloud bootstrap admin` inside the engram-cloud pod (it talks to Postgres directly). The raw token is printed ONCE: put it into the macOS keychain right away (`security add-generic-password -s engram-cloud -a "$USER" -w` prompts for it, which keeps it out of the shell history), then run `just engram-enroll`. Refuses if an admin already exists; lost token: kubectl -n engram exec deploy/engram-cloud -- engram cloud bootstrap recover-token --name <user>-laptop --revoke-existing. Usage: just engram-bootstrap-admin [user]
engram-bootstrap-admin user="lior":
	kubectl --context "{{KUBE_CONTEXT}}" -n engram exec deploy/engram-cloud -- \
	  engram cloud bootstrap admin --username "{{user}}" --grant-project {{ENGRAM_PROJECT}} --issue-token "{{user}}-laptop"

# Laptop side of Engram Cloud, run once per machine (needs the engram CLI and the token in the macOS keychain, see engram-bootstrap-admin): points the local engram at the hub (writes ~/.engram/cloud.json), checks the connection, enrolls project homelab, then pushes the local store and pulls the hub's once. The token is read from the keychain into ENGRAM_CLOUD_TOKEN for these commands only. TLS: Go on macOS ignores SSL_CERT_FILE and uses the System keychain, which must trust the Caddy root (it already does if other *.opnsense.internal sites work in your browser/curl).
engram-enroll:
	#!/usr/bin/env bash
	set -euo pipefail
	command -v engram >/dev/null || { echo "engram not found: install the engram CLI first" >&2; exit 1; }
	ENGRAM_CLOUD_TOKEN="$(security find-generic-password -s "{{ENGRAM_KEYCHAIN}}" -w)" \
	  || { echo "no keychain item '{{ENGRAM_KEYCHAIN}}': security add-generic-password -s {{ENGRAM_KEYCHAIN}} -a \"\$USER\" -w" >&2; exit 1; }
	export ENGRAM_CLOUD_TOKEN
	engram cloud config --server "{{ENGRAM_SERVER}}"
	engram cloud status --project {{ENGRAM_PROJECT}}
	engram cloud enroll {{ENGRAM_PROJECT}}
	engram sync --cloud --project {{ENGRAM_PROJECT}}
	engram sync --cloud --import --project {{ENGRAM_PROJECT}}

# Sync the local Engram store with the hub for project homelab: push local changes, then pull what other machines pushed. Needs the keychain token and a prior `just engram-enroll`. For continuous sync set ENGRAM_CLOUD_AUTOSYNC=1, ENGRAM_CLOUD_SERVER and ENGRAM_CLOUD_TOKEN on the engram serve/mcp process instead (see gitops/ai-infrastructure/README.md).
engram-sync:
	#!/usr/bin/env bash
	set -euo pipefail
	ENGRAM_CLOUD_TOKEN="$(security find-generic-password -s "{{ENGRAM_KEYCHAIN}}" -w)" \
	  || { echo "no keychain item '{{ENGRAM_KEYCHAIN}}': see just engram-bootstrap-admin" >&2; exit 1; }
	export ENGRAM_CLOUD_TOKEN
	engram sync --cloud --project {{ENGRAM_PROJECT}}
	engram sync --cloud --import --project {{ENGRAM_PROJECT}}
