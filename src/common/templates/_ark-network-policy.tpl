{{- /*
Network policies lock down a release's pods, and then open access to them one service at a time:

  * The chart that deploys the release (i.e. "app") renders the baseline (arkcase.network-policy.baseline):
      - "${fullname}-baseline": selects all the release's pods, denies all their incoming
        traffic, and allows their outgoing traffic only towards the release's pods, and
        towards name resolution
      - "${fullname}-external": allows egress to public IP addresses for the release's pods that
        bear the arkcase.com/external-access label (arkcase.network-policy.labels.external),
        which only the workload pods of charts that set networkPolicy.externalAccess do. Public
        addresses are all but the non-public ones (see __arkcase.network-policy.non-public). Public
        addresses may be denied via global.networkPolicy.external.denyPublic (a list of public
        CIDRs), and non-public ones allowed via global.networkPolicy.external.allowPrivate (a list
        of non-public CIDRs). Only IPv4 is supported for now: IPv6 egress stays closed.
      - "${fullname}-kube-api": allows egress to the Kubernetes API for the release's pods that
        bear the arkcase.com/kube-api-access label (arkcase.network-policy.labels.kube-api),
        which only the workload pods of charts that set networkPolicy.kubeApiAccess do. The API's
        endpoints aren't pods, and NetworkPolicies usually see the endpoints the "kubernetes"
        Service's address is translated to, which may change at any time (i.e. control plane
        nodes or network interfaces being replaced). If Kyverno is available, it tracks them and keeps
        the NetworkPolicy in sync (see __arkcase.network-policy.kube-api.policy). Otherwise, it "fails
        open" as "${fullname}-kube-api-fail-open": all ports on the private network ranges (see
        __arkcase.network-policy.kube-api).
      - "${fullname}-egress-${target}[-${from}]": allows egress to destinations outside of the release
        (other pods in the cluster, or IP ranges), per global.networkPolicy.egress (see below).

  * Each internal service (via arkcase.subsystem.service) renders "${service}-ingress" (named after
    its headless service, if that's the only one rendered), which allows access to the service's
    pods on the service's declared ports, from the release's pods. The release's pods may reach
    each other, but only on the ports each one opened. Ports the service doesn't publish (i.e.
    clustering, monitoring) may be opened for its pods via service[.${part}].ingress, a list of:

        - name: "cluster"         # Optional, for documentation
          protocol: "TCP"         # Optional, TCP by default
          port: 61617             # The pod's port
          from: "release"         # Optional: "release" (the default: any of the release's pods),
                                  # "peers" (only the pods behind the same service), or a list of
                                  # NetworkPolicyPeer declarations (i.e. a monitoring namespace)

  * If the release's Ingress routes to a service (see arkcase.app.ingress.backends), the service's
    policy also allows access to the ports the Ingress routes to from anywhere, since the ingress
    controller's whereabouts (namespace, pod labels, cloud load balancer addresses) aren't known.

Nothing outside of the release (not even other pods in its namespace) is reachable other than name
resolution, unless the pod is allowed external access: not even the Kubernetes API, nor externally-provided
subsystems. Nothing outside of the release may reach its pods, other than on the ports published through
an Ingress.

The policies are rendered by default, and may be disabled via global.networkPolicy.enabled (or by
setting global.networkPolicy to false). The name resolution peers may be set in global.networkPolicy.dns
as a list of NetworkPolicyPeer declarations (the default is the kube-dns pods in kube-system).

Destinations outside of the release (i.e. a self-hosted LLM in another namespace, or a cloud storage
service's addresses) may be made reachable via global.networkPolicy.egress, a map of target names
(lowercase alphanumerics and dashes) to their declarations. Each may be switched off via its optional
"enabled" flag (true by default), in which case the rest of it isn't even validated (so a values file
may switch off a target declared elsewhere, without repeating it). Each declaration is one of:

  * a Service, whose pods (via its selector) are reached on its target ports. It's looked up when
    the chart is deployed, so it must exist by then (or the deployment fails). Offline renders
    (i.e. helm template) can't see it, and leave its policy out:

        ollama:
          service: "ai/ollama"    # "namespace/name", or just "name" for the release's namespace
          from: [ "core/main" ]   # Optional (see below)

  * or an explicit destination, whose ports must be declared:

        metrics:
          namespace: "monitoring" # Optional: a namespace name, or a LabelSelector for namespaces
                                  # (the default is the release's namespace)
          pods:                   # Optional: a LabelSelector for the pods (the default is all of them)
            matchLabels:
              app: "x"
          ports:                  # Ports may be numbers, names, or NetworkPolicyPort declarations
            - 9090
            - port: 9091
              protocol: "UDP"
          from: "release"         # Optional (see below)

  * or IP ranges (IPv4 only, public or private), whose ports must be declared:

        s3:
          cidrs:                  # The ranges to reach, from any number of sources:
            - "52.216.0.0/15"     # A CIDR (or a single address, i.e. a /32)
            - list:               # CIDRs, grouped
                - "3.5.0.0/19"
            - configMap:          # Read from a ConfigMap (or a secret)
                namespace: "arkcase-system"
                name: "aws-ip-ranges"
                keys:             # Optional: all of its keys by default
                  - "s3"          # A key
                  - "/^s3-/"      # Or the keys matching a regex (/regex/i to ignore case), if any
          ports: [ 443 ]
          from: "vsdb/milvus"     # Optional (see below)

    Each key read from a ConfigMap or Secret holds CIDRs separated by whitespace (including line
    breaks) or commas, with optional comments from "#" to the end of the line. Patterns match any
    part of a key (anchor them with ^ and $ to match it whole), and each key is read once, however
    many times it's named or matched. Keys that don't exist, or that hold no CIDRs, add nothing (only
    a ConfigMap or Secret that doesn't exist is an error), and a target left with no ranges at all
    gets no policy (so it opens nothing). They're looked up when the chart is deployed,
    so they must exist by then (or the deployment fails). Offline renders (i.e. helm template) can't
    see them, and leave the target's policy out. There's no way to leave addresses out of the ranges:
    declare (or maintain, in the ConfigMaps or Secrets) only the ranges to reach.

The pods allowed to reach each target are given by its "from" value: either one, or a list, of
"external" (the default: the release's pods allowed external access, see above), "release" (all of
the release's pods), or "${subsystem}[/${part}]" (that subsystem's workload pods, or only those of
one of its parts). Each one renders its own policy.
*/ -}}

