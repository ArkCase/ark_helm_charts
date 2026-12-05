{{- /*
Render the PodDisruptionBudget for the pods of the workload (or workload part) being rendered, so
a node drain never takes down more of them at once than the service can do without:

  * services that need a majority of their pods to work (quorum: i.e. ZooKeeper) keep at least
    51% of them available. Kubernetes rounds it up, so that's always a majority (2 of 3, 3 of 4,
    3 of 5, ...) regardless of the replica count
  * any other service may lose up to 50% of its pods (also rounded up: 1 of 2, 2 of 3, 2 of 4)
  * pods that aren't ready may always be evicted (unhealthyPodEvictionPolicy: AlwaysAllow), so a
    pod that can't start never blocks a drain

Workloads with a single replica get no budget at all: there's nothing to keep available, and it
would only block drains. The budget selects only the workload's own pods (never its test pods,
which would make Kubernetes give up on computing it), and bears the same labels as the workload.

The budgets may be disabled altogether via global.podDisruptionBudget.enabled, or per chart via
podDisruptionBudget.enabled, and the chart may replace the budget via podDisruptionBudget.minAvailable
or podDisruptionBudget.maxUnavailable (only one of them, as a number or a percentage). Each of these
settings may also be given for a single part of the chart, under podDisruptionBudget.${part}.

Parameter: a dict with these keys:
             - ctx = the root context (either "." or "$")
             - replicas = the workload's replica count
             - quorum = (optional) true if the service needs a majority of its pods to work
             - budget = (optional) the default budget, as a map with either minAvailable or
                        maxUnavailable (i.e. one computed for the service), instead of the above
*/ -}}
{{- define "arkcase.pdb" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The 'ctx' parameter must be the root context (. or $)" -}}
  {{- end -}}
  {{- $replicas := ($.replicas | toString | atoi) -}}

  {{- /* The global switch: a map with an "enabled" flag, or just the flag */ -}}
  {{- $global := (($ctx.Values.global | default dict).podDisruptionBudget) -}}
  {{- if (kindIs "map" $global) -}}
    {{- $global = (hasKey $global "enabled" | ternary $global.enabled true) -}}
  {{- else if (kindIs "invalid" $global) -}}
    {{- $global = true -}}
  {{- end -}}

  {{- /* The chart's settings, overridden by the part's own (if any) */ -}}
  {{- $conf := ($ctx.Values.podDisruptionBudget | default dict) -}}
  {{- if not (kindIs "map" $conf) -}}
    {{- $conf = dict "enabled" $conf -}}
  {{- end -}}
  {{- $where := (printf "podDisruptionBudget (chart %s)" $ctx.Chart.Name) -}}
  {{- $part := (include "arkcase.part.name" $ctx) -}}
  {{- $partConf := (get $conf ($part | default "")) -}}
  {{- $conf = (pick $conf "enabled" "minAvailable" "maxUnavailable") -}}
  {{- if and $part (kindIs "map" $partConf) -}}
    {{- $partConf = (pick $partConf "enabled" "minAvailable" "maxUnavailable") -}}
    {{- if (pick $partConf "minAvailable" "maxUnavailable") -}}
      {{- /* The part's own budget replaces the chart's */ -}}
      {{- $conf = (omit $conf "minAvailable" "maxUnavailable") -}}
      {{- $where = (printf "podDisruptionBudget.%s (chart %s)" $part $ctx.Chart.Name) -}}
    {{- end -}}
    {{- $conf = merge $partConf $conf -}}
  {{- end -}}
  {{- $enabled := (hasKey $conf "enabled" | ternary $conf.enabled true) -}}

  {{- if and (include "arkcase.toBoolean" $global) (include "arkcase.toBoolean" $enabled) (gt $replicas 1) -}}
    {{- $budget := dict -}}
    {{- $given := (pick $conf "minAvailable" "maxUnavailable") -}}
    {{- if (gt (len $given) 1) -}}
      {{- fail (printf "The %s settings may give either minAvailable or maxUnavailable, not both" $where) -}}
    {{- else if $given -}}
      {{- range $k, $v := $given -}}
        {{- $v = ($v | toString) -}}
        {{- if (regexMatch "^[0-9]+$" $v) -}}
          {{- $budget = dict $k (atoi $v) -}}
        {{- else if (regexMatch "^([0-9]|[1-9][0-9]|100)%$" $v) -}}
          {{- $budget = dict $k $v -}}
        {{- else -}}
          {{- fail (printf "The value %s in %s must be a number, or a percentage (%s)" $k $where $v) -}}
        {{- end -}}
      {{- end -}}
    {{- else if $.budget -}}
      {{- $budget = $.budget -}}
    {{- else if $.quorum -}}
      {{- $budget = dict "minAvailable" "51%" -}}
    {{- else -}}
      {{- $budget = dict "maxUnavailable" "50%" -}}
    {{- end }}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata:
  name: {{ include "arkcase.fullname" $ctx | quote }}
  namespace: {{ $ctx.Release.Namespace | quote }}
  labels: {{- include "arkcase.labels" $ctx | nindent 4 }}
    {{- with (include "arkcase.values" (dict "ctx" $ctx "base" "labels") | fromYaml) }}
      {{- toYaml .value | nindent 4 }}
    {{- end }}
  annotations:
    {{- with (include "arkcase.values" (dict "ctx" $ctx "base" "annotations") | fromYaml) }}
      {{- toYaml .value | nindent 4 }}
    {{- end }}
spec: {{- toYaml $budget | nindent 2 }}
  unhealthyPodEvictionPolicy: "AlwaysAllow"
  selector:
    matchLabels: {{- include "arkcase.labels.matchLabels" $ctx | nindent 6 }}
      arkcase.com/task: "work"
  {{- end }}
{{- end -}}
