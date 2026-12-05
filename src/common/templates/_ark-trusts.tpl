{{- /*
Parse a link of either of these forms (the scheme is case-insensitive):

  (secret|configMap)://name[@namespace]#key
  (secret|configMap)://[namespace/]name(#|/)key

If the namespace is given and isn't the release's own, the resource gets cloned into the
release's namespace (pods can't mount secrets or configMaps from other namespaces), so the
link's name is that of the clone, and "source" describes the original resource.

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - value = the link to parse
*/ -}}
{{- define "__arkcase.trusts.parse-link" -}}
  {{- $ctx := $.ctx -}}
  {{- $value := ($.value | toString) -}}

  {{- $type := "" -}}
  {{- $name := "" -}}
  {{- $namespace := "" -}}
  {{- $key := "" -}}

  {{- $alt := "^(?i)(configmap|secret):/(/([^/#@]+))?/([^/#@]+)[#/]([^/#]+)$" -}}
  {{- if (regexMatch $alt $value) -}}
    {{- $type = (regexReplaceAll $alt $value "${1}" | lower) -}}
    {{- $namespace = (regexReplaceAll $alt $value "${3}") -}}
    {{- $name = (regexReplaceAll $alt $value "${4}") -}}
    {{- $key = (regexReplaceAll $alt $value "${5}") -}}
  {{- else -}}
    {{- $link := (include "arkcase.tools.parseUrl" $value | fromYaml) -}}
    {{- $type = ($link.scheme | lower) -}}
    {{- if has $type (list "secret" "configmap") -}}
      {{- /* The URL parser would see name@namespace as userinfo@host, so split it ourselves */ -}}
      {{- $resource := (splitn "@" 2 (regexReplaceAll "^[^:/?#]+://([^/?#]*).*$" $value "${1}")) -}}
      {{- $name = $resource._0 -}}
      {{- $namespace = ($resource._1 | default "") -}}
      {{- $key = $link.fragment -}}
    {{- end -}}
  {{- end -}}

  {{- $result := dict -}}
  {{- if has $type (list "secret" "configmap") -}}
    {{- $type = ((eq "secret" $type) | ternary $type "configMap") -}}

    {{- if not (include "arkcase.tools.checkHostname" $name) -}}
      {{- fail (printf "The resource name [%s] is not valid (from [%s])" $name $value) -}}
    {{- end -}}

    {{- if not (regexMatch "^[-._a-zA-Z0-9]+$" $key) -}}
      {{- fail (printf "The target key [%s] is not a valid key for a %s resource (from [%s])" $key $type $value) -}}
    {{- end -}}

    {{-
      $result = dict
        "type" $type
        "name" $name
        "key" $key
    -}}

    {{- if and $namespace (ne $namespace $ctx.Release.Namespace) -}}
      {{- /* Hash the spec to avoid name collisions (SHA-256: SHA-1 isn't available in FIPS-only mode) */ -}}
      {{- $hash := (printf "%s@%s" $name $namespace | sha256sum | trunc 8) -}}
      {{- $result = set $result "name" (printf "%s-trust-copy-%s" $ctx.Release.Name $hash) -}}
      {{- $result = set $result "source" (dict "name" $name "namespace" $namespace) -}}
    {{- end -}}
  {{- end -}}
  {{- $result | toYaml -}}
{{- end -}}

