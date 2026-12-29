{{- define "arkcase.app.image.artifacts" -}}
  {{- $imageName := "artifacts" -}}
  {{- $portal := (include "arkcase.portal" $.ctx | fromYaml) -}}
  {{- if $portal -}}
    {{- $imageName = (printf "%s-%s" $imageName $portal.containerSuffix) -}}
  {{- end -}}
  {{- $param := (merge (dict "name" $imageName) $) -}}
  {{- include "arkcase.image" $param }}
{{- end -}}

{{- define "arkcase.artifacts.external" -}}
  {{- $url := (include "arkcase.tools.conf" (dict "ctx" $ "value" "app-artifacts.url" "detailed" true) | fromYaml) -}}
  {{- if or (and $url $url.global) -}}
    {{- true -}}
  {{- end -}}
{{- end -}}

{{- define "arkcase.app.issuerByDomain" -}}
  {{- $domain := (. | toString) -}}
  {{- $elements := (splitList "." $domain | compact) -}}
  {{- if (lt (len $elements) 2) -}}
    {{- fail (printf "Insufficient domain components in domain [%s] - must have at least 2" $domain) -}}
  {{- end -}}
  {{- /* Here we use reverse so we can grab the first two elements, and then flip them again */ -}}
  {{- slice (reverse $elements) 0 2 | reverse | join "-" -}}
{{- end -}}

{{- define "arkcase.app.ingress.sanitize-modules" -}}
  {{- $ingress := ($ | default dict) -}}
  {{- $entries := dict -}}
  {{- $hasPrivate := false -}}
  {{- if and $ingress $ingress.modules -}}
    {{- range $module, $mode := ((kindIs "map" $ingress.modules) | ternary $ingress.modules dict) -}}
      {{ if (not (include "arkcase.tools.hostnamePart" $module)) -}}
        {{- continue -}}
      {{- end -}}
      {{- $mode = ($mode | toString | default "off" | lower) -}}
      {{- if (eq "true" $mode) -}}
        {{- $mode = "public" -}}
      {{- end -}}
      {{- if or (eq "public" $mode) (eq "private" $mode) -}}
        {{- $entries = set $entries $module $mode -}}
        {{- $hasPrivate = (or $hasPrivate (eq "private" $mode)) -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- dict "private" $hasPrivate "entries" $entries | toYaml -}}
{{- end -}}

