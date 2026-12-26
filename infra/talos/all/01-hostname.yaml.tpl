# topf does not set the hostname from topf.yaml `host` by itself.
apiVersion: v1alpha1
kind: HostnameConfig
auto: "off"
hostname: {{ .Node.Host }}
