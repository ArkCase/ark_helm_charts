{{- define "__arkcase.pentaho.volume.name" -}}
pentaho-license
{{- end -}}

{{- define "__arkcase.pentaho.license.path" -}}
/app/pentaho/.pentaho/license.bin
{{- end -}}

{{- define "__arkcase.pentaho.license.compute" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter must be the root context ($ or .)" -}}
  {{- end -}} 

  {{- $files := dict -}}
  {{- $result := dict -}}
  {{- $license := (include "arkcase.license" (dict "ctx" $ctx "name" "pentaho") | fromYaml) -}}
  {{- if and $license $license.data -}}
    {{- $license = $license.data -}}
    {{- if not (kindIs "map" $license) -}}
      {{- fail (printf "Please make sure the pentaho license in global.licenses.pentaho is dict (map), not a %s" (kindOf $license)) -}}
    {{- end -}}

    {{- $files = set $files "file" ($license.file | default "" | toString | trim) -}}
    {{- if not $files.file -}}
      {{- fail "Pentaho license server access is not supported - you must provide a non-blank license file" -}}
    {{- end -}}

    {{- $files = set $files "host" ($license.host | default "" | toString) -}}
    {{- if not $files.host -}}
      {{- fail "Pentaho license server access is not supported - you must provide a direct host ID specification to match the given license file (sha256sum = %s)" ($files.file | b64dec | sha256sum) -}}
    {{- end -}}

    {{- $files = set $files "type" ($license.type | default "NODE_UNLOCKED" | toString | trim) -}}

    {{- /* The host and type are plain text, unless they're links */ -}}
    {{- $text := list -}}
    {{- range $file := (list "host" "type") -}}
      {{- if not (contains "://" (get $files $file)) -}}
        {{- $text = append $text $file -}}
      {{- end -}}
    {{- end -}}
    {{- $result = (include "arkcase.license.files" (dict "ctx" $ctx "product" "pentaho" "files" $files "text" $text) | fromYaml) -}}
    {{- $result = set $result "path" ($license.path | default (include "__arkcase.pentaho.license.path" $ctx) | toString) -}}
  {{- end -}}

  {{- /* Always make sure that if portal/FOIA mode is active, we have EE licenses */ -}}
  {{- $portal := (include "arkcase.portal" $ | fromYaml) -}}
  {{- if and $portal (not $result) -}}
    {{- fail "Portal mode requires Pentaho Enterprise licensing, please add this information" -}}
  {{- end -}}
  {{- $result | toYaml -}}
{{- end -}}

{{- define "arkcase.pentaho.license" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter must be the root context ($ or .)" -}}
  {{- end -}} 
    
  {{- $args :=
    dict  
      "ctx" $ctx
      "template" "__arkcase.pentaho.license.compute"
  -}}
  {{- include "__arkcase.tools.getCachedValue" $args -}}
{{- end -}}

{{- define "arkcase.pentaho.license.volumeMount" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "Must include the root context as the only parameter" -}}
  {{- end }}
  {{- $license := (include "arkcase.pentaho.license" $ctx | fromYaml) -}}
  {{- if $license }}
# License mount begins
- name: {{ include "__arkcase.pentaho.volume.name" $ctx | quote }}
  mountPath: {{ $license.path | quote }}
  subPath: "file"
  readOnly: true
# License mount ends
  {{- end }}
{{- end -}}

{{- define "arkcase.pentaho.license.volume" -}}
  {{ $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "Must include the root context as the only parameter" -}}
  {{- end -}}
  {{- $license := (include "arkcase.pentaho.license" $ctx | fromYaml) -}}
  {{- if $license }}
# License volume begins
    {{- include "arkcase.license.volume" (dict "name" (include "__arkcase.pentaho.volume.name" $ctx) "refs" (pick $license.refs "file")) }}
# License volume ends
  {{- end }}
{{- end -}}

{{- define "arkcase.pentaho.license.env" -}}
  {{ $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "Must include the root context as the only parameter" -}}
  {{- end -}}
  {{- $license := (include "arkcase.pentaho.license" $ctx | fromYaml) -}}
  {{- if $license }}
# License environment begins
- name: "PENTAHO_LICENSE_HOME"
  value: "/app/pentaho/.pentaho"
- name: "PENTAHO_LICENSE_INFORMATION_PATH"
  value: "$(PENTAHO_LICENSE_HOME)/.license.plt"
- name: "PENTAHO_LICENSE_FILE"
  value: {{ $license.path | quote }}
- name: "PENTAHO_LICENSE_HOST"
  valueFrom:
    secretKeyRef:
      name: {{ $license.refs.host.name | quote }}
      key: {{ $license.refs.host.key | quote }}
      optional: false
- name: "PENTAHO_LICENSE_TYPE"
  valueFrom:
    secretKeyRef:
      name: {{ $license.refs.type.name | quote }}
      key: {{ $license.refs.type.key | quote }}
      optional: false
- name: "PENTAHO_LICENSE_OPT"
  value: >-
    -Dpentaho.license.filetype=$(PENTAHO_LICENSE_TYPE)
    -Dpentaho.license.custom.host.name=$(PENTAHO_LICENSE_HOST)
    -Dpentaho.license.file=$(PENTAHO_LICENSE_FILE)
    -Dpentaho.license.information.path=$(PENTAHO_LICENSE_INFORMATION_PATH)
# License environment ends
  {{- end }}
{{- end -}}
