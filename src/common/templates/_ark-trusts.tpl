{{- /*
Compute the name of the local copy of a secret or configMap that lives in another namespace.
Namespaces can't contain dots, so the first dot after the prefix unambiguously separates the
namespace from the resource name. Names too long for the API get truncated, plus a hash suffix.

Parameter: a dict with three keys:
             - ctx = the root context (either "." or "$")
             - name = the name of the source resource
             - namespace = the namespace of the source resource
*/ -}}
{{- define "__arkcase.trusts.copy-name" -}}
  {{- $name := (printf "%s-ssl-trust-%s.%s" $.ctx.Release.Name $.namespace $.name) -}}
  {{- if gt (len $name) 253 -}}
    {{- $hash := (printf "%s/%s" $.namespace $.name | sha256sum | trunc 10) -}}
    {{- $name = (printf "%s-%s" (regexReplaceAll "[-.]+$" (trunc 242 $name) "") $hash) -}}
  {{- end -}}
  {{- $name -}}
{{- end -}}

{{- /*
Parse a link of the form (secret|configMap)://name[@namespace]#key. If the namespace is given
and isn't the release's own namespace, the resource is copied into the release's namespace
(pods can't mount secrets or configMaps from other namespaces), so the link's name is that of
the copy, and "source" describes the original resource.

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - value = the link to parse
*/ -}}
{{- define "__arkcase.trusts.parse-link" -}}
  {{- $ctx := $.ctx -}}
  {{- $value := ($.value | toString) -}}
  {{- $link := (include "arkcase.tools.parseUrl" $value | fromYaml) -}}

  {{- $result := dict -}}
  {{- $type := ($link.scheme | lower) -}}
  {{- if has $type (list "secret" "configmap") -}}
    {{- $type = ((eq "secret" $type) | ternary $type "configMap") -}}

    {{- /* The URL parser would see name@namespace as userinfo@host, so split it ourselves */ -}}
    {{- $resource := (regexReplaceAll "^[^:/?#]+://([^/?#]*).*$" $value "${1}") -}}
    {{- $parts := (splitList "@" $resource) -}}
    {{- if gt (len $parts) 2 -}}
      {{- fail (printf "The resource [%s] must be of the form name[@namespace] (from [%s])" $resource $value) -}}
    {{- end -}}

    {{- $name := (first $parts) -}}
    {{- if not (include "arkcase.tools.checkHostname" $name) -}}
      {{- fail (printf "The resource name [%s] is not valid (from [%s])" $name $value) -}}
    {{- end -}}

    {{- $namespace := "" -}}
    {{- if eq 2 (len $parts) -}}
      {{- $namespace = (last $parts) -}}
      {{- if not (regexMatch "^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$" $namespace) -}}
        {{- fail (printf "The namespace [%s] is not valid (from [%s])" $namespace $value) -}}
      {{- end -}}
    {{- end -}}

    {{- $key := $link.fragment -}}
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
      {{- $copyName := (include "__arkcase.trusts.copy-name" (dict "ctx" $ctx "name" $name "namespace" $namespace)) -}}
      {{- $result = set $result "name" $copyName -}}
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
      {{- else if (regexMatch "^([^:/?#]+)://([^/?#]*)([^?#]*)([?]([^#]*))?(#(.*))?$" .) -}}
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
{{- end -}}

{{- /*
Render the local copies of the secrets and configMaps that trusts link to in other namespaces,
since pods can't mount those directly. Each copy holds only the linked keys that the original
has, and is refreshed on every install or upgrade. Offline (i.e. helm template), lookups come
back empty and no copies are rendered; online, a missing original is an error.
*/ -}}
{{- define "arkcase.trusts.copies" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}
  {{- $trusts := (include "arkcase.trusts" $ | fromYaml) -}}
  {{- $copies := ($trusts.copies | default dict) -}}
  {{- range $type := (keys $copies | sortAlpha) }}
    {{- $kind := ((eq "secret" $type) | ternary "Secret" "ConfigMap") }}
    {{- $items := (get $copies $type) }}
    {{- range $copy := (keys $items | sortAlpha) }}
      {{- $src := (get $items $copy) }}
      {{- $obj := (lookup "v1" $kind $src.namespace $src.name) }}
      {{- if not $obj }}
        {{- if (include "__arkcase.network-policy.online" $) }}
          {{- fail (printf "The %s %s/%s, linked to from global.trusts, doesn't exist" $kind $src.namespace $src.name) }}
        {{- end }}
        {{- continue }}
      {{- end }}
      {{- $srcData := ($obj.data | default dict) }}
      {{- $srcBinaryData := ($obj.binaryData | default dict) }}
      {{- $data := dict }}
      {{- $binaryData := dict }}
      {{- range $key := (get (get $trusts.links $type) $copy) }}
        {{- /* A key that doesn't exist is left out, just as it would be in the original */ -}}
        {{- if (hasKey $srcData $key) }}
          {{- $data = set $data $key (get $srcData $key) }}
        {{- else if (hasKey $srcBinaryData $key) }}
          {{- $binaryData = set $binaryData $key (get $srcBinaryData $key) }}
        {{- end }}
      {{- end }}
---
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
    arkcase.com/trust-source: {{ printf "%s/%s" $src.namespace $src.name | quote }}
    {{- with ($.Values.annotations).common }}
      {{- toYaml . | nindent 4 }}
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
