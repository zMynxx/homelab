{{- /*
  SSH user certificate template for the keycloak-oidc provisioner (plan decision D8).
  Key ID = email (sshd logs it), principals = Keycloak username + every `ssh-*` group.
  Hosts map those role principals to local accounts via AuthorizedPrincipalsFile.
  With a template, OIDC admins can no longer request arbitrary principals; admin-jwk
  is the break-glass path for that.
*/ -}}
{{- if ne .Type "user" }}{{ fail "keycloak-oidc issues SSH user certificates only" }}{{ end -}}
{{- $principals := list .Token.preferred_username -}}
{{- range .Token.groups }}{{ if hasPrefix "ssh-" . }}{{ $principals = append $principals . }}{{ end }}{{ end -}}
{
  "type": {{ toJson .Type }},
  "keyId": {{ toJson .Token.email }},
  "principals": {{ toJson $principals }},
  "extensions": {{ toJson .Extensions }},
  "criticalOptions": {{ toJson .CriticalOptions }}
}
