{{- /*
Return a map which contains the subsystem data map as required by other API calls:

   data:
     ctx: .ctx
     name: $subsystemName
     enabled: true|false

*/ -}}
{{- define "arkcase.subsystem" -}}
  {{- $ctx := $ -}}
  {{- $subsysName := "" -}}
  {{- $value := "" -}}
  {{- if (include "arkcase.isRootContext" $ctx) -}}
    {{- /* we're fine, we're auto-detecting */ -}}
  {{- else if (hasKey $ "ctx") -}}
    {{- $ctx = $.ctx -}}
    {{- if not (include "arkcase.isRootContext" $ctx) -}}
      {{- fail "Must provide the root context as the 'ctx' parameter" -}}
    {{- end -}}
    {{- if (hasKey $ "subsys") -}}
      {{- $subsysName = (get $ "subsys" | toString) -}}
    {{- end -}}
    {{- /* Does it also have a value specification? */ -}}
    {{- if (hasKey $ "value") -}}
      {{- $value = (get $ "value" | toString | required "The 'value' parameter may not be the empty string") -}}
    {{- end -}}
  {{- else -}}
    {{- fail "The provided dictionary must either be the root context, or contain both 'subsys' and 'ctx' parameters" -}}
  {{- end -}}

  {{- /* If we've not been given a subsystem name, we detect it */ -}}
  {{- if (empty $subsysName) -}}
    {{- if (hasKey $ctx.Values "arkcase-subsystem") -}}
      {{- $subsysName = get $ctx "arkcase-subsystem" -}}
    {{- else -}}
      {{- $subsysName = .Chart.Name -}}
      {{- $ctx = set $ctx "arkcase-subsystem" $subsysName -}}
    {{- end -}}
  {{- end -}}

  {{- /* Start structuring our return value */ -}}
  {{- $map := (dict "name" $subsysName) -}}

  {{- /* Cache the information */ -}}
  {{- $subsys := dict -}}
  {{- $cacheKey := "ArkCase-Subsystem" -}}
  {{- if (hasKey $ctx $cacheKey) -}}
    {{- $subsys = get $ctx $cacheKey -}}
  {{- else -}}
    {{- $crap := set $ctx $cacheKey $subsys -}}
  {{- end -}}

  {{- $data := dict -}}
  {{- if (hasKey $subsys $subsysName) -}}
    {{- /* Retrieve the cached data */ -}}
    {{- $data = get $subsys $subsysName -}}
  {{- else -}}
    {{- /* Set the "enabled" flag, which defaults to TRUE if it's not set */ -}}
    {{- $enabled := true -}}
    {{- $local := $ctx.Values -}}
    {{- $global := dig "subsys" $subsysName dict ($ctx.Values.global | default dict) -}}

    {{- range $m := (list $global $local) -}}
      {{- if or (not $m) (not (kindIs "map" $m)) -}}
        {{- continue -}}
      {{- end -}}

      {{- if not (hasKey $m "enabled") -}}
        {{- continue -}}
      {{- end -}}

      {{- $enabled = (not (empty (include "arkcase.toBoolean" $m.enabled))) -}}
      {{- break -}}
    {{- end -}}
    {{- $data = set $data "enabled" $enabled -}}

    {{- /* Cache the computed data */ -}}
    {{- $subsys = set $subsys $subsysName $data -}}
  {{- end -}}
  {{- $map = set $map "data" $data -}}

  {{- $map | toYaml -}}
{{- end -}}

{{- /*
Identify the subsystem being used

Parameter: "optional" (not used)
*/ -}}
{{- define "arkcase.subsystem.name" -}}
  {{- get (include "arkcase.subsystem" $ | fromYaml) "name" -}}
{{- end -}}

{{- /*
Check whether a subsystem is enabled for provisioning, but not for external service.

Parameter: either the root context (i.e. "." or "$"), or
           a dict with two keys:
             - ctx = the root context (either "." or "$")
             - subsystem = a string with the name of the subsystem to query
*/ -}}
{{- define "arkcase.subsystem.enabled" -}}
  {{- $map := (include "arkcase.subsystem" $ | fromYaml) -}}
  {{- $external := (not (empty (include "arkcase.subsystem.external" $))) -}}
  {{- if and $map.data.enabled (not $external) -}}
    {{- true -}}
  {{- end -}}
{{- end -}}