{{- define "arkcase.network-policy.conf" -}}
  {{- $ctx := $ -}}
  {{- if not (include "arkcase.isRootContext" $ctx) -}}
    {{- fail "The parameter given must be the root context (. or $)" -}}
  {{- end -}}

  {{- $conf := ($ctx.Values.global | default dict).networkPolicy -}}
  {{- if (kindIs "invalid" $conf) -}}
    {{- $conf = dict -}}
  {{- else if not (kindIs "map" $conf) -}}
    {{- $conf = dict "enabled" $conf -}}
  {{- end -}}

  {{- $enabled := (or (not (hasKey $conf "enabled")) (not (empty (include "arkcase.toBoolean" $conf.enabled)))) -}}

  {{- $dns := list (dict "namespaceSelector" (dict "matchLabels" (dict "kubernetes.io/metadata.name" "kube-system")) "podSelector" (dict "matchLabels" (dict "k8s-app" "kube-dns"))) -}}
  {{- if (hasKey $conf "dns") -}}
    {{- if not (kindIs "slice" $conf.dns) -}}
      {{- fail (printf "The value global.networkPolicy.dns must be a list of NetworkPolicyPeer declarations (it's a %s)" (kindOf $conf.dns)) -}}
    {{- end -}}
    {{- $dns = $conf.dns -}}
  {{- end -}}

  {{- $external := ($conf.external | default dict) -}}
  {{- if not (kindIs "map" $external) -}}
    {{- fail (printf "The value global.networkPolicy.external must be a map (it's a %s)" (kindOf $external)) -}}
  {{- end -}}
  {{- range $k := (list "denyPublic" "allowPrivate") -}}
    {{- if and (hasKey $external $k) (not (kindIs "slice" (get $external $k))) -}}
      {{- fail (printf "The value global.networkPolicy.external.%s must be a list of CIDRs (it's a %s)" $k (kindOf (get $external $k))) -}}
    {{- end -}}
  {{- end -}}
  {{- $external = dict "denyPublic" ($external.denyPublic | default list) "allowPrivate" ($external.allowPrivate | default list) -}}

  {{- $egress := dict -}}
  {{- if and (hasKey $conf "egress") (not (kindIs "invalid" $conf.egress)) -}}
    {{- if not (kindIs "map" $conf.egress) -}}
      {{- fail (printf "The value global.networkPolicy.egress must be a map of target names to their declarations (it's a %s)" (kindOf $conf.egress)) -}}
    {{- end -}}
    {{- range $name, $target := $conf.egress -}}
      {{- if (kindIs "invalid" $target) -}}
        {{- /* Removed (Helm removes keys set to null in a values file, but --set may leave them) */ -}}
        {{- continue -}}
      {{- end -}}
      {{- if not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $name) -}}
        {{- fail (printf "The egress target name [%s] in global.networkPolicy.egress must be lowercase alphanumerics and dashes" $name) -}}
      {{- end -}}
      {{- if not (kindIs "map" $target) -}}
        {{- fail (printf "The value global.networkPolicy.egress.%s must be a map (it's a %s: use its 'enabled' flag to switch it off)" $name (kindOf $target)) -}}
      {{- end -}}
      {{- if (hasKey $target "enabled") -}}
        {{- $flag := ($target.enabled | toString | lower) -}}
        {{- if not (has $flag (list "true" "false")) -}}
          {{- fail (printf "The value global.networkPolicy.egress.%s.enabled must be true or false (%s)" $name ($target.enabled | toString)) -}}
        {{- end -}}
        {{- if (eq "false" $flag) -}}
          {{- continue -}}
        {{- end -}}
      {{- end -}}
      {{- $egress = set $egress $name (omit $target "enabled") -}}
    {{- end -}}
  {{- end -}}

  {{- dict "enabled" $enabled "dns" $dns "external" $external "egress" $egress | toYaml -}}
{{- end -}}

{{- /*
The ranges the Kubernetes API's in-cluster endpoints live in, unless the API's endpoint is public
(i.e. for clusters whose control plane is in the same private network as the nodes, or reachable
through it: kubeadm, k3s, OpenShift, EKS, private AKS/GKE). Link-local addresses (169.254.0.0/16,
where cloud instance metadata services live) are deliberately left out.
*/ -}}
{{- define "__arkcase.network-policy.kube-api" -}}
- comment: "RFC 1918: private networks"
  cidrs: [ "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16" ]
- comment: "RFC 6598: shared address space (carrier-grade NAT)"
  cidrs: [ "100.64.0.0/10" ]
{{- end -}}

{{- /*
The IPv4 ranges that aren't publicly routable, grouped by the RFC that reserves them: the ones
for private use (RFC 1918, RFC 6598), the ones a host uses locally (link-local, loopback, "this
network"), and the rest of IANA's special-purpose ranges that aren't globally reachable.
*/ -}}
{{- define "__arkcase.network-policy.non-public" -}}
- comment: "RFC 1918: private networks"
  cidrs: [ "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16" ]
- comment: "RFC 6598: shared address space (carrier-grade NAT)"
  cidrs: [ "100.64.0.0/10" ]
- comment: "RFC 3927: link-local (dynamic configuration, cloud instance metadata at 169.254.169.254)"
  cidrs: [ "169.254.0.0/16" ]
- comment: "RFC 1122: \"this network\", and loopback"
  cidrs: [ "0.0.0.0/8", "127.0.0.0/8" ]
- comment: "RFC 6890: IETF protocol assignments"
  cidrs: [ "192.0.0.0/24" ]
- comment: "RFC 5737: documentation"
  cidrs: [ "192.0.2.0/24", "198.51.100.0/24", "203.0.113.0/24" ]
- comment: "RFC 2544: benchmarking"
  cidrs: [ "198.18.0.0/15" ]
- comment: "RFC 5771: multicast"
  cidrs: [ "224.0.0.0/4" ]
- comment: "RFC 1112: reserved for future use (including the 255.255.255.255 broadcast address)"
  cidrs: [ "240.0.0.0/4" ]
{{- end -}}

{{- define "__arkcase.network-policy.pow2" -}}
  {{- $result := 1 -}}
  {{- range (until (int $)) -}}
    {{- $result = (mul $result 2) -}}
  {{- end -}}
  {{- $result -}}
{{- end -}}

{{- /*
Parse an IPv4 CIDR into a map with its canonical form ("cidr", host bits cleared), its network
address as an integer ("base"), and its prefix length ("prefix"). Fails if it's not valid.

Parameter: the CIDR, or a dict with the CIDR as "cidr" and the setting it came from as "source"
*/ -}}
{{- define "__arkcase.network-policy.cidr" -}}
  {{- $cidr := ($ | toString) -}}
  {{- $source := "global.networkPolicy" -}}
  {{- if (kindIs "map" $) -}}
    {{- $cidr = ($.cidr | toString) -}}
    {{- $source = ($.source | default $source) -}}
  {{- end -}}
  {{- $octet := "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])" -}}
  {{- if (regexMatch (printf "^%s(\\.%s){3}$" $octet $octet) $cidr) -}}
    {{- /* A single address */ -}}
    {{- $cidr = (printf "%s/32" $cidr) -}}
  {{- end -}}
  {{- if not (regexMatch (printf "^%s(\\.%s){3}/(3[0-2]|[12]?[0-9])$" $octet $octet) $cidr) -}}
    {{- fail (printf "Invalid IPv4 CIDR [%s] in %s (only IPv4 is supported)" $cidr $source) -}}
  {{- end -}}
  {{- $parts := (splitList "/" $cidr) -}}
  {{- $prefix := (atoi (last $parts)) -}}
  {{- $address := 0 -}}
  {{- range $o := (splitList "." (first $parts)) -}}
    {{- $address = (add (mul $address 256) (atoi $o)) -}}
  {{- end -}}
  {{- $size := (include "__arkcase.network-policy.pow2" (sub 32 $prefix) | atoi) -}}
  {{- $base := (mul (div $address $size) $size) -}}
  {{- $octets := list -}}
  {{- range $shift := (list 16777216 65536 256 1) -}}
    {{- $octets = append $octets (mod (div $base $shift) 256 | toString) -}}
  {{- end -}}
  {{- dict "cidr" (printf "%s/%d" (join "." $octets) $prefix) "base" $base "prefix" $prefix | toYaml -}}
{{- end -}}

{{- /* Output "true" if the CIDR "inner" is within (or equal to) the CIDR "outer" (both parsed) */ -}}
{{- define "__arkcase.network-policy.cidr.within" -}}
  {{- $size := (include "__arkcase.network-policy.pow2" (sub 32 (int $.outer.prefix)) | atoi) -}}
  {{- if and (ge (int $.inner.prefix) (int $.outer.prefix)) (eq (div (int64 $.inner.base) $size) (div (int64 $.outer.base) $size)) -}}
    {{- true -}}
  {{- end -}}
{{- end -}}

