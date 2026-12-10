{{- define "__arkcase.core.licenses.compute" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter must be the root context ($ or .)" -}}
  {{- end -}}

  {{- /* PDFTron: the viewers' licenses go into the configuration (via the environment), and PDFNet's into a file */ -}}
  {{- $files := dict "pdfnet_sdk_license.txt" ("License Key:\ndemo:1659381828895:7a247bf90300000000c0a68c3a41e1eb7ba9fc8df676c4e9d681c9dc50\n" | b64enc) -}}
  {{- $license := ((include "arkcase.license" (dict "ctx" $ctx "name" "pdftron") | fromYaml).data | default dict) -}}
  {{- with $license.viewer -}}
    {{- $files = set $files "viewer" . -}}
  {{- end -}}
  {{- with $license.audioVideo -}}
    {{- $files = set $files "audioVideo" . -}}
  {{- end -}}
  {{- with $license.pdfnet -}}
    {{- $pdfnet := (toString .) -}}
    {{- /* A linked key must hold the whole license file, while an inline value only holds the key */ -}}
    {{- if not (contains "://" $pdfnet) -}}
      {{- $pdfnet = (printf "License Key:\n%s\n" ($pdfnet | b64dec) | b64enc) -}}
    {{- end -}}
    {{- $files = set $files "pdfnet_sdk_license.txt" $pdfnet -}}
  {{- end -}}
  {{- $pdftron := (include "arkcase.license.files" (dict "ctx" $ctx "product" "pdftron" "files" $files) | fromYaml) -}}

  {{- /* AG Grid: the license goes into the configuration (via the environment) */ -}}
  {{- $files = dict -}}
  {{- with ((include "arkcase.license" (dict "ctx" $ctx "name" "aggrid") | fromYaml).data) -}}
    {{- $files = set $files "license" . -}}
  {{- end -}}
  {{- $aggrid := (include "arkcase.license.files" (dict "ctx" $ctx "product" "aggrid" "files" $files) | fromYaml) -}}

  {{- /* Milton: two files, which must always exist */ -}}
  {{- $files = dict "milton.license.properties" ("# no milton license properties configured\n" | b64enc) "milton.license.sig" ("<!-- no milton license signature configured -->\n" | b64enc) -}}
  {{- $license = ((include "arkcase.license" (dict "ctx" $ctx "name" "milton") | fromYaml).data | default dict) -}}
  {{- with $license.properties -}}
    {{- $files = set $files "milton.license.properties" . -}}
  {{- end -}}
  {{- with $license.signature -}}
    {{- $files = set $files "milton.license.sig" . -}}
  {{- end -}}
  {{- $milton := (include "arkcase.license.files" (dict "ctx" $ctx "product" "milton" "files" $files) | fromYaml) -}}

  {{- dict "pdftron" $pdftron "aggrid" $aggrid "milton" $milton | toYaml -}}
{{- end -}}

{{- define "arkcase.core.licenses" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter must be the root context ($ or .)" -}}
  {{- end -}}
  {{- $args :=
    dict
      "ctx" $ctx
      "template" "__arkcase.core.licenses.compute"
  -}}
  {{- include "__arkcase.tools.getCachedValue" $args -}}
{{- end -}}

{{- /* The license files that get mounted, all from the same volume */ -}}
{{- define "__arkcase.core.licenses.files" -}}
  {{- $licenses := (include "arkcase.core.licenses" $ | fromYaml) -}}
  {{- merge (pick $licenses.pdftron.refs "pdfnet_sdk_license.txt") $licenses.milton.refs | toYaml -}}
{{- end -}}

{{- define "arkcase.core.licenses.volumeMount" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "Must include the root context as the 'ctx' parameter" -}}
  {{- end -}}
  {{- $file := (base $.mountPath) -}}
  {{- if not (hasKey (include "__arkcase.core.licenses.files" $ctx | fromYaml) $file) -}}
    {{- fail (printf "There's no license file named [%s]" $file) -}}
  {{- end -}}
- name: "licenses"
  mountPath: {{ $.mountPath | quote }}
  subPath: {{ $file | quote }}
  readOnly: true
{{- end -}}

{{- define "arkcase.core.licenses.volume" -}}
  {{- include "arkcase.license.volume" (dict "name" "licenses" "refs" (include "__arkcase.core.licenses.files" $ | fromYaml)) -}}
{{- end -}}

{{- /* The licenses that go into the configuration, as environment variables for its placeholders */ -}}
{{- define "arkcase.core.licenses.env" -}}
  {{- $licenses := (include "arkcase.core.licenses" $ | fromYaml) -}}
  {{- $vars := (dict "ARKCASE_LICENSE_PDFTRON_VIEWER" $licenses.pdftron.refs.viewer "ARKCASE_LICENSE_PDFTRON_AUDIO_VIDEO" $licenses.pdftron.refs.audioVideo "ARKCASE_LICENSE_AGGRID" $licenses.aggrid.refs.license) -}}
  {{- range $name := (keys $vars | sortAlpha) }}
    {{- with (get $vars $name) }}
- name: {{ $name | quote }}
  valueFrom:
    secretKeyRef:
      name: {{ .name | quote }}
      key: {{ .key | quote }}
      optional: false
    {{- end }}
  {{- end }}
{{- end -}}