{{- /*
Check whether a subsystem is enabled for provisioning, or for external service.

Parameter: either the root context (i.e. "." or "$"), or
           a dict with two keys:
             - ctx = the root context (either "." or "$")
             - subsystem = a string with the name of the subsystem to query
*/ -}}
{{- define "arkcase.subsystem.enabledOrExternal" }}
  {{- $map := (include "arkcase.subsystem" $ | fromYaml) -}}
  {{- $external := (not (empty (include "arkcase.subsystem.external" $))) -}}
  {{- if or ($map.data.enabled) $external -}}
    {{- true -}}
  {{- end -}}
{{- end }}

{{- define "arkcase.subsystem.external" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- $ctx = $.ctx -}}
    {{- if not (include "arkcase.isRootContext" $ctx) -}}
      {{- fail "Must provide the root context ($ or .) as the 'ctx' parameter, or the only parameter" -}}
    {{- end -}}
  {{- end -}}

  {{- $conf := (include "arkcase.subsystem.conf" $ | fromYaml) -}}
  {{- if and $conf.external ($conf.external).enabled -}}
    {{- true -}}
  {{- end -}}
{{- end -}}

{{- define "arkcase.service.name" }}
  {{- include "arkcase.name" $ -}}
{{- end -}}

{{- define "arkcase.service.headless" }}
  {{- printf "%s-dns" (include "arkcase.service.name" $) -}}
{{- end -}}

{{- /*
Compute the model for a single service, as described by the work item produced by
arkcase.subsystem.service.models: its name (and headless name), type, ports, the
additional ingress declarations for its pods (ports the service doesn't publish), the
labels that select its pods, and whether it's provided externally. The result is
empty if the subsystem is neither enabled nor external.

This is the single source of truth for both the Service and the NetworkPolicy
declarations, so they can never disagree on the target pods or ports.

Parameter: a dict with these keys:
             - ctx = the root context (either "." or "$")
             - data = the service's configuration (ports, type, labels, etc.)
             - part = the part whose name the service is rendered for (may be empty)
             - targetPart = the part whose pods the service targets, if not the same (optional)
             - partNameOnly = name the service after the part alone (optional)
             - dnsOnly / noDns = render only the headless service / only the regular one (optional)
*/ -}}
{{- define "__arkcase.subsystem.service.model" -}}
  {{- $ctx := $.ctx -}}
  {{- $data := $.data -}}
  {{- $part := ($.part | default "" | toString) -}}
  {{- $targetPart := ($.targetPart | default "" | toString) -}}
  {{- $partNameOnly := (not (empty $.partNameOnly)) -}}

  {{- /* This is important for services that will target other parts */ -}}
  {{- $selectorCtx := (dict "ctx" $ctx "partname" ($targetPart | default $part)) -}}
  {{- $nameCtx := (dict "ctx" $ctx "partname" $part "partNameOnly" $partNameOnly) -}}

  {{- if (include "arkcase.subsystem.enabledOrExternal" $ctx) -}}
    {{- $external := (not (empty (include "arkcase.subsystem.external" $ctx ))) -}}
    {{- $ports := (coalesce $data.ports list) -}}
    {{- $type := (coalesce $data.type "ClusterIP") -}}
    {{- $enableDebug := false -}}
    {{- if (include "arkcase.toBoolean" $data.canDebug) -}}
      {{- $dev := (include "arkcase.dev" $ctx | fromYaml) -}}
      {{- $enableDebug = and (not (empty $dev)) (not (empty $dev.debug)) -}}
    {{- end -}}
    {{- if and (empty $ports) (not $external) -}}
      {{- fail (printf "No ports are defined for chart %s, and no external server was given" (include "common.name" $ctx)) -}}
    {{- end -}}
    {{- $name := (include "arkcase.name" (dict "ctx" $ctx "partname" $part)) -}}
    {{- $overrides := (include "arkcase.subsystem.service.global" $ctx | fromYaml) -}}
    {{- if hasKey $overrides $name -}}
      {{- $overrides = get $overrides $name -}}
    {{- else -}}
      {{- $overrides = dict -}}
    {{- end -}}
    {{- if and (hasKey $overrides "type") ($overrides.type) -}}
      {{- $type = $overrides.type -}}
    {{- end -}}
    {{-
      $model := dict
        "name" (include "arkcase.service.name" $nameCtx)
        "headless" (include "arkcase.service.headless" $nameCtx)
        "part" $part
        "targetPart" $targetPart
        "dnsOnly" (not (empty $.dnsOnly))
        "noDns" (not (empty $.noDns))
        "external" $external
        "type" $type
        "ports" $ports
        "ingress" ($data.ingress | default list)
        "enableDebug" $enableDebug
        "overrides" $overrides
        "labels" $data.labels
        "annotations" $data.annotations
        "selector" (include "arkcase.labels.matchLabels.service" $selectorCtx | fromYaml)
    -}}
    {{- $model | toYaml -}}
  {{- end -}}
{{- end -}}