{{- /*
Compute the destinations for egress beyond the release: all addresses except the non-public ones and
the denied public ones, plus the non-public CIDRs expressly allowed. The result is a map with:

  except: the list of groups ({comment, cidrs}) excluded from 0.0.0.0/0
  allow: the list of non-public CIDRs allowed

Parameter: the "external" map computed by arkcase.network-policy.conf
*/ -}}
{{- define "__arkcase.network-policy.external.destinations" -}}
  {{- $groups := (include "__arkcase.network-policy.non-public" $ | fromYamlArray) -}}
  {{- $nonPublic := list -}}
  {{- range $g := $groups -}}
    {{- range $c := $g.cidrs -}}
      {{- $nonPublic = append $nonPublic (include "__arkcase.network-policy.cidr" $c | fromYaml) -}}
    {{- end -}}
  {{- end -}}

  {{- $denied := list -}}
  {{- range $c := $.denyPublic -}}
    {{- $public := (include "__arkcase.network-policy.cidr" (dict "cidr" $c "source" "global.networkPolicy.external.denyPublic") | fromYaml) -}}
    {{- if (eq 0 (int $public.prefix)) -}}
      {{- fail (printf "The CIDR %s in global.networkPolicy.external.denyPublic denies all addresses: don't grant external access instead" $c) -}}
    {{- end -}}
    {{- range $n := $nonPublic -}}
      {{- if (include "__arkcase.network-policy.cidr.within" (dict "inner" $public "outer" $n)) -}}
        {{- fail (printf "The CIDR %s in global.networkPolicy.external.denyPublic isn't public (it's within %s), so it's denied already" $c $n.cidr) -}}
      {{- end -}}
    {{- end -}}
    {{- $denied = append $denied $public.cidr -}}
  {{- end -}}
  {{- if $denied -}}
    {{- $groups = append $groups (dict "comment" "Denied via global.networkPolicy.external.denyPublic" "cidrs" ($denied | uniq)) -}}
  {{- end -}}

  {{- $allowed := list -}}
  {{- range $c := $.allowPrivate -}}
    {{- $private := (include "__arkcase.network-policy.cidr" (dict "cidr" $c "source" "global.networkPolicy.external.allowPrivate") | fromYaml) -}}
    {{- $valid := false -}}
    {{- range $n := $nonPublic -}}
      {{- if (include "__arkcase.network-policy.cidr.within" (dict "inner" $private "outer" $n)) -}}
        {{- $valid = true -}}
      {{- end -}}
    {{- end -}}
    {{- if not $valid -}}
      {{- fail (printf "The CIDR %s in global.networkPolicy.external.allowPrivate isn't within a non-public range, so it's allowed already (unless denied via denyPublic)" $c) -}}
    {{- end -}}
    {{- $allowed = append $allowed $private.cidr -}}
  {{- end -}}
  {{- dict "except" $groups "allow" ($allowed | uniq) | toYaml -}}
{{- end -}}

{{- define "arkcase.network-policy.enabled" -}}
  {{- if (include "arkcase.network-policy.conf" $ | fromYaml).enabled -}}
    {{- true -}}
  {{- end -}}
{{- end -}}

{{- /*
Render the label that grants a pod access to public addresses outside of the release, if the chart's
networkPolicy.externalAccess value is true. Included by arkcase.labels.workload, so all of the
chart's workload pods bear it (but not its test pods).

Parameter: the root context (either "." or "$")
*/ -}}
{{- define "arkcase.network-policy.labels.external" -}}
  {{- if and (include "arkcase.network-policy.enabled" $) (include "arkcase.toBoolean" ($.Values.networkPolicy | default dict).externalAccess) -}}
    {{- include "__arkcase.network-policy.label.external" $ -}}
  {{- end -}}
{{- end -}}

{{- define "__arkcase.network-policy.label.external" -}}
arkcase.com/external-access: "true"
{{- end -}}

{{- /*
Render the label that grants a pod access to the Kubernetes API, if the chart's
networkPolicy.kubeApiAccess value is true. Included by arkcase.labels.workload, so all of the
chart's workload pods bear it (but not its test pods).

Parameter: the root context (either "." or "$")
*/ -}}
{{- define "arkcase.network-policy.labels.kube-api" -}}
  {{- if and (include "arkcase.network-policy.enabled" $) (include "arkcase.kube-api.access" $) -}}
    {{- include "__arkcase.network-policy.label.kube-api" $ -}}
  {{- end -}}
{{- end -}}

{{- define "__arkcase.network-policy.label.kube-api" -}}
arkcase.com/kube-api-access: "true"
{{- end -}}

{{- /*
Convert a list of service port specifications into the list of NetworkPolicyPort
declarations for the pods behind the service (i.e. targetPort takes precedence)
*/ -}}
{{- define "__arkcase.network-policy.ports" -}}
  {{- $result := list -}}
  {{- range $p := $ -}}
    {{- $result = append $result (dict "protocol" (coalesce $p.protocol "TCP") "port" (int ($p.targetPort | default $p.port))) -}}
  {{- end -}}
  {{- $result | uniq | toYaml -}}
{{- end -}}

{{- /* The NetworkPolicyPeer for the release's pods (in the policy's namespace) */ -}}
{{- define "__arkcase.network-policy.peer.release" -}}
podSelector:
  matchLabels:
    app.kubernetes.io/instance: {{ $.Release.Name | quote }}
{{- end -}}

{{- define "__arkcase.network-policy.metadata" -}}
  {{- $ctx := $.ctx -}}
name: {{ $.name | quote }}
namespace: {{ $ctx.Release.Namespace | quote }}
labels: {{- include "arkcase.labels" $ctx | nindent 2 }}
  {{- with ($ctx.Values.labels).common }}
    {{- toYaml . | nindent 2 }}
  {{- end }}
  {{- with ($ctx.Values.annotations).common }}
annotations: {{- toYaml . | nindent 2 }}
  {{- end }}
{{- end -}}

{{- /*
Output "true" if the chart is being rendered against a cluster (i.e. helm install/upgrade), as opposed
to offline (i.e. helm template), where lookups always come back empty. Listing a namespace's objects
returns a list object (even if empty) when online, and nothing at all when offline.
*/ -}}
{{- define "__arkcase.network-policy.online" -}}
  {{- if (lookup "v1" "Service" $.Release.Namespace "") -}}
    {{- true -}}
  {{- end -}}
{{- end -}}

{{- /* Validate a LabelSelector declaration for an egress target */ -}}
{{- define "__arkcase.network-policy.egress.selector" -}}
  {{- $value := $.value -}}
  {{- if or (not (kindIs "map" $value)) (omit $value "matchLabels" "matchExpressions") -}}
    {{- fail (printf "The value global.networkPolicy.egress.%s.%s must be a LabelSelector (a map with matchLabels and/or matchExpressions)" $.name $.key) -}}
  {{- end -}}
  {{- $value | toYaml -}}
{{- end -}}