{{- define "arkcase.app.ingress.sanitize-cloud" -}}
  {{- $ctx := $.ctx -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The 'ctx' parameter given must be the root context (. or $)" -}}
  {{- end -}}

  {{- $baseUrl := $.baseUrl -}}
  {{- if or (not $baseUrl) (not (kindIs "map" $baseUrl)) -}}
    {{- fail "Must provide the parsed-out base URL object as the baseUrl parameter" -}}
  {{- end -}}

  {{- $ingress := ($.ingress | default dict) -}}
  {{- $result := dict -}}

  {{- /* First, set the basic stuff that overrides everything else */ -}}
  {{- if $ingress.className -}}
    {{- $result = set $result "className" $ingress.className -}}
  {{- end -}}
  {{- $result = set $result "labels" ((kindIs "map" $ingress.labels) | ternary $ingress.labels dict) -}}
  {{- $result = set $result "annotations" ((kindIs "map" $ingress.annotations) | ternary $ingress.annotations dict) -}}

  {{- /* Now check to see if we have any special cloud stuff */ -}}
  {{- /* (we ALWAYS have cloud stuff - even if it's just "default" */ -}}
  {{- $defaultCloud := (dict "type" "default") -}}

  {{- $cloud := dict -}}
  {{- if (hasKey $ingress "cloud") -}}
    {{- /* No backwards compatibility applicable */ -}}
    {{- $cloud = $ingress.cloud -}}
  {{- else if (include "arkcase.toBoolean" (get $ingress "ai5-rancher")) -}}
    {{- /* Provide a little backwards compatibility */ -}}
    {{- $hostname := $baseUrl.hostname -}}
    {{- if (hasKey $ingress "ai5-hostname") -}}
      {{- $hostname = (get $ingress "ai5-hostname" | toString) -}}
    {{- end -}}
    {{- $cloud = dict "type" "ai5" "ai5" (dict "public" (ne $hostname $baseUrl.hostname)) -}}
  {{- end -}}

  {{- /* Make sure the $cloud map has the expected form */ -}}
  {{- if not (kindIs "map" $cloud) -}}
    {{- if not (kindIs "string" $cloud) -}}
      {{- fail (printf "The ingress's cloud specification may be a string or a map, but not a %s: [%s]" (kindOf $cloud) $cloud) -}}
    {{- end -}}
    {{- $cloud = dict "type" $cloud -}}
  {{- end -}}
  {{- $cloud = merge $cloud $defaultCloud -}}

  {{- /* Get the specific cloud configurations from the values file */ -}}
  {{- $cloudType := $cloud.type -}}
  {{- $cloud = ((hasKey $cloud $cloudType) | ternary (get $cloud $cloudType) dict) -}}
  {{- if not (kindIs "map" $cloud) -}}
    {{- $cloud = dict -}}
  {{- end -}}

  {{- /* Get the general cloud configurations from the chart support */ -}}
  {{- $cloudSettings := ($ctx.Files.Get "clouds.yaml" | fromYaml | default dict) -}}
  {{- if $cloudSettings -}}
    {{- if not (hasKey $cloudSettings $cloudType) -}}
      {{- /* If we were given an unknown cloud configuration, use our default settings */ -}}
      {{- $cloudType = $defaultCloud.type -}}
    {{- end -}}
    {{- $cloudSettings = get $cloudSettings $cloudType -}}
    {{- if and $cloudSettings (kindIs "map" $cloudSettings) -}}

      {{- /* This will be used for rendering the labels/annotations */ -}}
      {{- $valueCtx := dict "url" (deepCopy $baseUrl) "cfg" (omit $cloud "labels" "annotations" "providesCertificate") -}}

      {{- /* Compute any dynamic label and annotation values */ -}}
      {{- range $element := (list "labels" "annotations") -}}
        {{- if not (hasKey $cloudSettings $element) -}}
          {{- continue -}}
        {{- end -}}

        {{- $map := (get $cloudSettings $element) -}}
        {{- range $key, $value := $map -}}
          {{- $map = set $map $key (tpl ($value | toString) $valueCtx | trim) -}}
        {{- end -}}
        {{- $cloud = set $cloudSettings $element $map -}}
      {{- end -}}

      {{- /* Apply the computed values where necessary */ -}}
      {{- $cloud = merge $cloud $cloudSettings -}}
    {{- end -}}
  {{- end -}}

  {{- /* Ensure this value is a boolean! */ -}}
  {{- $cloud = set $cloud "providesCertificate" (not (empty (include "arkcase.toBoolean" $cloud.providesCertificate))) -}}

  {{- merge $result (pick $cloud "className" "labels" "annotations" "providesCertificate") | toYaml -}}
{{- end -}}

{{- /*
Render the Ingress rules (a list), so they may be consumed both by the Ingress itself
and by arkcase.app.ingress.backends

Parameter: a dict with these keys:
             - hostnames = the hostnames the Ingress serves
             - portal = the portal configuration (see arkcase.portal)
             - dev = the development configuration (see arkcase.dev)
             - modules = the modules to publish (see arkcase.app.ingress.sanitize-modules)
             - contentDialect = the content engine's dialect (see arkcase.cm.info)
*/ -}}
{{- define "arkcase.app.ingress.rules" -}}
  {{- $hostnames := $.hostnames -}}
  {{- $portal := $.portal -}}
  {{- $dev := $.dev -}}
  {{- $modules := $.modules -}}
  {{- $contentDialect := $.contentDialect -}}
  {{- range $host := $hostnames }}
- host: {{ $host | quote }}
  http:
    paths:
      - path: "/"
        pathType: Prefix
        backend:
          service:
            name: "core"
            port:
              number: 8443
    {{- if $portal }}
      # We'll re-enable this when we figure out how to cleanly
      # expose Neo4j for user consumption
      # - path: "/browser"
      #   pathType: Prefix
      #   backend:
      #     service:
      #       name: "analytics"
      #       port:
      #         number: 8443
    {{- end }}
    {{- if or $dev $modules.entries.artifacts }}
      - path: "/artifacts"
        pathType: Prefix
        backend:
          service:
            name: "app-artifacts"
            port:
              number: 443
    {{- end }}
    {{- if or $dev $modules.entries.content }}
      {{- if (eq $contentDialect "alfresco") }}
      - path: "/alfresco"
        pathType: Prefix
        backend:
          service:
            name: "content-main"
            port:
              number: 8443
      - path: "/api-explorer"
        pathType: Prefix
        backend:
          service:
            name: "content-share"
            port:
              number: 8443
      - path: "/share"
        pathType: Prefix
        backend:
          service:
            name: "content-share"
            port:
              number: 8443
      {{- end }}
      {{- if (eq $contentDialect "s3") }}
      - path: "/minio"
        pathType: Prefix
        backend:
          service:
            name: "content-main"
            port:
              number: 9000
      {{- end }}
    {{- end }}
    {{- if or $dev $modules.entries.messaging }}
      - path: "/console"
        pathType: Prefix
        backend:
          service:
            name: "messaging"
            port:
              number: 8443
    {{- end }}
    {{- if or $dev $modules.entries.reports }}
      - path: "/pentaho"
        pathType: Prefix
        backend:
          service:
            name: "reports"
            port:
              number: 8443
    {{- end }}
    {{- if or $dev $modules.entries.search }}
      - path: "/solr"
        pathType: Prefix
        backend:
          service:
            name: "search"
            port:
              number: 8983
    {{- end }}
  {{- end }}
{{- end -}}

{{- /*
Compute the list of the services the Ingress may route to (each a map with the service's name, and
its port as the Ingress refers to it), or an empty list if the Ingress is disabled. Only the app chart
can tell which modules and content dialect are actually in use, so this includes all of them: the
services use it to declare that they speak HTTPS (see __arkcase.subsystem.service.ingress.annotations),
which is harmless for those the Ingress doesn't route to.

Parameter: the root context (either "." or "$")
*/ -}}
{{- define "arkcase.app.ingress.backends" -}}
  {{- $ingress := ($.Values.global.ingress | default dict) -}}
  {{- $ingress = (kindIs "map" $ingress) | ternary $ingress dict -}}
  {{- $result := list -}}
  {{- if or (not (hasKey $ingress "enabled")) (not (empty (include "arkcase.toBoolean" $ingress.enabled))) -}}
    {{- range $contentDialect := (list "alfresco" "s3") -}}
      {{- $inputs := dict "hostnames" (list "backends") "portal" dict "dev" (dict "enabled" true) "modules" dict "contentDialect" $contentDialect -}}
      {{- range $rule := (include "arkcase.app.ingress.rules" $inputs | fromYamlArray) -}}
        {{- range $path := (dig "http" "paths" list $rule) -}}
          {{- $service := (dig "backend" "service" dict $path) -}}
          {{- if $service.name -}}
            {{- $result = append $result (dict "name" $service.name "port" ($service.port | default dict)) -}}
          {{- end -}}
        {{- end -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- $result | uniq | toYaml -}}
{{- end -}}