{{- /*
The app chart's Ingress backends, for charts deployed without it: there are none. The app chart
defines the real arkcase.app.ingress.backends, which replaces this one (a parent chart's named
templates take precedence over its subcharts').

Parameter: the root context (either "." or "$")
*/ -}}
{{- define "arkcase.app.ingress.backends" -}}
  {{- list | toYaml -}}
{{- end -}}

{{- /*
Compute the annotations a Service gets because the release's Ingress routes to it (see
arkcase.app.ingress.backends). The Ingress' backends all speak HTTPS, but Traefik only infers it from
the Service's port (443, or a name starting with "https"), and only reads the scheme from the Service,
not the Ingress. Annotations given explicitly for the Service take precedence.

Parameter: a dict with these keys:
             - ctx = the root context (either "." or "$")
             - name = the name of the Service
             - given = a list of the annotation maps given explicitly for the Service
*/ -}}
{{- define "__arkcase.subsystem.service.ingress.annotations" -}}
  {{- $result := dict -}}
  {{- range $backend := (include "arkcase.app.ingress.backends" $.ctx | fromYamlArray) -}}
    {{- if (eq ($backend.name | toString) ($.name | toString)) -}}
      {{- $result = dict "traefik.ingress.kubernetes.io/service.serversscheme" "https" -}}
    {{- end -}}
  {{- end -}}
  {{- range $given := $.given -}}
    {{- range $key, $value := ($given | default dict) -}}
      {{- $result = unset $result $key -}}
    {{- end -}}
  {{- end -}}
  {{- $result | toYaml -}}
{{- end -}}

{{- define "arkcase.subsystem.service.render" -}}
  {{- $ctx := $.ctx -}}
  {{- $model := $.model -}}
  {{- if $model -}}
    {{- $selectorCtx := (dict "ctx" $ctx "partname" ($model.targetPart | default $model.part)) -}}
    {{- $dnsOnly := $model.dnsOnly -}}
    {{- $noDns := $model.noDns -}}
    {{- $external := $model.external -}}
    {{- $ports := $model.ports -}}
    {{- $type := $model.type -}}
    {{- $enableDebug := $model.enableDebug -}}
    {{- $overrides := $model.overrides -}}
    {{- $givenAnnotations := list $ctx.Values.annotations $model.annotations $overrides.annotations -}}
    {{- $serviceName := $model.name -}}
    {{- $headlessName := $model.headless -}}
    {{- if not $external -}}
      {{- if not $noDns -}}