{{- /*
Parse the ports declared for an egress target (see above) into a list of NetworkPolicyPort

Parameter: a dict with two keys:
             - name = the target's name
             - ports = the target's ports declaration
*/ -}}
{{- define "__arkcase.network-policy.egress.ports" -}}
  {{- $name := $.name -}}
  {{- if or (not (kindIs "slice" $.ports)) (empty $.ports) -}}
    {{- fail (printf "The egress target global.networkPolicy.egress.%s must declare its ports as a non-empty list" $name) -}}
  {{- end -}}
  {{- $ports := list -}}
  {{- range $p := $.ports -}}
    {{- if not (kindIs "map" $p) -}}
      {{- $p = dict "port" $p -}}
    {{- end -}}
    {{- $unknown := (omit $p "port" "protocol" "endPort" | keys | sortAlpha) -}}
    {{- if $unknown -}}
      {{- fail (printf "The ports for egress target global.networkPolicy.egress.%s have unknown keys: %s" $name (join ", " $unknown)) -}}
    {{- end -}}
    {{- $port := ($p.port | toString) -}}
    {{- $np := dict "protocol" ($p.protocol | default "TCP" | upper) -}}
    {{- if (regexMatch "^[1-9][0-9]*$" $port) -}}
      {{- $np = set $np "port" (atoi $port) -}}
    {{- else if (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $port) -}}
      {{- $np = set $np "port" $port -}}
    {{- else -}}
      {{- fail (printf "The ports for egress target global.networkPolicy.egress.%s must be numbers or names (%s)" $name $port) -}}
    {{- end -}}
    {{- if (hasKey $p "endPort") -}}
      {{- $endPort := ($p.endPort | toString) -}}
      {{- if or (not (kindIs "int" $np.port)) (not (regexMatch "^[1-9][0-9]*$" $endPort)) (lt (atoi $endPort) $np.port) -}}
        {{- fail (printf "The ports for egress target global.networkPolicy.egress.%s may only declare an endPort for a numeric port, and no lower than it (%s-%s)" $name $port $endPort) -}}
      {{- end -}}
      {{- $np = set $np "endPort" (atoi $endPort) -}}
    {{- end -}}
    {{- $ports = append $ports $np -}}
  {{- end -}}
  {{- $ports | uniq | toYaml -}}
{{- end -}}

