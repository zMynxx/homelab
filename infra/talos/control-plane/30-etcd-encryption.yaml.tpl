{{- $secret := env "TALOS_ETCD_SECRETBOX" -}}
{{- if not $secret }}{{ .Data.TALOS_ETCD_SECRETBOX_is_unset_run_topf_via_just_talos_recipes }}{{ end -}}
# (The line above aborts the render with a "no entry for key" error when the variable is unset.)
# Secretbox key of etcd encryption-at-rest, taken from the SOPS secrets bundle (never written to disk).
# Talos 1.14 names the key "key1", but data in etcd is tagged "key2" (pre-1.14 layout). Keep key2
# first (used for writes), key1 as an alias, plus an identity fallback, otherwise kube-apiserver
# cannot decrypt the existing Secrets.
# The generated document is dropped first: list entries are appended by the merge, which would
# give kube-apiserver two entries for `secrets`.
apiVersion: v1alpha1
kind: KubeEtcdEncryptionConfig
$patch: delete
---
apiVersion: v1alpha1
kind: KubeEtcdEncryptionConfig
config:
  resources:
    - resources:
        - secrets
      providers:
        - secretbox:
            keys:
              - name: key2
                secret: {{ $secret }}
              - name: key1
                secret: {{ $secret }}
        - identity: {}