{{- define "__arkcase.trusts.compute" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}

  {{- $global := ($.Values.global | default dict) -}}
  {{- if or (not $global) (not (kindIs "map" $global)) -}}
    {{- $global = dict -}}
  {{- end -}}

  {{- $trusts := $global.trusts -}}
  {{- if or (not $trusts) (not (kindIs "slice" $trusts)) -}}
    {{- $trusts = list -}}
  {{- end -}}

  {{- $certs := list -}}
  {{- $links := dict "secret" dict "configMap" dict -}}
  {{- $copies := dict "secret" dict "configMap" dict -}}

  {{- $dupes := dict -}}
  {{- $current := 0 -}}
  {{- range $trusts -}}
    {{- $current = add 1 $current -}}
    {{- if (kindIs "string" .) -}}
      {{- $value := "" -}}
      {{- $type := "" -}}
      {{- if and (contains "-----BEGIN CERTIFICATE-----" .) (contains "-----END CERTIFICATE-----" .) -}}
        {{- $value = . -}}
        {{- $type = "pem" -}}
      {{- else if or (regexMatch "^(?i)(configmap|secret):/" .) (regexMatch "^([^:/?#]+)://([^/?#]*)([^?#]*)([?]([^#]*))?(#(.*))?$" .) -}}
        {{- $value = . -}}
        {{- $type = "url" -}}
        {{- $newLink := (include "__arkcase.trusts.parse-link" (dict "ctx" $ "value" $value) | fromYaml) -}}
        {{- if $newLink -}}
          {{- $typeDict := (get $links $newLink.type | default dict) -}}
          {{- $keys := (get $typeDict $newLink.name | default list) -}}
          {{- $keys = (append $keys $newLink.key | sortAlpha | uniq) -}}
          {{- $typeDict = set $typeDict $newLink.name $keys -}}
          {{- $links = set $links $newLink.type $typeDict -}}
          {{- if $newLink.source -}}
            {{- $copies = set (get $copies $newLink.type) $newLink.name $newLink.source | set $copies $newLink.type -}}
          {{- end -}}
          {{- continue -}}
        {{- end -}}
      {{- else if (regexMatch "^(([^@:/]+)@)?(([^@:/]+):([^@:/]+))(/.*)?$" .) -}}
        {{- $value = . -}}
        {{- $type = "ssl" -}}
      {{- else -}}
        {{- fail (printf "Value # %d for global.trusts is not valid - must be a PEM-encoded certificate, URL from which to download one (using curl), or an SSL endpoing of the form [serverName@]hostnameOrIP[:port]. Bad value = [%s]" $current .) -}}
      {{- end -}}

      {{- if $value -}}
        {{- $hash := ($value | sha256sum) -}}
        {{- if (not (hasKey $dupes $hash)) -}}
          {{- $name := (printf "ssl-trust-%03d" (len $certs)) -}}
          {{- $result := (dict "type" $type "name" $name "value" $value "hash" $hash) -}}
          {{- $certs = append $certs $result -}}
          {{- $dupes = set $dupes $hash $result -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}

  {{- dict "certs" $certs "links" $links "copies" $copies | toYaml -}}
{{- end -}}

{{- define "arkcase.trusts" -}}
  {{- $args :=
    dict
      "ctx" $
      "template" "__arkcase.trusts.compute"
  -}}
  {{- include "__arkcase.tools.getCachedValue" $args -}}
{{- end -}}

{{- define "arkcase.trusts.dir" -}}
/.trusts
{{- end -}}

{{- define "arkcase.trusts.secret-name" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}
  {{- printf "%s-ssl-trusts" $.Release.Name -}}
{{- end -}}

{{- define "arkcase.trusts.mount" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}
  {{- $volumeName := (include "arkcase.trusts.secret-name" $) -}}
  {{- $trustsDir := (include "arkcase.trusts.dir" $) -}}
  {{- $trusts := (include "arkcase.trusts" $ | fromYaml) -}}
  {{- $first := true -}}
  {{- with (include "arkcase.trusts" $ | fromYaml) }}
    {{- range .certs }}
      {{- if $first }}
# These are the statically-added trusts in the configuration
        {{- $first = false }}
      {{- end }}
      {{- $name := (printf "%s.%s" .name .type) }}
- name: {{ $volumeName | quote }}
  mountPath: {{ printf "%s/%s" $trustsDir $name | quote }}
  subPath: {{ $name | quote }}
  readOnly: true
    {{- end }}
  {{- end }}
  {{- $resNum := 0 }}
  {{- range $type := (keys $trusts.links | sortAlpha) }}
    {{- $items := get $trusts.links $type }}
    {{- if eq 0 $resNum }}
# These are the dynamic trusts added from other secrets/configMaps
    {{- end }}
    {{- range $resource := (keys $items | sortAlpha) }}
      {{- $volumeName = (printf "ssl-trust-link-%03d" $resNum) }}
      {{- $keys := (get $items $resource) }}
      {{- $keyNum := 0 }}
      {{- range $key := ($keys | sortAlpha) }}
- name: {{ $volumeName | quote }}
  mountPath: {{ printf "%s/ssl-trust-link-%03d-%03d.pem" $trustsDir $resNum $keyNum | quote }}
  subPath: {{ $key | quote }}
  readOnly: true
        {{- $keyNum = add $keyNum 1 }}
      {{- end }}
      {{- $resNum = add $resNum 1 }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- define "arkcase.trusts.volume" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}
  {{- $secretName := (include "arkcase.trusts.secret-name" $) -}}
  {{- $trusts := (include "arkcase.trusts" $ | fromYaml) -}}
# This is the secret containing the statically-added trusts in the configuration
- name: {{ $secretName | quote }}
  secret:
    optional: true
    secretName: {{ $secretName | quote }}
    defaultMode: 0444
  {{- $resNum := 0 }}
  {{- range $type := (keys $trusts.links | sortAlpha) }}
    {{- $items := get $trusts.links $type }}
    {{- if eq 0 $resNum }}
# These are the secrets and configMaps containing the dynamic trusts
    {{- end }}
    {{- $nameAtt := ((eq "secret" $type) | ternary "secretName" "name") }}
    {{- range $resource := (keys $items | sortAlpha) }}
- name: {{ printf "ssl-trust-link-%03d" $resNum | quote }}
  {{ $type }}:
    optional: true
    {{ $nameAtt }}: {{ $resource | quote }}
    defaultMode: 0444
      {{- $resNum = add $resNum 1 }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- define "arkcase.trusts.secret" -}}
apiVersion: v1
kind: Secret
metadata:
  name: {{ include "arkcase.trusts.secret-name" $ | quote }}
  namespace: {{ .Release.Namespace | quote }}
  labels: {{- include "arkcase.labels" $ | nindent 4 }}
    {{- with ($.Values.labels).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
  annotations:
    {{- with ($.Values.annotations).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
type: Opaque
stringData:
  {{- with (include "arkcase.trusts" $ | fromYaml) }}
    {{- range .certs }}
      {{- $name := (printf "%s.%s" .name .type) }}
      {{- if (eq "pem" .type) }}
  {{ $name }}: |- {{- .value | nindent 4 }}
      {{- else }}
  {{ $name }}: {{ .value | quote }}
      {{- end }}
    {{- end }}
  {{- end }}
{{ include "arkcase.trusts.copies" $ }}
{{- end -}}

{{- /*
Render the clones of the secrets and configMaps that trusts link to in other namespaces, since
pods can't mount those directly. Links to the same resource share a single clone, which holds
only the keys they reference (so cloned secrets are Opaque). Online, a
missing original is an error. Offline (i.e. helm template), lookups come back empty, so the
clones are rendered without data.
*/ -}}
{{- define "arkcase.trusts.copies" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}
  {{- $trusts := (include "arkcase.trusts" $ | fromYaml) -}}
  {{- range $type := (keys $trusts.copies | sortAlpha) }}
    {{- $kind := ((eq "secret" $type) | ternary "Secret" "ConfigMap") }}
    {{- $items := (get $trusts.copies $type) }}
    {{- range $copy := (keys $items | sortAlpha) }}
      {{- $src := (get $items $copy) }}
      {{- $obj := (lookup "v1" $kind $src.namespace $src.name) }}
      {{- if and (not $obj) (include "__arkcase.network-policy.online" $) }}
        {{- fail (printf "The %s %s/%s, linked to from global.trusts, doesn't exist" $kind $src.namespace $src.name) }}
      {{- end }}
---
# Clone of {{ $kind }} {{ $src.namespace }}/{{ $src.name }}
      {{- if not $obj }}
# (rendered offline: the original couldn't be read, so this clone holds no data)
      {{- end }}
apiVersion: v1
kind: {{ $kind }}
metadata:
  name: {{ $copy | quote }}
  namespace: {{ $.Release.Namespace | quote }}
  labels: {{- include "arkcase.labels" $ | nindent 4 }}
    {{- with ($.Values.labels).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
  annotations:
    {{- with ($.Values.annotations).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
      {{- $data := dict }}
      {{- $binaryData := dict }}
      {{- range $key := (get (get $trusts.links $type) $copy) }}
        {{- if (hasKey ($obj.data | default dict) $key) }}
          {{- $data = set $data $key (get $obj.data $key) }}
        {{- else if (hasKey ($obj.binaryData | default dict) $key) }}
          {{- $binaryData = set $binaryData $key (get $obj.binaryData $key) }}
        {{- end }}
      {{- end }}
      {{- if (eq "Secret" $kind) }}
type: Opaque
      {{- end }}
      {{- with $data }}
data: {{- toYaml . | nindent 2 }}
      {{- end }}
      {{- with $binaryData }}
binaryData: {{- toYaml . | nindent 2 }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end -}}
