# ── Observability — read-only status ───────────────────────────────────────
# VictoriaMetrics, VictoriaLogs, Tempo and the OTel Collector are deployed by ArgoCD from gitops/platform/
# (wave-0/victoria-metrics, wave-1/{victoria-logs,tempo,otel-collector}); Grafana is a Proxmox LXC (`just ansible-grafana`).
# Nothing here installs anything: change the manifests in Git and let ArgoCD sync.

# Check status of all observability components (pods, PVCs, Argo CD apps)
obs-status:
	#!/usr/bin/env bash
	echo "=== Pods ==="
	kubectl --context "{{KUBE_CONTEXT}}" get pods -n monitoring
	echo ""
	echo "=== PVCs ==="
	kubectl --context "{{KUBE_CONTEXT}}" get pvc -n monitoring
	echo ""
	echo "=== Argo CD applications ==="
	kubectl --context "{{KUBE_CONTEXT}}" -n argocd get applications | grep -E 'NAME|victoria|tempo|otel' || true
