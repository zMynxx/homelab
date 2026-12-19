# ── Talos Cluster Management — TuringPi 2 ─────────────────────────────────

TALOS_DIR      := justfile_directory() + "/infra/talos"

SOPS_FILE      := HOMELAB_DIR + "/infra/tinyca/pki/pki-export/pki-export.sops.yaml"
TALOSCONFIG    := TALOS_DIR + "/clusterconfig/talosconfig"
# Control planes: Proxmox VMs (talos-cp-1..3); workers: TuringPi RK1s (turingpi-1/3/4)
CP_NODES       := "192.168.30.110,192.168.30.111,192.168.30.112"
WORKER_NODES   := "192.168.30.103,192.168.30.104,192.168.30.105"
BOOTSTRAP_NODE := "192.168.30.110"
VIP            := "192.168.30.99"
KUBE_CONTEXT   := env("KUBE_CONTEXT", "admin@turingpi")

# Generate Talos machine configs (decrypts TinyCA root CA + cluster secrets from SOPS, then runs talhelper)
talos-generate:
	#!/usr/bin/env bash
	set -euo pipefail
	TALSECRET_PLAIN="/tmp/talsecret-$$.yaml"
	trap 'rm -f "$TALSECRET_PLAIN"' EXIT

	echo "Decrypting cluster secrets from SOPS..."
	SOPS_AGE_KEY_FILE="{{AGE_KEY}}" sops --decrypt \
	  "{{TALOS_DIR}}/talsecret.sops.yaml" > "$TALSECRET_PLAIN"

	echo "Extracting TinyCA root CA from SOPS..."
	ROOT_CA=$(SOPS_AGE_KEY_FILE="{{AGE_KEY}}" sops --decrypt \
	  --extract '["root_ca_crt"]' "{{SOPS_FILE}}")

	echo "Writing patches/custom-ca.yaml..."
	cat > "{{TALOS_DIR}}/patches/custom-ca.yaml" <<-EOF
	machine:
	  files:
	    - content: |
	$(echo "$ROOT_CA" | sed 's/^/        /')
	      path: /etc/ssl/certs/homelab-root-ca.crt
	      permissions: 0644
	      op: create
	EOF

	echo "Running talhelper genconfig..."
	cd "{{TALOS_DIR}}" && talhelper genconfig \
	  --secret-file "$TALSECRET_PLAIN" \
	  --out-dir clusterconfig

	# Talos 1.14 names the secretbox key "key1"; data in etcd is tagged "key2" (pre-1.14
	# layout). Keep key2 first (used for writes), key1 as an alias, plus identity fallback —
	# otherwise kube-apiserver cannot decrypt existing Secrets.
	echo "Fixing KubeEtcdEncryptionConfig key name..."
	for cfg in "{{TALOS_DIR}}"/clusterconfig/turingpi-*.yaml; do
	  grep -q '^  type: controlplane' "$cfg" || continue
	python3 -I - "$cfg" <<-'PY'
	import re, sys
	p = sys.argv[1]; s = open(p).read()
	pat = re.compile(r'(kind: KubeEtcdEncryptionConfig\nconfig:\n  resources:\n    - providers:\n        - secretbox:\n            keys:\n)              - name: key1\n                secret: (\S+)\n(      resources:\n)')
	def rep(m):
	    sec = m.group(2)
	    return (m.group(1)
	            + f"              - name: key2\n                secret: {sec}\n"
	            + f"              - name: key1\n                secret: {sec}\n"
	            + "        - identity: {}\n" + m.group(3))
	s2, n = pat.subn(rep, s)
	if n != 1:
	    sys.exit(f"{p}: KubeEtcdEncryptionConfig layout changed (matches={n}) — fix manually")
	open(p, "w").write(s2)
	PY
	done

	# talhelper 3.1.17 rejects VolumeConfig/ETCD; add it with talosctl (Talos 1.14 machinery).
	# Running nodes reject it unless etcd already lives on a dedicated partition.
	echo "Done. Configs written to infra/talos/clusterconfig/"

# Apply machine configs to all nodes (nodes must be in Talos maintenance mode)
talos-apply:
	#!/usr/bin/env bash
	set -euo pipefail
	for pair in talos-cp-1:110 talos-cp-2:111 talos-cp-3:112 turingpi-1:103 turingpi-3:104 turingpi-4:105; do
	  hostname=${pair%%:*}; ip="192.168.30.${pair##*:}"
	  cfg="{{TALOS_DIR}}/clusterconfig/turingpi-${hostname}.yaml"
	  echo "Applying config to $hostname ($ip)..."
	  talosctl apply-config --insecure --nodes "$ip" --file "$cfg"
	done
	echo "Configs applied. Nodes are rebooting — wait ~2 min before bootstrapping."

# Label the workers (controlPlane: false in talconfig.yaml) so `kubectl get nodes` shows ROLES=worker.
# The kubelet may not set node-role.kubernetes.io/* itself (NodeRestriction); re-run after a node rejoins.
talos-label-workers:
	#!/usr/bin/env bash
	set -euo pipefail
	python3 -I - "{{TALOS_DIR}}/talconfig.yaml" <<-'PY' | while read -r NODE; do
	import re, sys
	s = open(sys.argv[1]).read()
	for host, cp in re.findall(r"- hostname: (\S+).*?\n    controlPlane: (\w+)", s, re.S):
	    if cp == "false":
	        print(host)
	PY
	  kubectl --context "{{KUBE_CONTEXT}}" label node "$NODE" node-role.kubernetes.io/worker= --overwrite
	done

# Bootstrap etcd on the first control plane node (run once per cluster lifetime)
talos-bootstrap:
	#!/usr/bin/env bash
	set -euo pipefail
	echo "Waiting for {{BOOTSTRAP_NODE}} API to be up (maintenance mode ended)..."
	talosctl --talosconfig "{{TALOSCONFIG}}" \
	  -n {{BOOTSTRAP_NODE}} \
	  bootstrap
	echo "Bootstrap initiated. etcd quorum is forming across all 3 nodes."

# Fetch kubeconfig and merge into ~/.kube/config
talos-kubeconfig:
	talosctl --talosconfig "{{TALOSCONFIG}}" \
	  -n {{VIP}} \
	  kubeconfig --merge
	@echo "kubeconfig merged. Context: $(kubectl config current-context)"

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

# Rolling Talos upgrade, one node at a time, control planes first (usage: just talos-upgrade v1.15.0).
# Each node uses its own installer image from talconfig.yaml (VMs and RK1s differ).
# Check `talosctl -n <ip> version` first and never re-run against a node already at target.
talos-upgrade version:
	#!/usr/bin/env bash
	set -euo pipefail
	python3 -I - "{{TALOS_DIR}}/talconfig.yaml" <<-'PY' | while read -r NODE IMAGE; do
	import re, sys
	s = open(sys.argv[1]).read()
	nodes = re.findall(r"ipAddress: (\S+).*?\n    controlPlane: (\w+).*?talosImageURL: (\S+)", s, re.S)
	for ip, cp, img in sorted(nodes, key=lambda n: n[1] != "true"):
	    print(ip, img)
	PY
	  echo "Upgrading $NODE ($IMAGE:{{version}})..."
	  talosctl --talosconfig "{{TALOSCONFIG}}" \
	    -n "$NODE" upgrade --image "$IMAGE:{{version}}" --wait
	  echo "$NODE done."
	done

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
	echo "  rm -rf infra/talos/clusterconfig infra/talos/talosconfig"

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


