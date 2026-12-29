{{- define "arkcase.cluster.info.rules" -}}
  {{- /* Find the chart's own clustering rules */ -}}

  {{- $rules := (.Files.Get "clustering.yaml" | fromYaml) -}}
  {{- if (not (kindIs "map" $rules)) -}}
    {{- $rules = dict -}}
  {{- end -}}

  {{- $result := dict -}}
  {{- $result = set $result "supported" ((hasKey $rules "supported") | ternary (not (empty (include "arkcase.toBoolean" $rules.supported))) true) -}}

  {{- $replicas := dict "min" 1 "def" 1 "max" 1 -}}
  {{- if $result.supported -}}
    {{- $replicas = dict "min" 1 "def" 2 "max" 0 -}}
    {{- if (hasKey $rules "replicas") -}}
      {{- $replicas = ($rules.replicas | default dict) -}}

      {{- $min := 1 -}}
      {{- if (hasKey $replicas "min") -}}
        {{- $min = ($replicas.min | default 1 | toString) -}}
        {{- $min = (regexMatch "^[1-9][0-9]*$" $min | ternary ($min | atoi | int) 1 | int) -}}
      {{- end -}}

      {{- $def := 0 -}}
      {{- if (hasKey $replicas "def") -}}
        {{- $def = ($replicas.def | default 2 | toString) -}}
        {{- $def = (regexMatch "^[1-9][0-9]*$" $def | ternary ($def | atoi | int) 2 | int) -}}
        {{- $def = (eq $def 0 | ternary $def (max $def $min)) -}}
      {{- end -}}

      {{- $max := 0 -}}
      {{- if (hasKey $replicas "max") -}}
        {{- $max = ($replicas.max | default 0 | toString) -}}
        {{- $max = (regexMatch "^[1-9][0-9]*$" $max | ternary ($max | atoi | int) 0 | int) -}}
        {{- $max = (eq $max 0 | ternary $max (max $max $min)) -}}
      {{- end -}}

      {{- $replicas = dict "min" $min "def" $def "max" $max -}}
    {{- end -}}
  {{- end -}}
  {{- $result = set $result "replicas" $replicas -}}

  {{- /* Set/sanitize the general "chroot" value */ -}}
  {{- $result = set $result "chroot" ($rules.chroot | default "" | toString) -}}

  {{- $result | toYaml -}}
{{- end -}}

