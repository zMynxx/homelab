# ── Talos Cluster Management — TuringPi 2 + Proxmox control planes ────────
# Machine configs are managed with topf (https://github.com/postfinance/topf): infra/talos/topf.yaml plus
# the patch folders all/, control-plane/, class/<name>/. topf renders, diffs, applies and upgrades itself;
# nothing generated is committed.

TALOS_DIR      := justfile_directory() + "/infra/talos"

TALOSCONFIG    := TALOS_DIR + "/talosconfig"
# Control planes: Proxmox VMs (talos-cp-1..3); workers: TuringPi RK1s (turingpi-1/3/4)
CP_NODES       := "192.168.30.110,192.168.30.111,192.168.30.112"
WORKER_NODES   := "192.168.30.103,192.168.30.104,192.168.30.105"
BOOTSTRAP_NODE := "192.168.30.110"
VIP            := "192.168.30.99"
KUBE_CONTEXT   := env("KUBE_CONTEXT", "admin@turingpi")
# topf needs the age key (secrets bundle, SOPS) and control-plane/30-etcd-encryption.yaml.tpl needs the bundle's
# etcd secretbox key as TALOS_ETCD_SECRETBOX. TOPF expands to shell statements that set both up (nothing is
# written to disk) and then call topf, so use it as `{{TOPF}} <subcommand> ...` inside a bash recipe with `set -e`.
ETCD_KEY_CMD   := "sops --decrypt --extract '[\"secrets\"][\"secretboxencryptionsecret\"]' \"" + TALOS_DIR + "/talsecret.sops.yaml\""
TOPF           := "export SOPS_AGE_KEY_FILE=\"" + AGE_KEY + "\"; TALOS_ETCD_SECRETBOX=\"$(" + ETCD_KEY_CMD + ")\"; export TALOS_ETCD_SECRETBOX; topf --topfconfig \"" + TALOS_DIR + "/topf.yaml\""

