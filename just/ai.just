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
