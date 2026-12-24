# Per-node labels come from `data` in topf.yaml: zone for every node, nodeRole for the workers.
apiVersion: v1alpha1
kind: KubeNodeConfig
labels:
  topology.kubernetes.io/zone: {{ .Node.Data.zone }}
{{- with get "nodeRole" .Node.Data }}
  node-role: {{ . }}
{{- end }}