---
#
# This headless service exists solely so we can look up our pods
# via DNS even when they're not yet ready, which is important in
# some clustering-related scenarios for discovery, etc ...
#
apiVersion: v1
kind: Service
metadata:
  name: {{ $headlessName | quote }}
  namespace: {{ $ctx.Release.Namespace | quote }}
  labels: {{- include "arkcase.labels" $ctx | nindent 4 }}
        {{- with $ctx.Values.labels }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
        {{- with $model.labels }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
        {{- with $overrides.labels }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
  annotations:
        {{- with $ctx.Values.annotations }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
        {{- with $model.annotations }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
        {{- with $overrides.annotations }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
        {{- with (include "__arkcase.subsystem.service.ingress.annotations" (dict "ctx" $ctx "name" $headlessName "given" $givenAnnotations) | fromYaml) }}
          {{- toYaml . | nindent 4 }}
        {{- end }}
spec:
  publishNotReadyAddresses: true
  type: "ClusterIP"
  clusterIP: "None"
  ports:
        {{- if (empty $ports) }}
          {{- fail (printf "There are no ports defined for the %s service" $serviceName) }}
        {{- end }}
        {{- $portOverrides := ($overrides.ports | default dict) -}}
        {{- range $ports }}
    - name: {{ (required "Port specifications must contain a name" .name) | quote }}
      protocol: {{ coalesce .protocol "TCP" }}
      port: {{ required (printf "Port [%s] doesn't have a port number" .name) .port }}
          {{- if .targetPort }}
      targetPort: {{ int .targetPort }}
          {{- end }}
        {{- end }}
  selector: {{- include "arkcase.labels.matchLabels.service" $selectorCtx | nindent 4 }}
      {{- end }}
    {{- end }}
    {{- if not $dnsOnly }}
---
apiVersion: v1
kind: Service
metadata:
  name: {{ $serviceName | quote }}
  namespace: {{ $ctx.Release.Namespace | quote }}
  labels: {{- include "arkcase.labels" $ctx | nindent 4 }}
      {{- with $ctx.Values.labels }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
      {{- with $model.labels }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
      {{- with $overrides.labels }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
  annotations:
      {{- with $ctx.Values.annotations }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
      {{- with $model.annotations }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
      {{- with $overrides.annotations }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
      {{- with (include "__arkcase.subsystem.service.ingress.annotations" (dict "ctx" $ctx "name" $serviceName "given" $givenAnnotations) | fromYaml) }}
        {{- toYaml . | nindent 4 }}
      {{- end }}
spec:
  publishNotReadyAddresses: false
      {{- if (not $external) }}
  # This is an internal service
  type: {{ coalesce $type "ClusterIP" }}
        {{- if (eq $type "LoadBalancer") }}
          {{- with $overrides.loadBalancerClass }}
  loadBalancerClass: {{ . | quote }}
          {{- end }}
          {{- with $overrides.loadBalancerIP }}
  loadBalancerIP: {{ . | quote }}
          {{- end }}
          {{- if (hasKey $overrides "allocateNodePorts") }}
  allocateLoadBalancerNodePorts: {{ $overrides.allocateNodePorts }}
          {{- end }}
        {{- end }}
  ports:
        {{- if (empty $ports) }}
          {{- fail (printf "There are no ports defined for the %s service" $serviceName) }}
        {{- end }}
        {{- $portOverrides := ($overrides.ports | default dict) -}}
        {{- range $ports }}
    - name: {{ (required "Port specifications must contain a name" .name) | quote }}
      protocol: {{ coalesce .protocol "TCP" }}
      port: {{ required (printf "Port [%s] doesn't have a port number" .name) .port }}
          {{- if .targetPort }}
      targetPort: {{ int .targetPort }}
          {{- end }}
          {{- if (eq $type "NodePort") }}
            {{- $nodePort := coalesce ((hasKey $portOverrides .name) | ternary (get $portOverrides .name) 0) (.nodePort | default 0) }}
            {{- if $nodePort }}
      nodePort: {{ int $nodePort }}
            {{- end }}
          {{- end }}
        {{- end }}
  selector: {{- include "arkcase.labels.matchLabels.service" $selectorCtx | nindent 4 }}
      {{- end }}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- define "arkcase.subsystem.service.parseType" -}}
  {{- $type := (kindIs "string" $) | ternary $ ($ | toString) | default "ClusterIP" | lower -}}
  {{- if or (eq "np" $type) (eq "nodeport" $type) -}}
    {{- $type = "NodePort" -}}
  {{- else if or (eq "lb" $type) (eq "loadbalancer" $type) -}}
    {{- $type = "LoadBalancer" -}}
  {{- else if or (eq "def" $type) (eq "default" $type) (eq "clusterip" $type) -}}
    {{- $type = "ClusterIP" -}}
  {{- else -}}
    {{- fail (printf "Unrecognized service type: [%s]" $) -}}
  {{- end -}}
  {{- $type -}}
{{- end -}}

{{- define "__arkcase.subsystem.service.global.compute" -}}
  {{- $ctx := $ }}
  {{- if hasKey $ "ctx" -}}
    {{- $ctx = $.ctx -}}
  {{- end -}}

  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "Incorrect context given - either submit the root context as the only parameter, or a 'ctx' parameter pointing to it" -}}
  {{- end -}}

  {{- $globalService := (($ctx.Values.global).service | default dict) -}}
  {{- if or (not $globalService) (not (kindIs "map" $globalService)) -}}
    {{- $globalService = dict -}}
  {{- end -}}

  {{- $result := dict -}}
  {{- range $name, $service := $globalService -}}
    {{- /* TODO: validate the name as a valid RFC-1123 hostname part */ -}}
    {{- $n := (include "arkcase.tools.hostnamePart" $name) -}}
    {{- if not $n -}}
      {{- fail (printf "The service name [%s] (in global.service) is not valid" $name) -}}
    {{- end -}}

    {{- $s := dict -}}
    {{- if (kindIs "string" $service) -}}
      {{- /* May only be one of: (NodePort|NP|LoadBalancer|LB|def|default|ClusterIP|"") */ -}}
      {{- $s = set $s "type" (include "arkcase.subsystem.service.parseType" $service) -}}
      {{- $s = set $s "ports" dict -}}
    {{- else if (kindIs "map" $service) -}}
      {{- $s = set $s "type" (include "arkcase.subsystem.service.parseType" ($service.type | default "")) -}}
      {{- if (eq "LoadBalancer" $s.type) -}}
        {{- $loadBalancerIP := ($service.loadBalancerIP | default "" | toString) -}}
        {{- if (include "arkcase.tools.checkIp" $loadBalancerIP) -}}
          {{- $s = set $s "loadBalancerIP" $loadBalancerIP -}}
        {{- else if $loadBalancerIP -}}
          {{- fail (printf "The value global.service.%s.loadBalancerIP is not valid: %s" $name $loadBalancerIP) -}}
        {{- end -}}

        {{- $loadBalancerClass := ($service.loadBalancerClass | default "" | toString) -}}
        {{- if (include "arkcase.tools.hostnamePart" $loadBalancerClass) -}}
          {{- $s = set $s "loadBalancerClass" $loadBalancerClass -}}
        {{- else if $loadBalancerClass -}}
          {{- fail (printf "The value global.service.%s.loadBalancerClass is not valid: %s" $name $loadBalancerClass) -}}
        {{- end -}}

        {{- if hasKey $service "allocateNodePorts" -}}
          {{- $allocateNodePorts := get $service "allocateNodePorts" -}}
          {{- if not (kindIs "bool" $allocateNodePorts) -}}
            {{- $allocateNodePorts = $allocateNodePorts | toString -}}
            {{- if or (eq "true" $allocateNodePorts) (eq "false" $allocateNodePorts) -}}
              {{- $allocateNodePorts = (eq "true" $allocateNodePorts) -}}
            {{- else -}}
              {{- fail (printf "The value global.service.%s.allocateNodePorts is not valid - must be either 'true' or 'false': [%s]" $name $allocateNodePorts) -}}
            {{- end -}}
          {{- end -}}
          {{- $s = set $s "allocateNodePorts" $allocateNodePorts -}}
        {{- end -}}
      {{- else if (eq "NodePort" $s.type) -}}
        {{- $ports := ($service.ports | default dict) -}}
        {{- if not (kindIs "map" $ports) -}}
          {{- $ports = dict -}}
        {{- end -}}
        {{- $finalPorts := dict -}}
        {{- range $port, $nodePort := $ports -}}
          {{- $p := (include "arkcase.tools.hostnamePart" $port) -}}
          {{- if not $p -}}
            {{- fail (printf "The port name [%s] in the value global.service.%s.ports is not valid" $port $name) -}}
          {{- end -}}
          {{- $np := ($nodePort | default "" | toString) -}}
          {{- if not (regexMatch "^[1-9][0-9]*$" $np) -}}
            {{- fail (printf "Invalid port number given for global.service.%s.ports.%s: [%s]" $name $port $nodePort) -}}
          {{- end -}}
          {{- $np = (atoi $np) -}}
          {{- if and $np (ge $np 1) (le $np 65535) -}}
            {{- $finalPorts = set $finalPorts $p $np -}}
          {{- else -}}
            {{- fail (printf "Invalid port number for global.service.%s.ports.%s - out of range [1..65535]: [%d]" $name $port $np) -}}
          {{- end -}}
        {{- end -}}
        {{- $s = set $s "ports" $finalPorts -}}
      {{- end -}}

      {{- if hasKey $service "labels" -}}
        {{- $labels := $service.labels -}}
        {{- if and $labels (not (kindIs "map" $labels)) -}}
          {{- fail (printf "The value global.service.%s.labels must be a map (it's a %s)" $name (kindOf $labels)) -}}
        {{- else if $labels -}}
          {{- $a := dict -}}
          {{- range $k, $v := $labels -}}
            {{- $a = set $a ($k | toString) ($v | toString) -}}
          {{- end -}}
          {{- $labels = $a -}}
        {{- else -}}
          {{- $labels = dict -}}
        {{- end -}}
        {{- $s = set $s "labels" $labels -}}
      {{- else -}}
        {{- $s = set $s "labels" dict -}}
      {{- end -}}

      {{- if hasKey $service "annotations" -}}
        {{- $annotations := $service.annotations -}}
        {{- if and $annotations (not (kindIs "map" $annotations)) -}}
          {{- fail (printf "The value global.service.%s.annotations must be a map (it's a %s)" $name (kindOf $annotations)) -}}
        {{- else if $annotations -}}
          {{- $a := dict -}}
          {{- range $k, $v := $annotations -}}
            {{- $a = set $a ($k | toString) ($v | toString) -}}
          {{- end -}}
          {{- $annotations = $a -}}
        {{- else -}}
          {{- $annotations = dict -}}
        {{- end -}}
        {{- $s = set $s "annotations" $annotations -}}
      {{- else -}}
        {{- $s = set $s "annotations" dict -}}
      {{- end -}}
    {{- else -}}
      {{- fail (printf "The value global.service.%s must be either a string or a map (%s)" $name (kindOf $service)) -}}
    {{- end -}}
    {{- /* add to the return value */ -}}
    {{- $result = set $result $n $s -}}
  {{- end -}}
  {{- $result | toYaml -}}
{{- end -}}

{{- define "arkcase.subsystem.service.global" -}}
  {{- $ctx := $ -}}
  {{- $args :=
    dict
      "ctx" $
      "template" "__arkcase.subsystem.service.global.compute"
  -}}
  {{- include "__arkcase.tools.getCachedValue" $args -}}
{{- end -}}

{{- /*
Compute the list of service models (see __arkcase.subsystem.service.model) for the services that
arkcase.subsystem.service renders for the given context. The list is empty if the subsystem isn't
enabled, or if the (part's) template has no service to render.

Parameter: the root context (i.e. "." or "$"), or a dict with the root context as 'ctx' and these
           optional keys:
             - partname = the part whose service configuration is to be rendered
             - part = the part whose name the services are rendered for (defaults to the part
               derived from the name of the template being rendered)
             - targetPart = the part whose pods the services target, if not the same
             - partNameOnly = name the services after the part alone
             - dnsOnly / noDns = render only the headless service / only the regular one
*/ -}}
{{- define "arkcase.subsystem.service.models" }}
  {{- $partname := (include "arkcase.part.name" $) -}}
  {{- $dnsOnly := false -}}
  {{- $noDns := false -}}
  {{- $partNameOnly := false -}}
  {{- $ctx := $ }}
  {{- if hasKey $ "ctx" -}}
    {{- $ctx = $.ctx -}}
    {{- if hasKey $ "partname" -}}
      {{- $partname = ($.partname | toString | lower) -}}
    {{- end -}}
    {{- $partNameOnly = (not (empty (include "arkcase.toBoolean" $.partNameOnly))) -}}
    {{- $dnsOnly = (not (empty (include "arkcase.toBoolean" $.dnsOnly))) -}}
    {{- $noDns = (not (empty (include "arkcase.toBoolean" $.noDns))) -}}
  {{- end -}}

  {{- if and $dnsOnly $noDns -}}
    {{- fail "The 'noDns' and 'dnsOnly' flags are mutually exclusive" -}}
  {{- end -}}

  {{- $targetPart := ($.targetPart | default "" | toString) -}}

  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "Incorrect context given - either submit the root context as the only parameter, or a 'ctx' parameter pointing to it" -}}
  {{- end -}}

  {{- /* The part whose name the services are rendered for: the template's, unless given explicitly */ -}}
  {{- $part := ((hasKey $ "part") | ternary ($.part | toString | lower) (include "arkcase.part.name" $ctx)) -}}

  {{- $models := list }}
  {{- if (include "arkcase.subsystem.enabled" $ctx) }}
    {{- /* Gather the global ports */ -}}
    {{- $service := pick $ctx.Values.service "ports" "ingress" "type" "probes" "canDebug" }}
    {{- $ports := list }}
    {{- if $service.ports }}
      {{- if not (kindIs "slice" $service.ports) }}
        {{- fail (printf "The declaration for .Values.service.ports must be a list of ports (maps) (%s)" (kindOf $service.ports)) }}
      {{- end }}
      {{- $ports = $service.ports }}
    {{- end }}

    {{- $parts := omit $ctx.Values.service "ports" "ingress" "type" "probes" "canDebug" }}

    {{- /* Render the work to be performed */ -}}
    {{- $work := list }}
    {{- if $partname }}
      {{- /* Render a single part as the global service, as necessary */ -}}
      {{- if hasKey $parts $partname }}
        {{- /* The single-part option supplants the global service */ -}}
        {{- $work = append $work (dict "ctx" $ctx "data" (get $parts $partname) "part" $part "targetPart" $targetPart "partNameOnly" $partNameOnly "dnsOnly" $dnsOnly "noDns" $noDns) }}
      {{- end }}
    {{- else }}
      {{- /* Render a global service with all the ports */ -}}
      {{- $data := pick $service "type" "canDebug" }}
      {{- $ingress := ($service.ingress | default list) }}
      {{- range $pn, $p := $parts -}}
        {{- $ports = concat $ports $p.ports -}}
        {{- $ingress = concat $ingress ($p.ingress | default list) -}}
      {{- end -}}
      {{- $data = set $data "ports" $ports }}
      {{- $data = set $data "ingress" $ingress }}
      {{- /* Add the work item */ -}}
      {{- $work = append $work (dict "ctx" $ctx "data" $data "part" $part "targetPart" $targetPart "partNameOnly" $partNameOnly "dnsOnly" $dnsOnly "noDns" $noDns) }}
    {{- end }}
    {{- range $w := $work }}
      {{- $model := (include "__arkcase.subsystem.service.model" $w | fromYaml) }}
      {{- if $model }}
        {{- $models = append $models $model }}
      {{- end }}
    {{- end }}
  {{- end }}
  {{- $models | toYaml }}
{{- end }}

{{- /*
Render subsystem service declarations based on whether an external host declaration is provided or not,
along with the network policies that govern access to the pods behind each (internal) service

Parameter: the root context (i.e. "." or "$"), or a dict with the root context as 'ctx' and the
           optional keys described in arkcase.subsystem.service.models
*/ -}}
{{- define "arkcase.subsystem.service" }}
  {{- $ctx := (hasKey $ "ctx" | ternary $.ctx $) -}}
  {{- range $model := (include "arkcase.subsystem.service.models" $ | fromYamlArray) }}
    {{- include "arkcase.subsystem.service.render" (dict "ctx" $ctx "model" $model) }}
    {{- include "arkcase.network-policy.service" (dict "ctx" $ctx "model" $model) }}
  {{- end }}
{{- end }}

{{- /*
Check to see if a given probe specification is valid. For a probe to be valid it must contain
exactly one of the exec, grpc, httpGet, or tcpSocket specifications. If more than one is contained,
the template will be failed to notify of the issue.

This template should be invoked with a reference to the map describing the probe as the argument.

*/ -}}
{{- define "arkcase.subsystem.probeIsValid" -}}
  {{- $valid := list -}}
  {{- with .exec -}}
    {{- if .command -}}
      {{- $valid = (append $valid "exec") -}}
    {{- end -}}
  {{- end -}}
  {{- with .grpc -}}
    {{- if .port -}}
      {{- $valid = (append $valid "grpc") -}}
    {{- end -}}
  {{- end -}}
  {{- with .httpGet -}}
    {{- if or .port .path -}}
      {{- $valid = (append $valid "httpGet") -}}
    {{- end -}}
  {{- end -}}
  {{- with .tcpSocket -}}
    {{- if .port -}}
      {{- $valid = (append $valid "tcpSocket") -}}
    {{- end -}}
  {{- end -}}
  {{- if $valid -}}
    {{- if eq (len $valid) 1 -}}
      {{- true -}}
    {{- else -}}
      {{- fail (printf "Invalid probe specification - multiple probe modes specified: %s" (toString $valid)) -}}
    {{- end -}}
  {{- end -}}
{{- end -}}

{{- /*
Render container port declarations based on what's declared in the values file. Probes will also be rendered if enabled.

Parameter: the root context (i.e. "." or "$"), or a map which descibes the ports and probes
*/ -}}
{{- define "arkcase.subsystem.ports" }}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- $ctx = $.ctx -}}
    {{- if not (include "arkcase.isRootContext" $ctx) -}}
      {{- fail "Incorrect context given - either submit the root context as the only parameter, or a 'ctx' parameter pointing to it" -}}
    {{- end -}}
  {{- end -}}

  {{- $service := pick $ctx.Values.service "ports" "ingress" "type" "probes" "external" -}}
  {{- $parts := omit $ctx.Values.service "ports" "ingress" "type" "probes" "external" }}

  {{- $partname := ((not (empty ($.name))) | ternary ($.name | toString) (include "arkcase.part.name" $ctx)) -}}
  {{- if $partname -}}
    {{- $service = (hasKey $parts $partname) | ternary (get $parts $partname) dict -}}
  {{- else -}}
    {{- $ports := $service.ports | default list -}}
    {{- range $partname, $p := $parts -}}
      {{- $ports = concat $ports $p.ports -}}
    {{- end -}}
    {{- $service = set $service "ports" $ports -}}
  {{- end -}}

  {{- with $service }}
    {{- with .ports -}}
ports:
      {{- range . }}
  - name: {{ (required "Port specifications must contain a name" .name) | quote }}
    protocol: {{ coalesce .protocol "TCP" }}
    containerPort: {{ required (printf "Port [%s] doesn't have a port number (targetPort: or port:)" .name) (.targetPort | default .port) }}
      {{- end }}
    {{- end }}
    {{- $probes := (coalesce .probes dict) }}
    {{- $commonBase := omit (coalesce $probes.spec dict) "httpGet" "grpc" "tcpSocket" "exec" -}}
    {{- $commonTask := pick (coalesce $probes.spec dict) "httpGet" "grpc" "tcpSocket" "exec" -}}
    {{- $startup := (coalesce $probes.startup dict) }}
    {{- $readiness := (coalesce $probes.readiness dict) }}
    {{- $liveness := (coalesce $probes.liveness dict) }}
    {{- if or ($probes.enabled) (not (hasKey $probes "enabled")) }}
      {{- if or ($startup.enabled) (not (hasKey $startup "enabled")) -}}
        {{- $base := omit $startup "httpGet" "grpc" "tcpSocket" "exec" -}}
        {{- $task := pick $startup "httpGet" "grpc" "tcpSocket" "exec" -}}
        {{- with (merge $base $commonBase ((empty $task) | ternary $commonTask $task)) -}}
          {{- if (include "arkcase.subsystem.probeIsValid" .) }}
startupProbe: {{- (omit . "enabled") | toYaml | nindent 2 }}
          {{- end -}}
        {{- end }}
      {{- end }}
      {{- if or ($readiness.enabled) (not (hasKey $readiness "enabled")) -}}
        {{- $base := omit $readiness "httpGet" "grpc" "tcpSocket" "exec" -}}
        {{- $task := pick $readiness "httpGet" "grpc" "tcpSocket" "exec" -}}
        {{- with (merge $base $commonBase ((empty $task) | ternary $commonTask $task)) -}}
          {{- if (include "arkcase.subsystem.probeIsValid" .) }}
readinessProbe: {{- (omit . "enabled") | toYaml | nindent 2 }}
          {{- end }}
        {{- end }}
      {{- end }}
      {{- if or ($liveness.enabled) (not (hasKey $liveness "enabled")) -}}
        {{- $base := omit $liveness "httpGet" "grpc" "tcpSocket" "exec" -}}
        {{- $task := pick $liveness "httpGet" "grpc" "tcpSocket" "exec" -}}
        {{- with (merge $base $commonBase ((empty $task) | ternary $commonTask $task)) -}}
          {{- if (include "arkcase.subsystem.probeIsValid" .) }}
livenessProbe: {{- (omit . "enabled") | toYaml | nindent 2 }}
          {{- end }}
        {{- end }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end }}

{{- /*
Render an ingress port declaration based on what's provided as parameters. Will only be rendered if the subsystem in question is enabled or external.

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - subsystem = a string with the name of the subsystem to query
             - port = the port number that the ingress will be pointed to
*/ -}}
{{- define "arkcase.subsystem.ingressPath" -}}
  {{- $ctx := ($.ctx | required "Must provide a 'ctx' parameter with the root context") -}}
  {{- $subsys := ($.subsys | required "Must provide a 'subsystem' parameter with the name of the subsystem to render") -}}
  {{- $port := ((int $.port) | required "Must provide a 'port' parameter with the port number for the service") -}}
  {{- if (include "arkcase.subsystem.enabledOrExternal" (dict "ctx" $ctx "subsys" $subsys)) -}}
- pathType: Prefix
  path: {{ printf "/%s" $subsys | quote }}
  backend:
    service:
      name: {{ $subsys | quote }}
      port:
        number: {{ $port }}
  {{- end }}
{{- end -}}

{{- define "arkcase.subsystem.settings" -}}
  {{- $ctx := $ -}}
  {{- $subsys := "" -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- $ctx = $.ctx -}}
    {{- if not (include "arkcase.isRootContext" $ctx) -}}
      {{- fail "The root context (. or $) must be provied as either the only parameter, or the 'ctx' parameter" -}}
    {{- end -}}
    {{- $subsys = ($.subsys | toString | default "") -}}
  {{- end -}}

  {{- $this := (include "arkcase.subsystem.name" $ctx) -}}
  {{- $subsys = ($subsys | default $this) -}}

  {{- $global := (dig "subsys" $subsys "settings" "" ($ctx.Values.global | default dict) | default dict) -}}
  {{- if not (kindIs "map" $global) -}}
    {{- $global = dict -}}
  {{- end -}}

  {{- $local := dict -}}
  {{- if (eq $this $subsys) -}}
    {{- $local = $ctx.Values.configuration -}}
    {{- if not (kindIs "map" $local) -}}
      {{- $local = dict -}}
    {{- end -}}
  {{- end -}}

  {{- merge $global $local | toYaml -}}
{{- end -}}