# Optional: topf apply/upgrade render on their own, this is for inspecting the result.
# Render the machine config of every node into infra/talos/output/ (gitignored, has secrets) and validate it
talos-generate:
	#!/usr/bin/env bash
	set -euo pipefail
	OUT="{{TALOS_DIR}}/output"
	{{TOPF}} render --output "$OUT"
	for cfg in "$OUT"/*.yaml; do
	  talosctl validate --mode metal --config "$cfg"
	done

# Image factory schematic IDs of all nodes, computed offline. Expect ce4c9805… (VMs) and dfa8408d… (RK1s).
talos-schematic-ids:
	#!/usr/bin/env bash
	set -euo pipefail
	{{TOPF}} schematic-ids

# Register new or changed schematics with the image factory (needed once before an upgrade installs a new schematic)
talos-register-schematics:
	#!/usr/bin/env bash
	set -euo pipefail
	{{TOPF}} schematic-ids --submit-to-factory

# Node status: stage, readiness, running Talos version and schematic (read-only)
talos-nodes:
	#!/usr/bin/env bash
	set -euo pipefail
	{{TOPF}} nodes

# filter is a regex on the node name, e.g. '^talos-cp-1$'. Exit code 2 from topf (changes found) is not an error here.
# Show what `talos-apply` would change on the running nodes (read-only)
talos-diff filter="":
	#!/usr/bin/env bash
	set -uo pipefail
	export TOPF_NODES_FILTER="{{filter}}"
	{{TOPF}} apply --dry-run
	rc=$?
	# topf exits 2 when the dry run found changes
	[[ $rc -eq 0 || $rc -eq 2 ]] || exit $rc

# Works on nodes in maintenance mode (fresh install) and on running nodes; run `just talos-diff` first.
# filter is a regex on the node name, e.g. '^turingpi-1$'. For a new cluster bootstrap afterwards (`just talos-bootstrap`).
# Apply machine configs: control planes one at a time, then workers; shows the diff and asks for confirmation
talos-apply filter="":
	#!/usr/bin/env bash
	set -euo pipefail
	export TOPF_NODES_FILTER="{{filter}}"
	{{TOPF}} apply

# The kubelet may not set node-role.kubernetes.io/* itself (NodeRestriction); re-run after a node rejoins.
# Label the workers (role: worker in topf.yaml) so `kubectl get nodes` shows ROLES=worker
talos-label-workers:
	#!/usr/bin/env bash
	set -euo pipefail
	python3 -I - "{{TALOS_DIR}}/topf.yaml" <<-'PY' | while read -r NODE; do
	import re, sys
	s = open(sys.argv[1]).read()
	for host, role in re.findall(r"- host: (\S+)\n(?:.*\n)*?    role: (\S+)", s):
	    if role == "worker":
	        print(host)
	PY
	  kubectl --context "{{KUBE_CONTEXT}}" label node "$NODE" node-role.kubernetes.io/worker= --overwrite
	done

# Needed by the talosctl-based recipes below (bootstrap, health, etcd defrag, reset); topf itself does not use it.
# Write infra/talos/talosconfig (gitignored): a fresh talosctl client certificate signed by the Talos CA
talos-talosconfig validity="8760h":
	#!/usr/bin/env bash
	set -euo pipefail
	{{TOPF}} talosconfig --validity "{{validity}}" > "{{TALOSCONFIG}}.new"
	mv "{{TALOSCONFIG}}.new" "{{TALOSCONFIG}}"
	chmod 600 "{{TALOSCONFIG}}"
	echo "Wrote {{TALOSCONFIG}} (valid {{validity}}). Use: export TALOSCONFIG={{TALOSCONFIG}}"

# Bootstrap etcd on the first control plane node (run once per cluster lifetime; needs `just talos-talosconfig`)
talos-bootstrap:
	#!/usr/bin/env bash
	set -euo pipefail
	echo "Waiting for {{BOOTSTRAP_NODE}} API to be up (maintenance mode ended)..."
	talosctl --talosconfig "{{TALOSCONFIG}}" \
	  -n {{BOOTSTRAP_NODE}} \
	  bootstrap
	echo "Bootstrap initiated. etcd quorum is forming across all 3 nodes."

# topf signs a short-lived system:masters client certificate (Kubernetes cannot revoke it): re-run when it expires.
# Merge an admin kubeconfig into ~/.kube/config (context admin@turingpi)
talos-kubeconfig validity="24h":
	#!/usr/bin/env bash
	set -euo pipefail
	TMP=$(mktemp); trap 'rm -f "$TMP" "$TMP.merged"' EXIT
	{{TOPF}} kubeconfig --user admin --validity "{{validity}}" > "$TMP"
	mkdir -p "$HOME/.kube"; touch "$HOME/.kube/config"
	# the new file comes first so its entries replace an expired admin@turingpi
	KUBECONFIG="$TMP:$HOME/.kube/config" kubectl config view --flatten > "$TMP.merged"
	install -m 600 "$TMP.merged" "$HOME/.kube/config"
	echo "kubeconfig merged (valid {{validity}}). Context: $(kubectl config current-context)"

# Install/upgrade Cilium CNI (run immediately after talos-kubeconfig — nodes won't Ready without it)
# kube-proxy is disabled in Talos; Cilium replaces it via eBPF (kubeProxyReplacement=true).
# Istio Ambient runs alongside via istio-cni (cni.exclusive=false, socketLB.hostNamespaceOnly=true).
talos-cilium:
	#!/usr/bin/env bash
	set -euo pipefail
	helm repo add cilium https://helm.cilium.io/ 2>/dev/null || true
	helm repo update cilium
	helm upgrade --install cilium cilium/cilium \
	  --namespace kube-system \
	  --wait --timeout 5m \
	  -f infra/k8s/cilium/values.yaml
	echo "Cilium installed."
	kubectl get nodes -o wide

# Check cluster health (Talos + Kubernetes + etcd)
talos-health:
	#!/usr/bin/env bash
	set -euo pipefail
	echo "=== Talos node health ==="
	talosctl --talosconfig "{{TALOSCONFIG}}" \
	  -n {{CP_NODES}} health --server=false
	echo ""
	echo "=== Kubernetes nodes ==="
	kubectl get nodes -o wide
	echo ""
	echo "=== etcd members ==="
	talosctl --talosconfig "{{TALOSCONFIG}}" \
	  -n {{BOOTSTRAP_NODE}} etcd members

# Defragment etcd one member at a time, leader last (run monthly and before upgrades)
talos-etcd-defrag:
	#!/usr/bin/env bash
	set -euo pipefail
	TC=(talosctl --talosconfig "{{TALOSCONFIG}}")
	STATUS=$("${TC[@]}" -n {{CP_NODES}} etcd status)
	# Columns: NODE MEMBER DB-SIZE ... LEADER ... — the leader is the 2nd member-ID-shaped field
	LEADER_ID=$(echo "$STATUS" | awk 'NR>1{n=0; for(i=2;i<=NF;i++) if(length($i)==16 && $i ~ /^[0-9a-f]+$/ && ++n==2){print $i; exit}}')
	LEADER_NODE=$(echo "$STATUS" | awk -v id="$LEADER_ID" '$2==id{print $1}')
	[[ -n "$LEADER_NODE" ]] || { echo "Could not determine etcd leader"; exit 1; }
	ORDER=$(echo {{CP_NODES}} | tr ',' '\n' | grep -vx "$LEADER_NODE"; echo "$LEADER_NODE")
	for NODE in $ORDER; do
	  echo "Defragmenting $NODE$([[ $NODE == "$LEADER_NODE" ]] && echo ' (leader)')..."
	  "${TC[@]}" -n "$NODE" etcd defrag
	  for i in $(seq 1 24); do
	    HEALTHY=$("${TC[@]}" -n {{CP_NODES}} service etcd | grep -c 'HEALTH *OK' || true)
	    [[ "$HEALTHY" == 3 ]] && break
	    sleep 5
	  done
	  [[ "$HEALTHY" == 3 ]] || { echo "etcd not healthy after defrag of $NODE — stopping"; exit 1; }
	done
	"${TC[@]}" -n {{CP_NODES}} etcd status

# topf compares each node's running version + schematic with the rendered installer image and ONLY upgrades
# nodes that differ, so re-running against a node already at target is a no-op (no accidental downgrade).
# Control planes go one at a time, then the workers; each node is checked ready first, drained, rebooted,
# must stay ready 30s and is uncordoned. The installer image of each node comes from its schematic
# (VMs and RK1s differ). topf signs its own client certificate, so an expired ~/.talos/config no longer matters.
# Per node: `just talos-upgrade '^talos-cp-1$'`. Defrag etcd first (`just talos-etcd-defrag`) and check DRBD/LINSTOR storage between nodes.
# Rolling Talos upgrade to the talosVersion + schematic in topf.yaml (bump them there first); upgrades only nodes that differ
talos-upgrade filter="":
	#!/usr/bin/env bash
	set -euo pipefail
	export TOPF_NODES_FILTER="{{filter}}"
	echo "Nodes that would be upgraded:"
	{{TOPF}} upgrade --dry-run
	{{TOPF}} upgrade

# Hard reset all nodes — DESTRUCTIVE, requires 'yes' confirmation
talos-reset:
	#!/usr/bin/env bash
	set -euo pipefail
	echo "WARNING: This wipes all 6 nodes. All cluster data will be lost."
	echo -n "Type 'yes' to confirm: "
	read -r CONFIRM
	[[ "$CONFIRM" == "yes" ]] || { echo "Aborted."; exit 1; }
	for NODE in 192.168.30.110 192.168.30.111 192.168.30.112 192.168.30.103 192.168.30.104 192.168.30.105; do
	  echo "Resetting $NODE..."
	  talosctl --talosconfig "{{TALOSCONFIG}}" \
	    -n "$NODE" reset --graceful=false --wait=false 2>/dev/null || true
	done
	echo "Reset sent to all nodes. They will reboot into maintenance mode."
	echo "Run before re-bootstrapping:"
	echo "  rm -rf infra/talos/output infra/talos/talosconfig"

# ── Post-bootstrap platform components ─────────────────────────────────────

# Spegel — node-local P2P image mirror (containerd hits localhost:5001 first)
talos-spegel:
	#!/usr/bin/env bash
	set -euo pipefail
	# Spegel is an OCI-only chart (no classic repo).
	helm upgrade --install spegel oci://ghcr.io/spegel-org/helm-charts/spegel \
	  --version 0.7.4 \
	  --namespace spegel --create-namespace \
	  --wait --timeout 5m \
	  -f infra/k8s/spegel/values.yaml
	echo "Spegel installed. Verify: kubectl -n spegel get ds"

# Zot — in-cluster pull-through registry cache (+ TLS cert from step-ca)
talos-zot:
	#!/usr/bin/env bash
	set -euo pipefail
	# cert-manager must be installed (it is) so the Certificate below provisions.
	kubectl apply -f infra/k8s/zot/certificate.yaml
	kubectl apply -f infra/k8s/zot/configmap.yaml
	kubectl apply -f infra/k8s/zot/deployment.yaml
	kubectl apply -f infra/k8s/zot/service.yaml
	echo "Zot applied. Verify: kubectl -n registry get pods,certificate,svc"

# Kyverno — admission policy engine (CKS security layer)
talos-kyverno:
	#!/usr/bin/env bash
	set -euo pipefail
	helm repo add kyverno https://kyverno.github.io/kyverno/ 2>/dev/null || true
	helm repo update kyverno
	helm upgrade --install kyverno kyverno/kyverno \
	  --namespace kyverno --create-namespace \
	  --wait --timeout 5m \
	  -f infra/k8s/kyverno/values.yaml
	kubectl apply -f infra/k8s/kyverno/policies/baseline.yaml
	echo "Kyverno installed. Verify: kubectl -n kyverno get pods"

# istio-cni can fail to re-enroll ambient pods after a node reboot ("failed to reconcile inpod rules"); their
# traffic then bypasses ztunnel and the deny-all AuthorizationPolicies reject it (e.g. Argo CD login EOF to Dex).
# `apply` deletes them so their controllers recreate them enrolled.
# List ambient pods istio-cni failed to re-enroll (`just istio-ambient-heal apply` restarts them)
istio-ambient-heal mode="list" since="24h":
	#!/usr/bin/env bash
	set -euo pipefail
	PODS=$(python3 -I - "{{KUBE_CONTEXT}}" "{{since}}" <<-'PY'
	import json, re, subprocess, sys
	from datetime import datetime, timedelta
	k = ["kubectl", "--context", sys.argv[1]]
	run = lambda *a: subprocess.run(k + list(a), check=True, capture_output=True, text=True).stdout
	ts = lambda s: datetime.fromisoformat(s[:19])  # UTC; drop fraction/zone (py3.10 parses neither form)
	failed = {}
	for cni in run("-n", "istio-system", "get", "pod", "-l", "k8s-app=istio-cni-node", "-o", "name").split():
	    for line in run("-n", "istio-system", "logs", cni, f"--since={sys.argv[2]}").splitlines():
	        m = re.search(r"failed to reconcile inpod rules.*\bns=(\S+) name=(\S+)", line)
	        if m:
	            failed[m.groups()] = ts(line.split()[0])
	for p in json.loads(run("get", "pod", "-A", "-o", "json"))["items"]:
	    key = (p["metadata"]["namespace"], p["metadata"]["name"])
	    # istio-cni also logs this, harmlessly, for pods it is still setting up: only pods older than the error are stale
	    if key in failed and ts(p["metadata"]["creationTimestamp"]) < failed[key] - timedelta(minutes=2):
	        print(*key)
	PY
	)
	if [ -z "$PODS" ]; then echo "No stale ambient pods."; exit 0; fi
	echo "Pods istio-cni failed to re-enroll:"; echo "$PODS" | sed 's/^/  /'
	if [ "{{mode}}" != "apply" ]; then echo "Run 'just istio-ambient-heal apply' to delete them."; exit 0; fi
	echo "$PODS" | while read -r NS NAME; do
	  kubectl --context "{{KUBE_CONTEXT}}" -n "$NS" delete pod "$NAME"
	done