{{- define "__arkcase.cluster.info.compute" -}}
  {{- $global := dict -}}

  {{- /* First, find the "global" values */ -}}
  {{- if hasKey $.Values "global" -}}
    {{- $g := $.Values.global -}}
    {{- if (kindIs "map" $g) -}}
      {{- $global = $g -}}
    {{- end -}}
  {{- end -}}

  {{- /* Next, find the "global.cluster" value */ -}}
  {{- $cluster := dict -}}
  {{- if hasKey $global "cluster" -}}
    {{- $c := $global.cluster -}}
    {{- if (kindIs "map" $c) -}}
      {{- $cluster = $c -}}
    {{- else -}}
      {{- /* If "global.cluster" isn't a map, it may only be the word "true" or "false" */ -}}
      {{- $cluster = dict "enabled" $c -}}
    {{- end -}}
  {{- end -}}

  {{- /* Set/sanitize the general "enabled" value */ -}}
  {{- $cluster = set $cluster "enabled" (hasKey $cluster "enabled" | ternary (not (empty (include "arkcase.toBoolean" $cluster.enabled))) false) -}}

  {{- /* Set/sanitize the general "onePerHost" value */ -}}
  {{- $cluster = set $cluster "onePerHost" ((hasKey $cluster "onePerHost") | ternary (not (empty (include "arkcase.toBoolean" $cluster.onePerHost))) false) -}}

  {{- $subsystems := omit $cluster "enabled" "onePerHost" "replicas" "chroot" -}}
  {{- $cluster = pick $cluster "enabled" "onePerHost" "replicas" "chroot" -}}

  {{- /* Sanitize the maps for each subsystem */ -}}
  {{- range $k, $v := $subsystems -}}

    {{- /* Can't use a list here */ -}}
    {{- if (kindIs "slice" $v) -}}
      {{- fail (printf "The cluster configuration value global.cluster.%s may not be a list" $k) -}}
    {{- end -}}

    {{- /* Support both map format, and a scalar value */ -}}
    {{- $m := dict -}}
    {{- if (kindIs "map" $v) -}}
      {{- $m = pick $v "enabled" "onePerHost" "replicas" -}}
    {{- else -}}
      {{- /* if it's a short syntax, then it can either be "true", "false", or the replica count */ -}}
      {{- $v = $v | toString -}}
      {{- if (regexMatch "^[1-9][0-9]*$" $v) -}}
        {{- /* If it's a number, it's the replica count we want (min == 1) */ -}}
        {{- $v = (atoi $v | int) -}}
        {{- $m = set $m "replicas" (max $v 1) -}}
        {{- $m = set $m "enabled" true -}}
      {{- else -}}
        {{- /* If it's not a number, it's parsed as a boolean value and used as "enabled" */ -}}
        {{- $m = set $m "enabled" (not (empty (include "arkcase.toBoolean" $v))) -}}
      {{- end -}}
    {{- end -}}

    {{- /* Sanitize the "onePerHost" flag */ -}}
    {{- $m = set $m "onePerHost" ((hasKey $m "onePerHost") | ternary (not (empty (include "arkcase.toBoolean" $m.onePerHost))) $cluster.onePerHost) -}}

    {{- /* Sanitize the "enabled" flag */ -}}
    {{- $m = set $m "enabled" ((hasKey $m "enabled") | ternary (not (empty (include "arkcase.toBoolean" $m.enabled))) $cluster.enabled) -}}

    {{- /* Sanitize the "replicas" count */ -}}
    {{- $replicas := 2 -}}
    {{- if $m.enabled -}}
      {{- if hasKey $m "replicas" -}}
        {{- $replicas = ($m.replicas | toString) -}}
        {{- if not (regexMatch "^[1-9][0-9]*$" $replicas) -}}
          {{- fail (printf "The replica count for global.cluster.%s is not valid: [%s] is not a valid number" $k $replicas) -}}
        {{- end -}}
        {{- $replicas = (atoi $replicas | int) -}}
      {{- end -}}
    {{- else -}}
      {{- /* If not enabled mode, we will only deploy one replica */ -}}
      {{- $replicas = 1 -}}
    {{- end -}}
    {{- $m = set $m "replicas" $replicas -}}

    {{- $cluster = set $cluster $k $m -}}
  {{- end -}}
  {{- $cluster | toYaml -}}
{{- end -}}

{{- define "arkcase.cluster.info" -}}
  {{- $args :=
    dict
      "ctx" $
      "template" "__arkcase.cluster.info.compute"
  -}}
  {{- include "__arkcase.tools.getCachedValue" $args -}}
{{- end -}}