{{- /*
Validate an egress target's cidrs declaration (see above): a non-empty list whose entries are each a CIDR
(or a single address), or a map with exactly one key: "list" (a non-empty list of CIDRs), "configMap" or
"secret" (where to read more CIDRs from: their namespace, name, and optionally the keys to read). The
output is a map with:

  inline: the CIDRs given directly, as maps with the keys "cidr" and "source" (where it was declared,
          for error messages), as __arkcase.network-policy.cidr expects them (they're all valid)
  sources: the ConfigMaps and Secrets to read, as maps with the keys "kind" (ConfigMap or Secret),
           "namespace", "name", "keys" (empty for all of them; otherwise maps with either the "key"
           to read, or the "pattern" the keys to read must match), and "source"

Parameter: a dict with two keys:
             - name = the target's name
             - cidrs = the target's cidrs declaration
*/ -}}
{{- define "__arkcase.network-policy.egress.cidrs.sources" -}}
  {{- $name := $.name -}}
  {{- if or (not (kindIs "slice" $.cidrs)) (empty $.cidrs) -}}
    {{- fail (printf "The value global.networkPolicy.egress.%s.cidrs must be a non-empty list of CIDRs, or of their sources (list, configMap or secret)" $name) -}}
  {{- end -}}
  {{- $inline := list -}}
  {{- $sources := list -}}
  {{- range $i, $e := $.cidrs -}}
    {{- $at := (printf "global.networkPolicy.egress.%s.cidrs[%d]" $name $i) -}}
    {{- $list := list -}}
    {{- if (kindIs "string" $e) -}}
      {{- $list = list $e -}}
    {{- else if and (kindIs "map" $e) (eq 1 (len $e)) (hasKey $e "list") -}}
      {{- $at = (printf "%s.list" $at) -}}
      {{- if or (not (kindIs "slice" $e.list)) (empty $e.list) -}}
        {{- fail (printf "The value %s must be a non-empty list of CIDRs" $at) -}}
      {{- end -}}
      {{- $list = $e.list -}}
    {{- else if and (kindIs "map" $e) (eq 1 (len $e)) (or (hasKey $e "configMap") (hasKey $e "secret")) -}}
      {{- $kind := (hasKey $e "configMap") | ternary "ConfigMap" "Secret" -}}
      {{- $ref := (values $e | first) -}}
      {{- $at = (printf "%s.%s" $at (keys $e | first)) -}}
      {{- if not (kindIs "map" $ref) -}}
        {{- fail (printf "The value %s must be a map with the namespace, name, and (optionally) keys to read" $at) -}}
      {{- end -}}
      {{- $unknown := (omit $ref "namespace" "name" "keys" | keys | sortAlpha) -}}
      {{- if $unknown -}}
        {{- fail (printf "The value %s has unknown keys: %s" $at (join ", " $unknown)) -}}
      {{- end -}}
      {{- if not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" ($ref.namespace | default "" | toString)) -}}
        {{- fail (printf "The value %s.namespace is required, and must be a valid namespace name (%s)" $at ($ref.namespace | default "" | toString)) -}}
      {{- end -}}
      {{- if not (regexMatch "^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$" ($ref.name | default "" | toString)) -}}
        {{- fail (printf "The value %s.name is required, and must be a valid %s name (%s)" $at $kind ($ref.name | default "" | toString)) -}}
      {{- end -}}
      {{- $keys := list -}}
      {{- if (hasKey $ref "keys") -}}
        {{- if or (not (kindIs "slice" $ref.keys)) (empty $ref.keys) -}}
          {{- fail (printf "The value %s.keys must be a non-empty list of key names or patterns (leave it out to read all of them)" $at) -}}
        {{- end -}}
        {{- range $k := $ref.keys -}}
          {{- $k = ($k | toString) -}}
          {{- if (hasPrefix "/" $k) -}}
            {{- /* A pattern: /regex/, or /regex/i for a case-insensitive one (keys can't contain "/") */ -}}
            {{- if not (regexMatch "^/(.*)/(i?)$" $k) -}}
              {{- fail (printf "The value %s.keys has an invalid key pattern (%s): it must be /regex/, or /regex/i to ignore case" $at $k) -}}
            {{- end -}}
            {{- $regex := (regexReplaceAll "^/(.*)/(i?)$" $k "${1}") -}}
            {{- if not $regex -}}
              {{- fail (printf "The value %s.keys has an empty key pattern (%s): leave out the keys to read all of them" $at $k) -}}
            {{- end -}}
            {{- if (eq "i" (regexReplaceAll "^/(.*)/(i?)$" $k "${2}")) -}}
              {{- $regex = (printf "(?i)%s" $regex) -}}
            {{- end -}}
            {{- /* Fails right away if it's not a valid regular expression */ -}}
            {{- $_ := (mustRegexMatch $regex "") -}}
            {{- $keys = append $keys (dict "pattern" $regex "declared" $k) -}}
          {{- else if (regexMatch "^[-._a-zA-Z0-9]+$" $k) -}}
            {{- $keys = append $keys (dict "key" $k) -}}
          {{- else -}}
            {{- fail (printf "The value %s.keys has an invalid key name (%s)" $at $k) -}}
          {{- end -}}
        {{- end -}}
        {{- $keys = ($keys | uniq) -}}
      {{- end -}}
      {{- $sources = append $sources (dict "kind" $kind "namespace" $ref.namespace "name" $ref.name "keys" $keys "source" $at) -}}
    {{- else -}}
      {{- fail (printf "The value %s must be a CIDR, or a map with exactly one key: list, configMap or secret" $at) -}}
    {{- end -}}
    {{- range $c := $list -}}
      {{- $c = (dict "cidr" $c "source" $at) -}}
      {{- /* Fails right away if it's not valid */ -}}
      {{- $_ := (include "__arkcase.network-policy.cidr" $c) -}}
      {{- $inline = append $inline $c -}}
    {{- end -}}
  {{- end -}}
  {{- dict "inline" $inline "sources" $sources | toYaml -}}
{{- end -}}

{{- /*
Read the CIDRs held by a ConfigMap or Secret source (see __arkcase.network-policy.egress.cidrs.sources).
Each key's value holds CIDRs separated by whitespace or commas, with optional comments from "#" to
the end of the line. The keys read are the ones named, plus the ones the patterns match (each one read
once), or all of them if none are given. The result is a map with "cidrs" (a list of maps with the keys
"cidr" and "source", as __arkcase.network-policy.cidr expects them), or with "offline" set to true if the
render is offline, in which case nothing can be read. Keys that don't exist (named, or not matched by a
pattern), or that hold no CIDRs, add nothing; only valid CIDRs do. Online, a missing resource is an error.

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - source = the source, as validated by __arkcase.network-policy.egress.cidrs.sources
*/ -}}
{{- define "__arkcase.network-policy.egress.cidrs.read" -}}
  {{- $ctx := $.ctx -}}
  {{- $src := $.source -}}
  {{- $obj := (lookup "v1" $src.kind $src.namespace $src.name) -}}
  {{- if not $obj -}}
    {{- if (include "__arkcase.network-policy.online" $ctx) -}}
      {{- fail (printf "The %s %s/%s (from %s) doesn't exist" $src.kind $src.namespace $src.name $src.source) -}}
    {{- end -}}
    {{- dict "offline" true | toYaml -}}
  {{- else -}}
    {{- $data := ($obj.data | default dict) -}}
    {{- $all := (keys $data | sortAlpha) -}}
    {{- $keys := list -}}
    {{- if not $src.keys -}}
      {{- $keys = $all -}}
    {{- else -}}
      {{- range $k := $src.keys -}}
        {{- if $k.pattern -}}
          {{- /* A pattern may match any number of keys, even none */ -}}
          {{- range $candidate := $all -}}
            {{- if (regexMatch $k.pattern $candidate) -}}
              {{- $keys = append $keys $candidate -}}
            {{- end -}}
          {{- end -}}
        {{- else -}}
          {{- $keys = append $keys $k.key -}}
        {{- end -}}
      {{- end -}}
      {{- /* Each key is read once, however many times it's named or matched */ -}}
      {{- $keys = ($keys | uniq | sortAlpha) -}}
    {{- end -}}
    {{- $cidrs := list -}}
    {{- range $k := $keys -}}
      {{- if not (hasKey $data $k) -}}
        {{- /* A key that doesn't exist is an empty one: it adds nothing */ -}}
        {{- continue -}}
      {{- end -}}
      {{- $value := (get $data $k | toString) -}}
      {{- if (eq "Secret" $src.kind) -}}
        {{- $value = (b64dec $value) -}}
      {{- end -}}
      {{- $value = (regexReplaceAll "#[^\n]*" $value "") -}}
      {{- /* A key without CIDRs adds nothing */ -}}
      {{- range $c := (regexSplit "[\\s,]+" (trim $value) -1 | compact) -}}
        {{- $cidrs = append $cidrs (dict "cidr" $c "source" (printf "%s %s/%s, key %s (from %s)" $src.kind $src.namespace $src.name $k $src.source)) -}}
      {{- end -}}
    {{- end -}}
    {{- dict "cidrs" $cidrs | toYaml -}}
  {{- end -}}
{{- end -}}

{{- /*
Compute the destinations ("to", a list of NetworkPolicyPeer) and ports for an egress target (see above),
as a map with those keys, or an empty map if the target can't be resolved because the render is offline

Parameter: a dict with three keys:
             - ctx = the root context (either "." or "$")
             - name = the target's name
             - target = the target's declaration
*/ -}}
{{- define "__arkcase.network-policy.egress.destination" -}}
  {{- $ctx := $.ctx -}}
  {{- $name := $.name -}}
  {{- $target := $.target -}}

  {{- $unknown := (omit $target "service" "namespace" "pods" "cidrs" "ports" "from" | keys | sortAlpha) -}}
  {{- if $unknown -}}
    {{- fail (printf "The egress target global.networkPolicy.egress.%s has unknown keys: %s" $name (join ", " $unknown)) -}}
  {{- end -}}

  {{- $result := dict -}}
  {{- if (hasKey $target "service") -}}
    {{- $explicit := (pick $target "namespace" "pods" "cidrs" "ports" | keys | sortAlpha) -}}
    {{- if $explicit -}}
      {{- fail (printf "The egress target global.networkPolicy.egress.%s declares a service, so it can't also declare %s" $name (join ", " $explicit)) -}}
    {{- end -}}
    {{- $service := ($target.service | toString) -}}
    {{- if not (regexMatch "^([a-z0-9]([a-z0-9-]*[a-z0-9])?/)?[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $service) -}}
      {{- fail (printf "The service for egress target global.networkPolicy.egress.%s must be \"namespace/name\" or \"name\" (%s)" $name $service) -}}
    {{- end -}}
    {{- $namespace := $ctx.Release.Namespace -}}
    {{- if (contains "/" $service) -}}
      {{- $namespace = (splitList "/" $service | first) -}}
      {{- $service = (splitList "/" $service | last) -}}
    {{- end -}}

    {{- $svc := (lookup "v1" "Service" $namespace $service) -}}
    {{- if $svc -}}
      {{- if (eq "ExternalName" ($svc.spec.type | default "")) -}}
        {{- fail (printf "The Service %s/%s for egress target global.networkPolicy.egress.%s is an ExternalName service, which has no pods to reach" $namespace $service $name) -}}
      {{- end -}}
      {{- if not $svc.spec.selector -}}
        {{- fail (printf "The Service %s/%s for egress target global.networkPolicy.egress.%s has no selector, so its pods can't be found" $namespace $service $name) -}}
      {{- end -}}
      {{- $ports := list -}}
      {{- range $p := ($svc.spec.ports | default list) -}}
        {{- $port := ($p.targetPort | default $p.port) -}}
        {{- if not (kindIs "string" $port) -}}
          {{- $port = (int $port) -}}
        {{- end -}}
        {{- $ports = append $ports (dict "protocol" ($p.protocol | default "TCP") "port" $port) -}}
      {{- end -}}
      {{- if not $ports -}}
        {{- fail (printf "The Service %s/%s for egress target global.networkPolicy.egress.%s has no ports" $namespace $service $name) -}}
      {{- end -}}
      {{- $to := dict "namespaceSelector" (dict "matchLabels" (dict "kubernetes.io/metadata.name" $namespace)) "podSelector" (dict "matchLabels" $svc.spec.selector) -}}
      {{- $result = dict "comment" (printf "The pods behind Service %s/%s" $namespace $service) "to" (list $to) "ports" ($ports | uniq) -}}
    {{- else if (include "__arkcase.network-policy.online" $ctx) -}}
      {{- fail (printf "The Service %s/%s for egress target global.networkPolicy.egress.%s doesn't exist" $namespace $service $name) -}}
    {{- end -}}
  {{- else if (hasKey $target "cidrs") -}}
    {{- $explicit := (pick $target "namespace" "pods" | keys | sortAlpha) -}}
    {{- if $explicit -}}
      {{- fail (printf "The egress target global.networkPolicy.egress.%s declares IP ranges (cidrs), so it can't also declare %s" $name (join ", " $explicit)) -}}
    {{- end -}}
    {{- $source := (printf "global.networkPolicy.egress.%s" $name) -}}

    {{- /* Validate everything that can be validated offline first */ -}}
    {{- $parsed := (include "__arkcase.network-policy.egress.cidrs.sources" (dict "name" $name "cidrs" $target.cidrs) | fromYaml) -}}
    {{- $cidrs := ($parsed.inline | default list) -}}
    {{- $sources := ($parsed.sources | default list) -}}
    {{- $ports := (include "__arkcase.network-policy.egress.ports" (dict "name" $name "ports" $target.ports) | fromYamlArray) -}}

    {{- /* Read the sources (only possible when rendering against a cluster) */ -}}
    {{- $offline := false -}}
    {{- range $src := $sources -}}
      {{- $read := (include "__arkcase.network-policy.egress.cidrs.read" (dict "ctx" $ctx "source" $src) | fromYaml) -}}
      {{- if $read.offline -}}
        {{- $offline = true -}}
        {{- break -}}
      {{- end -}}
      {{- $cidrs = concat $cidrs $read.cidrs -}}
    {{- end -}}

    {{- if not $offline -}}
      {{- $ranges := list -}}
      {{- $seen := list -}}
      {{- range $c := $cidrs -}}
        {{- $range := (include "__arkcase.network-policy.cidr" $c | fromYaml) -}}
        {{- if not (has $range.cidr $seen) -}}
          {{- $seen = append $seen $range.cidr -}}
          {{- $ranges = append $ranges $range -}}
        {{- end -}}
      {{- end -}}

      {{- /* Leave out the ranges within others (they add nothing) */ -}}
      {{- $to := list -}}
      {{- range $r := $ranges -}}
        {{- $redundant := false -}}
        {{- range $o := $ranges -}}
          {{- if and (lt (int $o.prefix) (int $r.prefix)) (include "__arkcase.network-policy.cidr.within" (dict "inner" $r "outer" $o)) -}}
            {{- $redundant = true -}}
            {{- break -}}
          {{- end -}}
        {{- end -}}
        {{- if not $redundant -}}
          {{- $to = append $to (dict "ipBlock" (dict "cidr" $r.cidr)) -}}
        {{- end -}}
      {{- end -}}
      {{- /* No ranges (i.e. patterns that matched no keys): no policy, since an empty "to" would allow everything */ -}}
      {{- if $to -}}
        {{- $result = dict "comment" "IP ranges" "to" $to "ports" $ports -}}
      {{- end -}}
    {{- end -}}
  {{- else -}}
    {{- $to := dict -}}
    {{- if (hasKey $target "namespace") -}}
      {{- if (kindIs "string" $target.namespace) -}}
        {{- if not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $target.namespace) -}}
          {{- fail (printf "The namespace for egress target global.networkPolicy.egress.%s isn't a valid namespace name (%s)" $name $target.namespace) -}}
        {{- end -}}
        {{- $to = set $to "namespaceSelector" (dict "matchLabels" (dict "kubernetes.io/metadata.name" $target.namespace)) -}}
      {{- else -}}
        {{- $to = set $to "namespaceSelector" (include "__arkcase.network-policy.egress.selector" (dict "name" $name "key" "namespace" "value" $target.namespace) | fromYaml) -}}
      {{- end -}}
    {{- end -}}
    {{- if (hasKey $target "pods") -}}
      {{- $to = set $to "podSelector" (include "__arkcase.network-policy.egress.selector" (dict "name" $name "key" "pods" "value" $target.pods) | fromYaml) -}}
    {{- else if not $to -}}
      {{- /* All the pods in the release's namespace */ -}}
      {{- $to = set $to "podSelector" dict -}}
    {{- end -}}
    {{- $ports := (include "__arkcase.network-policy.egress.ports" (dict "name" $name "ports" $target.ports) | fromYamlArray) -}}
    {{- $result = dict "comment" "Declared explicitly" "to" (list $to) "ports" $ports -}}
  {{- end -}}
  {{- $result | toYaml -}}
{{- end -}}

{{- /*
Render the network policies for an egress target (see above), one per "from" value

Parameter: a dict with four keys:
             - ctx = the root context (either "." or "$")
             - fullname = the release's full name
             - name = the target's name
             - target = the target's declaration
*/ -}}
{{- define "__arkcase.network-policy.egress" -}}
  {{- $ctx := $.ctx -}}
  {{- $name := $.name -}}
  {{- $target := $.target -}}
  {{- $destination := (include "__arkcase.network-policy.egress.destination" $ | fromYaml) -}}

  {{- $from := ($target.from | default "external") -}}
  {{- if not (kindIs "slice" $from) -}}
    {{- $from = list $from -}}
  {{- end -}}

  {{- if $destination }}
    {{- range $f := ($from | uniq) }}
      {{- $f = ($f | toString) }}
      {{- $selector := dict "app.kubernetes.io/instance" $ctx.Release.Name }}
      {{- $suffix := "" }}
      {{- if (eq "external" $f) }}
        {{- $selector = merge $selector (include "__arkcase.network-policy.label.external" $ctx | fromYaml) }}
      {{- else if (eq "release" $f) }}
        {{- $suffix = "-release" }}
      {{- else if (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?(/[a-z0-9]([a-z0-9-]*[a-z0-9])?)?$" $f) }}
        {{- $parts := (splitList "/" $f) }}
        {{- $selector = set $selector "arkcase.com/task" "work" }}
        {{- $selector = set $selector "arkcase.com/subsystem" (first $parts) }}
        {{- if (gt (len $parts) 1) }}
          {{- $selector = set $selector "app.kubernetes.io/part" (last $parts) }}
        {{- end }}
        {{- $suffix = (printf "-%s" ($parts | join "-")) }}
      {{- else }}
        {{- fail (printf "The 'from' value for egress target global.networkPolicy.egress.%s must be 'external', 'release', or 'subsystem[/part]' (%s)" $name $f) }}
      {{- end }}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {{- include "__arkcase.network-policy.metadata" (dict "ctx" $ctx "name" (printf "%s-egress-%s%s" $.fullname $name $suffix)) | nindent 2 }}
spec:
  podSelector:
    matchLabels: {{- $selector | toYaml | nindent 6 }}
  policyTypes: [ "Egress" ]
  egress:
    # global.networkPolicy.egress.{{ $name }}: {{ $destination.comment }}
    - to: {{- $destination.to | toYaml | nindent 8 }}
      ports: {{- $destination.ports | toYaml | nindent 8 }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- /*
Render the baseline network policies for the release, which lock down all its pods (see above)

Parameter: the root context (either "." or "$")
*/ -}}
{{- define "arkcase.network-policy.baseline" -}}
  {{- $ctx := $ -}}
  {{- $conf := (include "arkcase.network-policy.conf" $ctx | fromYaml) -}}
  {{- if $conf.enabled }}
    {{- $fullname := (include "arkcase.fullname" $ctx) }}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {{- include "__arkcase.network-policy.metadata" (dict "ctx" $ctx "name" (printf "%s-baseline" $fullname)) | nindent 2 }}
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: {{ $ctx.Release.Name | quote }}
  policyTypes: [ "Ingress", "Egress" ]
  # No incoming traffic is allowed, except what each service allows for its own pods
  egress:
    # The release's pods, which only accept traffic on the ports their services allow
    - to:
        - {{ include "__arkcase.network-policy.peer.release" $ctx | indent 10 | trim }}
    # Name resolution
    - to: {{- $conf.dns | toYaml | nindent 8 }}
      ports:
        - protocol: UDP
          port: 53
        - protocol: TCP
          port: 53
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {{- include "__arkcase.network-policy.metadata" (dict "ctx" $ctx "name" (printf "%s-external" $fullname)) | nindent 2 }}
spec:
  podSelector:
    matchLabels:
      app.kubernetes.io/instance: {{ $ctx.Release.Name | quote }}
      {{- include "__arkcase.network-policy.label.external" $ctx | nindent 6 }}
  policyTypes: [ "Egress" ]
  egress:
    {{- $destinations := (include "__arkcase.network-policy.external.destinations" $conf.external | fromYaml) }}
    - to:
        # Public addresses: everything but the non-public ones (and the denied ones)
        - ipBlock:
            cidr: "0.0.0.0/0"
            except:
    {{- range $group := $destinations.except }}
              # {{ $group.comment }}
      {{- range $cidr := $group.cidrs }}
              - {{ $cidr | quote }}
      {{- end }}
    {{- end }}
    {{- with $destinations.allow }}
        # Allowed via global.networkPolicy.external.allowPrivate
      {{- range $cidr := . }}
        - ipBlock:
            cidr: {{ $cidr | quote }}
      {{- end }}
    {{- end }}
    {{- include "__arkcase.network-policy.kube-api.policy" (dict "ctx" $ctx "fullname" $fullname) }}
    {{- range $name, $target := $conf.egress }}
      {{- include "__arkcase.network-policy.egress" (dict "ctx" $ctx "fullname" $fullname "name" $name "target" $target) }}
    {{- end }}
  {{- end }}
{{- end -}}

{{- /*
Render the ingress rules for the additional ports declared for a service's pods (see above)

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - model = the service model (see __arkcase.subsystem.service.model)
*/ -}}
{{- define "__arkcase.network-policy.ingress.extra" -}}
  {{- $ctx := $.ctx -}}
  {{- $model := $.model -}}
  {{- $rules := list -}}
  {{- range $i := $model.ingress -}}
    {{- if not (kindIs "map" $i) -}}
      {{- fail (printf "The ingress declarations for service %s must be maps (found a %s)" $model.name (kindOf $i)) -}}
    {{- end -}}
    {{- $label := ($i.name | default $i.port | toString) -}}
    {{- $port := ($i.port | default "" | toString) -}}
    {{- if not (regexMatch "^[1-9][0-9]*$" $port) -}}
      {{- fail (printf "The ingress declaration [%s] for service %s must have a numeric port (%s)" $label $model.name $port) -}}
    {{- end -}}

    {{- $from := ($i.from | default "release") -}}
    {{- $peers := list -}}
    {{- if (kindIs "slice" $from) -}}
      {{- $peers = $from -}}
    {{- else if (eq "release" ($from | toString)) -}}
      {{- $peers = list (include "__arkcase.network-policy.peer.release" $ctx | fromYaml) -}}
    {{- else if (eq "peers" ($from | toString)) -}}
      {{- $peers = list (dict "podSelector" (dict "matchLabels" $model.selector)) -}}
    {{- else -}}
      {{- fail (printf "The 'from' value for ingress declaration [%s] for service %s must be 'release', 'peers', or a list of NetworkPolicyPeer declarations (%s)" $label $model.name ($from | toString)) -}}
    {{- end -}}

    {{- $rules = append $rules (dict "from" $peers "ports" (list (dict "protocol" ($i.protocol | default "TCP") "port" (atoi $port)))) -}}
  {{- end -}}
  {{- $rules | toYaml -}}
{{- end -}}

{{- /*
The name of the Service a model actually renders, to name its policy after: the headless one, for
services rendered only for DNS lookups (whose regular name may well belong to another service)
*/ -}}
{{- define "__arkcase.network-policy.service.name" -}}
  {{- (not (empty $.dnsOnly)) | ternary $.headless $.name -}}
{{- end -}}

{{- /*
Render the network policy that allows access to the pods behind a service, on its ports

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - model = the service model (see __arkcase.subsystem.service.model)
*/ -}}
{{- define "arkcase.network-policy.service" -}}
  {{- $ctx := $.ctx -}}
  {{- $model := $.model -}}
  {{- if and $model (not $model.external) $model.ports (include "arkcase.network-policy.enabled" $ctx) }}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {{- include "__arkcase.network-policy.metadata" (dict "ctx" $ctx "name" (printf "%s-ingress" (include "__arkcase.network-policy.service.name" $model))) | nindent 2 }}
spec:
  podSelector:
    matchLabels: {{- $model.selector | toYaml | nindent 6 }}
  policyTypes: [ "Ingress" ]
    {{- /* The service's ports, from the release's pods */ -}}
    {{- $rules := list (dict "from" (list (include "__arkcase.network-policy.peer.release" $ctx | fromYaml)) "ports" (include "__arkcase.network-policy.ports" $model.ports | fromYamlArray)) }}
    {{- /* Ports the service doesn't publish */ -}}
    {{- $rules = concat $rules (include "__arkcase.network-policy.ingress.extra" (dict "ctx" $ctx "model" $model) | fromYamlArray) }}
    {{- /* Ports the Ingress routes to, from anywhere: its controller may be in-cluster, or a cloud load balancer */ -}}
    {{- with (include "__arkcase.network-policy.ingress.published" (merge (dict "ctx" $ctx) $model) | fromYamlArray) }}
      {{- $rules = append $rules (dict "ports" (include "__arkcase.network-policy.ports" . | fromYamlArray)) }}
    {{- end }}
  # The service's ports (from the release's pods), the ports it doesn't publish (see service[.part].ingress),
  # and the ports the Ingress routes to (from anywhere: its controller may be in-cluster, or a cloud load balancer)
  ingress: {{- include "__arkcase.network-policy.rules.consolidate" (dict "rules" $rules "peers" "from") | nindent 4 }}
  {{- end }}
{{- end -}}

{{- /*
Consolidate a list of NetworkPolicy rules without changing what they allow: rules with the same
peers pool their ports, and the ports open to everyone (in rules without peers) are dropped from
the other rules. A rule left without ports is dropped altogether, since a rule that lists no ports
allows all of them. Rules that list no ports to begin with are kept as they are.

Parameter: a dict with two keys:
             - rules = the list of rules (ingress or egress)
             - peers = the name of the rules' peers key ("from" for ingress, "to" for egress)
*/ -}}
{{- define "__arkcase.network-policy.rules.consolidate" -}}
  {{- $key := $.peers -}}
  {{- $order := list -}}
  {{- $peers := dict -}}
  {{- $ports := dict -}}
  {{- $allPorts := list -}}
  {{- range $r := $.rules -}}
    {{- if not $r.ports -}}
      {{- $allPorts = append $allPorts $r -}}
      {{- continue -}}
    {{- end -}}
    {{- /* Rules without peers allow everyone */ -}}
    {{- $id := "" -}}
    {{- if and (hasKey $r $key) (get $r $key) -}}
      {{- $id = (get $r $key | toJson) -}}
    {{- end -}}
    {{- if not (hasKey $ports $id) -}}
      {{- $order = append $order $id -}}
      {{- $peers = set $peers $id (get $r $key) -}}
      {{- $ports = set $ports $id list -}}
    {{- end -}}
    {{- $ports = set $ports $id (concat (get $ports $id) $r.ports) -}}
  {{- end -}}

  {{- $open := (get $ports "" | default list) -}}
  {{- $result := list -}}
  {{- range $id := $order -}}
    {{- $p := list -}}
    {{- range $port := (get $ports $id | uniq) -}}
      {{- if or (not $id) (not (has $port $open)) -}}
        {{- $p = append $p $port -}}
      {{- end -}}
    {{- end -}}
    {{- if not $p -}}
      {{- /* All its ports are open to everyone already */ -}}
      {{- continue -}}
    {{- end -}}
    {{- $rule := dict "ports" $p -}}
    {{- if $id -}}
      {{- $rule = set $rule $key (get $peers $id) -}}
    {{- end -}}
    {{- $result = append $result $rule -}}
  {{- end -}}
  {{- concat $result $allPorts | toYaml -}}
{{- end -}}

{{- /*
Compute the service's ports (as declared for the service) that the release's Ingress routes to,
matching the Ingress' backends (see arkcase.app.ingress.backends) against the names of the
Services the model actually renders, and their ports by number or name.

Parameter: the service model (see __arkcase.subsystem.service.model), with "ctx" added
*/ -}}
{{- define "__arkcase.network-policy.ingress.published" -}}
  {{- $model := $ -}}
  {{- $names := list -}}
  {{- if not $model.dnsOnly -}}
    {{- $names = append $names $model.name -}}
  {{- end -}}
  {{- if not $model.noDns -}}
    {{- $names = append $names $model.headless -}}
  {{- end -}}
  {{- $ports := list -}}
  {{- range $backend := (include "arkcase.app.ingress.backends" $model.ctx | fromYamlArray) -}}
    {{- if not (has $backend.name $names) -}}
      {{- continue -}}
    {{- end -}}
    {{- range $p := $model.ports -}}
      {{- if or (and $backend.port.number (eq (int $backend.port.number) (int $p.port))) (and $backend.port.name (eq ($backend.port.name | toString) ($p.name | toString))) -}}
        {{- $ports = append $ports $p -}}
      {{- end -}}
    {{- end -}}
  {{- end -}}
  {{- $ports | uniq | toYaml -}}
{{- end -}}


{{- /*
Render the policy that allows the release's pods bearing the arkcase.com/kube-api-access label to reach
the Kubernetes API. If Kyverno's GeneratingPolicy (policies.kyverno.io/v1, Kyverno 1.19.1 or later) is
available, a GeneratingPolicy keeps a NetworkPolicy in sync with the API's actual endpoints (the
default/kubernetes EndpointSlice) and the "kubernetes" Service's address. Otherwise, the API's endpoints
can't be tracked, so the policy fails open towards the private network ranges.

Parameter: a dict with two keys:
             - ctx = the root context (either "." or "$")
             - fullname = the base name for the policies
*/ -}}
{{- define "__arkcase.network-policy.kube-api.policy" -}}
  {{- $ctx := $.ctx -}}
  {{- $selector := (merge (dict "app.kubernetes.io/instance" $ctx.Release.Name) (include "__arkcase.network-policy.label.kube-api" $ctx | fromYaml)) -}}
  {{- if ($ctx.Capabilities.APIVersions.Has "policies.kyverno.io/v1/GeneratingPolicy") }}
    {{- $name := (printf "%s-kube-api" $.fullname) }}
    {{- /* Kyverno manages the generated NetworkPolicy, not Helm */ -}}
    {{- $networkPolicyLabels := (omit (include "arkcase.labels" $ctx | fromYaml) "app.kubernetes.io/managed-by") }}
---
apiVersion: policies.kyverno.io/v1
kind: GeneratingPolicy
metadata:
  # It's cluster-scoped, so it must be unique across namespaces
  name: {{ printf "%s-%s" $ctx.Release.Namespace $name | quote }}
  labels: {{- include "arkcase.labels" $ctx | nindent 4 }}
    {{- with ($ctx.Values.labels).common }}
      {{- toYaml . | nindent 4 }}
    {{- end }}
    {{- with ($ctx.Values.annotations).common }}
  annotations: {{- toYaml . | nindent 4 }}
    {{- end }}
spec:
  evaluation:
    # Create the NetworkPolicy right away, keep it in sync with the endpoints, and delete it along with this policy
    generateExisting:
      enabled: true
    synchronize:
      enabled: true
    orphanDownstreamOnPolicyDelete:
      enabled: false
  matchConstraints:
    # Only the API's EndpointSlice, so no other EndpointSlice's changes ever reach Kyverno on our account
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: "default"
    objectSelector:
      matchLabels:
        kubernetes.io/service-name: "kubernetes"
    resourceRules:
      - apiGroups: [ "discovery.k8s.io" ]
        apiVersions: [ "v1" ]
        # UPDATE must always be included, lest a no-op update delete the generated NetworkPolicy
        operations: [ "CREATE", "UPDATE" ]
        resources: [ "endpointslices" ]
        resourceNames: [ "kubernetes" ]
  variables:
    # Each endpoint's first address (they're fungible), and the ports they serve the API on
    - name: addresses
      expression: >-
        (has(object.endpoints) ? object.endpoints : []).filter(e, has(e.addresses) && size(e.addresses) > 0).map(e, e.addresses[0])
    - name: endpointPorts
      expression: >-
        (has(object.ports) ? object.ports : []).filter(p, has(p.port)).map(p, dyn({"protocol": dyn(has(p.protocol) ? p.protocol : "TCP"), "port": dyn(p.port)}))
    # The "kubernetes" Service's address, for CNIs that apply policies before translating it to the endpoints'
    - name: service
      expression: >-
        resource.Get("v1", "services", "default", "kubernetes")
    - name: servicePorts
      expression: >-
        variables.service.spec.ports.map(p, dyn({"protocol": dyn(has(p.protocol) ? p.protocol : "TCP"), "port": dyn(p.port)}))
    - name: endpointPeers
      expression: >-
        variables.addresses.map(a, dyn({"ipBlock": dyn({"cidr": dyn(a + (a.contains(":") ? "/128" : "/32"))})}))
    - name: servicePeers
      expression: >-
        [ dyn({"ipBlock": dyn({"cidr": dyn(variables.service.spec.clusterIP + (variables.service.spec.clusterIP.contains(":") ? "/128" : "/32"))})}) ]
    # A single rule if the endpoints serve the API on the same ports as the Service (i.e. 443 on EKS)
    - name: egress
      expression: >-
        size(variables.endpointPeers) == 0
          ? [ dyn({"to": dyn(variables.servicePeers), "ports": dyn(variables.servicePorts)}) ]
          : (variables.endpointPorts == variables.servicePorts
            ? [ dyn({"to": dyn(variables.endpointPeers + variables.servicePeers), "ports": dyn(variables.servicePorts)}) ]
            : [ dyn({"to": dyn(variables.endpointPeers), "ports": dyn(variables.endpointPorts)}),
                dyn({"to": dyn(variables.servicePeers), "ports": dyn(variables.servicePorts)}) ])
    - name: networkPolicy
      expression: >-
        {
          "apiVersion": dyn("networking.k8s.io/v1"),
          "kind": dyn("NetworkPolicy"),
          "metadata": dyn({
            "name": dyn({{ $name | toJson }}),
            "labels": dyn({{ $networkPolicyLabels | toJson }})
          }),
          "spec": dyn({
            "podSelector": dyn({ "matchLabels": dyn({{ $selector | toJson }}) }),
            "policyTypes": dyn([ "Egress" ]),
            "egress": dyn(variables.egress)
          })
        }
  generate:
    - expression: >-
        generator.Apply({{ $ctx.Release.Namespace | toJson }}, [ variables.networkPolicy ])
  {{- else }}
    {{- $kubeApi := (include "__arkcase.network-policy.kube-api" $ctx | fromYamlArray) }}
---
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {{- include "__arkcase.network-policy.metadata" (dict "ctx" $ctx "name" (printf "%s-kube-api-fail-open" $.fullname)) | nindent 2 }}
spec:
  podSelector:
    matchLabels: {{- $selector | toYaml | nindent 6 }}
  policyTypes: [ "Egress" ]
  egress:
    # Kyverno isn't available to track the Kubernetes API's endpoints, so allow the private networks they live in (fail open)
    - to:
    {{- range $group := $kubeApi }}
        # {{ $group.comment }}
      {{- range $cidr := $group.cidrs }}
        - ipBlock:
            cidr: {{ $cidr | quote }}
      {{- end }}
    {{- end }}
  {{- end }}
{{- end -}}
