{{- /*
Work out where each file of a product's license comes from.

Parameter: a dict with these keys:
             - ctx = the root context (either "." or "$")
             - product = the product's name (alfresco, pentaho, pdftron, ...)
             - part = (optional) the part that consumes the license
             - files = a dict of file name -> value, where each value is either the base64-encoded
                       data, or a link to a key in a secret, with the same syntax as the trusts' links:

                         secret://name[@namespace]#key
                         secret://[namespace/]name(#|/)key

             - text = (optional) the names of the files whose inline values are plain text instead of
                      base64-encoded data

The product's own secret, named ${release}-${subsystem}[-${part}]-${product}, holds the inline values
plus copies of the keys linked to from other namespaces (pods can't mount secrets from those). Links
to secrets in the release's namespace are consumed directly.

The result is a dict with these keys:
             - secret = the name of the product's own secret
             - data = file name -> base64-encoded data, for the product's own secret
             - copies = file name -> { namespace, name, key } to copy into the product's own secret
             - refs = file name -> { name, key }, the secret and key each file must be read from
*/ -}}
{{- define "arkcase.license.files" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The root context (. or $) must be given as the 'ctx' parameter" -}}
  {{- end -}}

  {{- $secret := (list $ctx.Release.Name (include "arkcase.subsystem.name" $ctx) ($.part | default "") $.product | compact | join "-") -}}
  {{- $text := ($.text | default list) -}}

  {{- $data := dict -}}
  {{- $copies := dict -}}
  {{- $refs := dict -}}
  {{- range $file := (keys ($.files | default dict) | sortAlpha) -}}
    {{- $value := (get $.files $file | toString) -}}
    {{- if (contains "://" $value) -}}
      {{- $link := (include "__arkcase.trusts.parse-link" (dict "ctx" $ctx "value" $value) | fromYaml) -}}
      {{- if or (not $link) (ne "secret" $link.type) -}}
        {{- fail (printf "Invalid link [%s] in global.licenses.%s: only secret:// links are supported" $value $.product) -}}
      {{- end -}}
      {{- if $link.source -}}
        {{- $copies = set $copies $file (dict "namespace" $link.source.namespace "name" $link.source.name "key" $link.key) -}}
        {{- $refs = set $refs $file (dict "name" $secret "key" $file) -}}
      {{- else -}}
        {{- $refs = set $refs $file (dict "name" $link.name "key" $link.key) -}}
      {{- end -}}
    {{- else -}}
      {{- $data = set $data $file ((has $file $text) | ternary ($value | b64enc) $value) -}}
      {{- $refs = set $refs $file (dict "name" $secret "key" $file) -}}
    {{- end -}}
  {{- end -}}

  {{- dict "secret" $secret "data" $data "copies" $copies "refs" $refs | toYaml -}}
{{- end -}}

{{- /*
Render a product's own secret (see arkcase.license.files), if it has anything to hold. Online, a
missing original is an error. Offline (i.e. helm template), lookups come back empty, so the copied
keys are left out.

Parameter: a dict with these keys:
             - ctx = the root context (either "." or "$")
             - license = the result of arkcase.license.files
*/ -}}
{{- define "arkcase.license.secret" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The root context (. or $) must be given as the 'ctx' parameter" -}}
  {{- end -}}
  {{- $license := $.license -}}
  {{- if or $license.data $license.copies }}
    {{- $data := ($license.data | default dict) }}
    {{- $offline := false }}
    {{- range $file := (keys ($license.copies | default dict) | sortAlpha) }}
      {{- $src := (get $license.copies $file) }}
      {{- $obj := (lookup "v1" "Secret" $src.namespace $src.name) }}
      {{- /* Online, listing a namespace's objects returns a list (even an empty one); offline, nothing */ -}}
      {{- if not $obj }}
        {{- if (lookup "v1" "Service" $ctx.Release.Namespace "") }}
          {{- fail (printf "The Secret %s/%s, linked to from global.licenses, doesn't exist" $src.namespace $src.name) }}
        {{- end }}
        {{- $offline = true }}
      {{- end }}
      {{- if (hasKey ($obj.data | default dict) $src.key) }}
        {{- $data = set $data $file (get $obj.data $src.key) }}
      {{- end }}
    {{- end }}
---
    {{- if $offline }}
# (rendered offline: the linked secrets couldn't be read, so their keys are missing)
    {{- end }}
apiVersion: v1
kind: Secret
metadata:
  name: {{ $license.secret | quote }}
  namespace: {{ $ctx.Release.Namespace | quote }}
  labels: {{- include "arkcase.labels" $ctx | nindent 4 }}
    {{- with ($ctx.Values.labels).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
  annotations:
    {{- with ($ctx.Values.annotations).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
type: Opaque
    {{- with $data }}
data: {{- toYaml . | nindent 2 }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- /*
Render a projected volume that holds the given license files, each one read from wherever
arkcase.license.files says it must come from. Renders nothing if there are no files.

Parameter: a dict with these keys:
             - name = the volume's name
             - refs = file name -> { name, key } (the "refs" from arkcase.license.files, or the
                      merge of several)
*/ -}}
{{- define "arkcase.license.volume" -}}
  {{- $sources := dict -}}
  {{- range $file := (keys ($.refs | default dict) | sortAlpha) -}}
    {{- $ref := (get $.refs $file) -}}
    {{- $sources = set $sources $ref.name (append (get $sources $ref.name | default list) (dict "key" $ref.key "path" $file)) -}}
  {{- end -}}
  {{- if $sources }}
- name: {{ $.name | quote }}
  projected:
    defaultMode: 0444
    sources:
    {{- range $secret := (keys $sources | sortAlpha) }}
      - secret:
          name: {{ $secret | quote }}
          optional: false
          items: {{- toYaml (get $sources $secret) | nindent 12 }}
    {{- end }}
  {{- end }}
{{- end -}}