{{- define "arkcase.cluster" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter value must be the root context" -}}
  {{- end -}}

  {{- $subsys := (include "arkcase.name" $) -}}
  {{- $rules := (include "arkcase.cluster.info.rules" $ | fromYaml) -}}
  {{- $cluster := dict "enabled" false "onePerHost" false "replicas" 1 "chroot" ($rules.chroot | default $subsys) -}}
  {{- if $rules.supported -}}
    {{- $info := (include "arkcase.cluster.info" $ | fromYaml) -}}
    {{- if and $info (hasKey $info $subsys) -}}
      {{- $info = get $info $subsys -}}
    {{- else -}}
      {{- $info = merge (dict "replicas" ($rules.replicas.def | int)) (pick $info "enabled" "onePerHost" "chroot") -}}
    {{- end -}}

    {{- $info = set $info "chroot" ($info.chroot | default $cluster.chroot) -}}

    {{- /* apply the rules */ -}}
    {{- $replicas := 1 -}}
    {{- if $info.enabled -}}
      {{- $replicas = (max ($info.replicas | int) ($rules.replicas.min | int)) -}}
      {{- $replicas = (le ($rules.replicas.max | int) 0 | ternary $replicas (min ($rules.replicas.max | int) $replicas)) -}}
    {{- end -}}
    {{- $cluster = set $info "replicas" $replicas -}}
  {{- end -}}
  {{- $cluster | toYaml -}}
{{- end -}}

{{- define "arkcase.cluster.env" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The only parameter value must be the root context" -}}
  {{- end -}}

  {{- $cluster := (include "arkcase.cluster" $ctx | fromYaml) -}}
  {{- if $cluster -}}
    {{- $subsys := (include "arkcase.subsystem.name" $ctx) -}}

    {{- $chroot := ($cluster.chroot | default "" | toString) -}}
    {{- $secretKey := "ZK_HOST" -}}
    {{- if $chroot -}}
      {{- $version := $ctx.Chart.AppVersion -}}
      {{- $versionParts := (splitList "." $version) -}}
      {{- $major := first $versionParts -}}
      {{- $minor := join "." (slice $versionParts 0 2) -}}
      {{- $data := dict "subsys" $subsys "major" $major "minor" $minor "version" $version -}}
      {{- $chroot = (tpl $chroot $data) -}}
      {{- $chroot = regexReplaceAll "/+" $chroot "/" -}}
      {{- $chroot = regexReplaceAll "/$" $chroot "" -}}
      {{- $chroot = regexReplaceAll "^/" $chroot "" -}}
      {{- $chroot = (printf "/%s/%s" $ctx.Release.Namespace ($chroot | default $subsys)) -}}
      {{- $secretKey = "ZK_HOST_BASE" -}}
    {{- end -}}
    {{- include "arkcase.subsystem-access.env" (dict "ctx" $ctx "subsys" "zookeeper" "key" "zkHost" "name" $secretKey) | nindent 0 }}
    {{- include "arkcase.subsystem-access.env" (dict "ctx" $ctx "subsys" "zookeeper" "key" "zkQuerySvc" "name" "ZK_QUERY_SVC") | nindent 0 }}
    {{- if $chroot }}
- name: ZK_HOST
  value: {{ printf "$(%s)%s" $secretKey $chroot | quote }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- define "__arkcase.cluster.tomcat.label-name" -}}
arkcase.com/tomcat-cluster-name
{{- end -}}

{{- define "arkcase.cluster.tomcat.label" -}}
  {{- $name := ($ | toString | required "The cluster name may not be an empty string") -}}
  {{- $regex := "^[a-zA-Z0-9]([-a-zA-Z0-9_.]{0,61}[a-zA-Z0-9])?$" -}}
  {{- if not (regexMatch $regex $name) -}}
    {{- fail (printf "The cluster name [%s] is not valid - it must match the regular expression /%s/" $name $regex) -}}
  {{- end -}}
{{ include "__arkcase.cluster.tomcat.label-name" $ }}: {{ $name | quote }}
{{- end -}}

{{- define "arkcase.cluster.tomcat.env" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter 'ctx' must be the root context" -}}
  {{- end -}}
  {{- $result := list -}}
  {{- $matchLabels := (include "arkcase.labels.matchLabels" $ | fromYaml) -}}
  {{- range $k, $v := $matchLabels -}}
    {{- $result = append $result (printf "%s=%s" $k $v) -}}
  {{- end -}}
  {{- /* Without a part label, we'd also match the pods for all the other parts (i.e. core would match the portal) */ -}}
  {{- $partLabel := "app.kubernetes.io/part" -}}
  {{- if and $result (not (hasKey $matchLabels $partLabel)) -}}
    {{- $result = append $result (printf "!%s" $partLabel) -}}
  {{- end -}}
  {{- if $result }}
    {{- $name := $.name | toString | required "Must provide a non-empty cluster name" -}}
- name: KUBERNETES_LABELS
  value: {{ printf "%s=%s" (include "__arkcase.cluster.tomcat.label-name" $) $name | quote }}
- name: KUBERNETES_SERVICE
  value: {{ include "arkcase.service.name" $ | quote }}
- name: KUBERNETES_SERVICE_HEADLESS
  value: {{ include "arkcase.service.headless" $ | quote }}
{{- end -}}

{{- define "arkcase.cluster.statefulUpdateStrategy" -}}
  {{- if not (include "arkcase.isRootContext" $) -}}
    {{- fail "The parameter value must be the root context" -}}
  {{- end -}}
  {{- $type := ($.Values.updateStrategy | default "" | toString | default "RollingUpdate") -}}
type: {{ $type | quote }}
{{- end -}}

{{- define "arkcase.cluster.discovery.env" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter 'ctx' must be the root context" -}}
  {{- end -}}

  {{- $dnsPort := ($.port | toString | required "Must provide the name of the DNS port to search for") -}}
  {{- $dnsService := ($.service | default (include "arkcase.service.headless" $ctx)) -}}

- name: DNS_NAMESPACE
  value: {{ $ctx.Release.Namespace | quote }}
- name: DNS_SERVICE
  value: {{ $dnsService | quote }}
- name: DNS_PORT
  value: {{ $dnsPort | quote }}
{{- end -}}
