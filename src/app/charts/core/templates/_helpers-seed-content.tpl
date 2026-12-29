{{- /*
The init-seed-content container runs as the nettest image's non-root default user (1001). That user must exist in
the image's /etc/passwd, because the SSL initialization runs ssl-init through sudo, which refuses unknown users.
Its primary group is the one that owns the home volume (where the run marker is kept), and ssl-init's sudo rule
requires the ACM group, which pods can only add as a supplemental group (see arkcase.core.seed-content.podSecurityContext).
Any setting given in the values (securityContext.seed-content) takes precedence.

Parameters:
  ctx: the root context (either "." or "$")
  gid: the GID that owns the home volume
*/ -}}
{{- define "arkcase.core.seed-content.securityContext" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The root context (. or $) must be given as the 'ctx' parameter" -}}
  {{- end -}}
  {{- $gid := ($.gid | toString | required "The 'gid' parameter must be given" | int64) -}}

  {{- $securityContext := (include "arkcase.securityContext" (dict "ctx" $ctx "container" "seed-content") | fromYaml) -}}
  {{-
    $defaults := dict
      "runAsUser" 1001
      "runAsGroup" $gid
      "runAsNonRoot" true
      "allowPrivilegeEscalation" true
  -}}
  {{- merge $securityContext $defaults | toYaml -}}
{{- end -}}

{{- /*
The pod's securityContext, plus the ACM group (GID 10000 in the ArkCase images) among the supplemental groups when
the init-seed-content container is rendered, so it may run ssl-init through sudo as a non-root user. The groups given
in the values are kept.

Parameters:
  ctx: the root context (either "." or "$")
  seed: whether the init-seed-content container is rendered
*/ -}}
{{- define "arkcase.core.seed-content.podSecurityContext" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The root context (. or $) must be given as the 'ctx' parameter" -}}
  {{- end -}}

  {{- $securityContext := (include "arkcase.securityContext" $ctx | fromYaml) -}}
  {{- if (include "arkcase.toBoolean" $.seed) -}}
    {{- $acmGid := (10000 | int64) -}}
    {{- $groups := list -}}
    {{- range $group := ($securityContext.supplementalGroups | default list) -}}
      {{- $groups = append $groups ($group | int64) -}}
    {{- end -}}
    {{- if not (has $acmGid $groups) -}}
      {{- $groups = append $groups $acmGid -}}
    {{- end -}}
    {{- $securityContext = set $securityContext "supplementalGroups" $groups -}}
  {{- end -}}
  {{- $securityContext | toYaml -}}
{{- end -}}
