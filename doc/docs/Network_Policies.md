# [ArkCase](https://www.arkcase.com/) Network Policies

## Table of Contents

* [Introduction](#introduction)
* [Requirements](#requirements)
* [What's Allowed by Default](#defaults)
* [Enabling and Disabling](#enabling)
* [Name Resolution](#dns)
* [Access Beyond the Release](#external)
    * [Public Addresses](#external-public)
    * [Private Addresses](#external-private)
* [The Kubernetes API](#kube-api)
* [Other Destinations (Egress Targets)](#egress)
    * [Services](#egress-service)
    * [Explicit Destinations](#egress-explicit)
    * [IP Ranges](#egress-cidrs)
    * [Which Pods Get Access](#egress-from)
    * [Switching Targets Off](#egress-enabled)
* [Ports a Service Doesn't Publish (Chart Development)](#unpublished-ports)
* [Known Limitations](#limitations)

## <a name="introduction"></a>Introduction

The charts lock down the deployment's pods with [Kubernetes NetworkPolicies](https://kubernetes.io/docs/concepts/services-networking/network-policies/): everything is closed by default, and then opened up one service at a time, only as far as each one needs. This document describes what's allowed, and how to allow more when your environment requires it.

As with any community-release project, Issues and PRs are always welcome to help move this code further along.

## <a name="requirements"></a>Requirements

NetworkPolicies are only enforced if the cluster's network plugin (CNI) supports them, such as [Calico](https://www.tigera.io/project-calico/), [Cilium](https://cilium.io/), or the [Amazon VPC CNI](https://docs.aws.amazon.com/eks/latest/userguide/cni-network-policy.html) with network policy support enabled. With a plugin that doesn't (i.e. plain Flannel), the policies are still deployed, but have no effect.

## <a name="defaults"></a>What's Allowed by Default

* All of the deployment's pods may reach each other, but only on the ports each one publishes through its Service.
* All of the deployment's pods may resolve names through the cluster's DNS.
* Clustered pods may reach their own peers on the ports used for clustering, even those their Service doesn't publish (see [Clustering](Clustering.md), and [below](#unpublished-ports)).
* Nothing outside of the deployment may reach its pods (not even other pods in the same namespace), except on the ports published through the deployment's Ingress (see [Ingress and SSL/TLS Access](Ingress.md)). Since the ingress controller's location (namespace, pod labels, cloud load balancer addresses) isn't known, those ports are open to everyone. NodePort and LoadBalancer services get no such exception.
* Nothing outside of the deployment may be reached by its pods, except as described [below](#external) for the pods that require it (i.e. ArkCase itself, which talks to e-mail and SSO servers, and other services).
* Pods may only use the Kubernetes API if their chart declares they need it (see [below](#kube-api)). The other pods don't even get a service account token mounted.

## <a name="enabling"></a>Enabling and Disabling

The policies are deployed by default. They may be disabled altogether:

```yaml
global:
  networkPolicy:
    enabled: false
```

Or, more simply, `--set global.networkPolicy=false`.

## <a name="dns"></a>Name Resolution

By default, the pods may reach the `kube-dns` pods in the `kube-system` namespace, on port 53 (UDP and TCP). If your cluster's DNS lives elsewhere, you may describe where using a list of [NetworkPolicyPeer](https://kubernetes.io/docs/reference/kubernetes-api/policy-resources/network-policy-v1/#NetworkPolicySpec) declarations, which replaces the default:

```yaml
global:
  networkPolicy:
    dns:
      - namespaceSelector:
          matchLabels:
            kubernetes.io/metadata.name: "dns-system"
        podSelector:
          matchLabels:
            app: "coredns"
```

## <a name="external"></a>Access Beyond the Release

Only the pods whose chart requires it (currently, only ArkCase's `core` chart) may reach addresses outside of the deployment. They're labeled `arkcase.com/external-access: "true"`.

### <a name="external-public"></a>Public Addresses

Those pods may reach any public IPv4 address. Public addresses are all except the ones reserved for private networks (i.e. `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `100.64.0.0/10`), link-local addresses (including the cloud instance metadata service at `169.254.169.254`), loopback, multicast, and the other ranges [IANA](https://www.iana.org/assignments/iana-ipv4-special-registry/) reserves as not globally reachable. You may deny specific public ranges:

```yaml
global:
  networkPolicy:
    external:
      # Each CIDR (or single address, i.e. a /32) must be public (the non-public ones are denied already)
      denyPublic:
        - "203.0.113.0/24"
```

IPv6 addresses can't be reached for now.

### <a name="external-private"></a>Private Addresses

Private addresses outside of the cluster (i.e. a database server, or an LDAP server in your network) must be allowed explicitly:

```yaml
global:
  networkPolicy:
    external:
      # Each CIDR (or single address, i.e. a /32) must be within a non-public range (the public ones are allowed already)
      allowPrivate:
        - "10.0.32.0/20"
```

These ranges are open on all ports, to all the pods with access beyond the release. To open them only on some ports, or to other pods, use an [IP range target](#egress-cidrs) instead.

***NOTE**: on AWS, some services' addresses are private when reached from within the VPC, even when they also have public ones: RDS instances always resolve to their private addresses, and so do services reached through interface VPC endpoints with private DNS enabled (i.e. SQS, SES, STS). Allow the subnets those live in (i.e. the RDS subnet group's), rather than individual addresses, since an RDS instance's address changes when it fails over. Avoid allowing subnets that also hold pods, since that would also open access to pods in other namespaces (with the VPC CNI, pods get their addresses from the VPC's subnets).*

## <a name="kube-api"></a>The Kubernetes API

The pods whose chart declares they need the Kubernetes API are labeled `arkcase.com/kube-api-access: "true"`, and get their service account token mounted. The other pods get neither. Currently, those are:

* `core`: its configuration server reads ConfigMaps and Secrets, and Tomcat and JGroups (`KUBE_PING`) discover their cluster peers through the API
* `messaging`: Artemis discovers its cluster peers through the API (JGroups `KUBE_PING`)
* `reports`: Pentaho's Tomcat discovers its cluster peers through the API

The API's addresses aren't pods, and they may change at any time (i.e. when control plane nodes are replaced). How access to them is granted depends on whether [Kyverno](https://kyverno.io/) is available in the cluster:

* With Kyverno **1.19.1** or later (Helm chart **3.9.2** or later), the deployment includes a `GeneratingPolicy` which creates a NetworkPolicy that allows access to the API's current addresses, and keeps it in sync as they change. The `GeneratingPolicy` is cluster-scoped, and named `${namespace}-${fullname}-kube-api` (see [below](#egress) for `${fullname}`). No additional permissions need to be granted to Kyverno.
* Without Kyverno, access "fails open": those pods may reach all addresses in the private network ranges, on all ports.

## <a name="egress"></a>Other Destinations (Egress Targets)

Destinations outside of the deployment may be made reachable by declaring them as egress targets: pods in other namespaces (or deployed by other releases in the same namespace), such as a self-hosted LLM, or IP ranges, such as a cloud storage service's. Unlike [access beyond the release](#external), each target opens only its own destinations, on its own ports, to the pods it names. Targets are a map of target names (lowercase alphanumerics and dashes) to their descriptions, each of which takes one of the three forms below. Each one renders its own NetworkPolicy(ies), named `${fullname}-egress-${target}`, where `${fullname}` is the release's name followed by `-app` (i.e. `arkcase-app` for a release named `arkcase`), or just the release's name if it already contains `app`.

### <a name="egress-service"></a>Services

A target may be described by a Service, whose pods are reached on its target ports:

```yaml
global:
  networkPolicy:
    egress:
      ollama:
        # "namespace/name", or just "name" for the deployment's namespace
        service: "ai/ollama"
```

The Service is looked up when the chart is deployed, to find its namespace, its pod selector, and its target ports (NetworkPolicies apply to the pods' ports, not the Service's). It must exist by then, and select pods (ExternalName Services, and Services without a selector, can't be used), or the deployment fails. Offline renders (i.e. `helm template`) can't look it up, so they leave its policy out.

### <a name="egress-explicit"></a>Explicit Destinations

A target may also describe its pods directly, in which case its ports must be declared:

```yaml
global:
  networkPolicy:
    egress:
      metrics:
        # Optional: a namespace name, or a LabelSelector for namespaces. The
        # default is the deployment's namespace.
        namespace: "monitoring"
        # Optional: a LabelSelector for the pods. The default is all of them.
        pods:
          matchLabels:
            app: "prometheus"
        # Each port may be a number, a (container port) name, or a NetworkPolicyPort
        # declaration (TCP is the default protocol)
        ports:
          - 9090
          - "metrics"
          - port: 9091
            protocol: "UDP"
          - port: 30000
            endPort: 30100
```

### <a name="egress-cidrs"></a>IP Ranges

A target may also be a set of IPv4 ranges (public or private), in which case its ports must be declared as well (as for [explicit destinations](#egress-explicit)). The ranges may be given directly, or read from ConfigMaps or Secrets (i.e. ones kept up to date by whatever provisions the cluster), in any combination:

```yaml
global:
  networkPolicy:
    egress:
      s3:
        cidrs:
          # A range, or a single address (i.e. a /32)
          - "52.216.0.0/15"
          # Ranges, grouped
          - list:
              - "3.5.0.0/19"
              - "203.0.113.25"
          # Ranges read from a ConfigMap (or a secret)
          - configMap:
              namespace: "arkcase-system"   # Required
              name: "aws-ip-ranges"         # Required
              # Optional: the keys to read (all of them, by default)
              keys:
                # A key
                - "s3"
                # The keys matching a regular expression, if any (/regex/i ignores case)
                - "/^s3-/"
          - secret:
              namespace: "arkcase-system"
              name: "partner-networks"
        ports: [ 443 ]
        from: "vsdb/milvus"
```

Key patterns are regular expressions (in [Go's syntax](https://pkg.go.dev/regexp/syntax)) between slashes, optionally followed by `i` to ignore case. They match any part of a key's name, so anchor them with `^` and `$` to match it whole (i.e. `/^s3-/` matches `s3-us-east-1`, but not `legacy-s3-backup`). A pattern may match any number of keys, even none, and each key is read once, however many times it's named or matched.

Each key holds CIDRs (or single addresses) separated by whitespace (including line breaks) or commas, with optional comments from `#` to the end of the line:

```yaml
apiVersion: v1
kind: ConfigMap
metadata:
  name: "aws-ip-ranges"
  namespace: "arkcase-system"
data:
  s3: |
    # com.amazonaws.us-east-1.s3
    52.216.0.0/15
    3.5.0.0/19
```

They're looked up when the chart is deployed (so `helm install` or `helm upgrade` picks up their current contents), and the deployment fails if a ConfigMap or Secret doesn't exist, if any of the CIDRs it holds is invalid, or if a key pattern isn't a valid regular expression. Keys that don't exist (whether named, or not matched by a pattern), or that hold no CIDRs, add nothing: only valid CIDRs affect the policy. A target left without any ranges gets no policy, so it opens nothing (it never opens everything). The account that deploys the chart must be allowed to read them. Offline renders (i.e. `helm template`) can't look them up, so they leave the target's policy out.

For instance, the S3 ranges for a region are published by AWS:

```bash
curl -s https://ip-ranges.amazonaws.com/ip-ranges.json | jq -r '.prefixes[] | select(.service == "S3" and .region == "us-east-1") | .ip_prefix'
```

They're also available to Terraform as the managed prefix list `com.amazonaws.${region}.s3` (which is also what S3 gateway endpoints route by), which may keep a ConfigMap like the one above up to date:

```hcl
data "aws_ec2_managed_prefix_list" "s3" {
  name = "com.amazonaws.${var.region}.s3"
}

resource "kubernetes_config_map_v1" "aws_ip_ranges" {
  metadata {
    name      = "aws-ip-ranges"
    namespace = "arkcase-system"
  }
  data = {
    s3 = join("\n", sort([for e in data.aws_ec2_managed_prefix_list.s3.entries : e.cidr]))
  }
}
```

If S3 is reached through an interface VPC endpoint with private DNS instead, use the endpoint's addresses (or its subnets).

There's no way to leave addresses out of a target's ranges (ranges within others are simply redundant): declare (or maintain, in the ConfigMaps or Secrets) only the ranges to be reached, as finely grained as needed.

***NOTE**: private ranges that overlap the subnets the pods live in (on EKS with the VPC CNI, pods get their addresses from the VPC's subnets) also open access to the pods in other namespaces with those addresses. Declare the subnets the destinations live in (i.e. an RDS subnet group's), rather than broader ranges.*

### <a name="egress-from"></a>Which Pods Get Access

By default, a target may be reached by the pods with [access beyond the release](#external). Its `from` value may select other pods instead (either one value, or a list of them):

* `external`: the pods with access beyond the release (the default)
* `release`: all of the deployment's pods
* `${subsystem}`: the pods of a single subsystem (i.e. `core`, `reports`), not including its test pods
* `${subsystem}/${part}`: the pods of a single part of a subsystem that has several (i.e. `reports/etl`)

```yaml
global:
  networkPolicy:
    egress:
      ollama:
        service: "ai/ollama"
        from: [ "core", "reports" ]
```

Each `from` value (other than `external`) renders its own NetworkPolicy, named `${fullname}-egress-${target}-${from}` (i.e. `arkcase-app-egress-ollama-core`, with any `/` replaced by `-`).

***NOTE**: the target's own namespace may have NetworkPolicies of its own, which must also allow the deployment's pods in.*

### <a name="egress-enabled"></a>Switching Targets Off

Each target may be switched off via its `enabled` flag (`true` by default). The rest of a switched off target isn't even validated, so another values file may switch off a target declared elsewhere without repeating it:

```yaml
global:
  networkPolicy:
    egress:
      ollama:
        enabled: false
```

Setting a target to `null` in a values file removes it altogether.

## <a name="unpublished-ports"></a>Ports a Service Doesn't Publish (Chart Development)

Each chart opens its Service's ports to the rest of the deployment. Ports the pods use without publishing them through the Service (i.e. for clustering, or monitoring) may be opened in the chart's `values.yaml`, under `service.ingress` (or `service.${part}.ingress`, for charts with several parts):

```yaml
service:
  ingress:
    - name: "cluster"     # Optional, for documentation
      protocol: "TCP"     # Optional, TCP by default
      port: 61617         # The pod's port
      from: "peers"       # Optional: "release" (the default: any of the deployment's pods),
                          # "peers" (only the pods behind the same Service), or a list of
                          # NetworkPolicyPeer declarations (i.e. a monitoring namespace)
```

The charts use this to open the ports their clustering needs:

| Chart | Port(s) | From | Purpose |
|---|---|---|---|
| `core` (`main` and `portal`) | 4000 | Peers | Tomcat session replication (SimpleTcpCluster's receiver) |
| `core` (`main`) | 7800, 7900 | Peers | JGroups' transport, and its failure detection (FD_SOCK2) |
| `reports` (`main`) | 4000 | Peers | Tomcat session replication (SimpleTcpCluster's receiver) |
| `zookeeper` | 2888, 3888 | Peers | Quorum and leader election |
| `zookeeper` | 2281 | The deployment | Client connections over TLS (`secureClientPort`) |

## <a name="limitations"></a>Known Limitations

* [Externally-provided services](External_Services.md) are only reachable from the pods with [access beyond the release](#external), and only on public addresses unless their private ones are [allowed](#external-private). Pods of other subsystems that consume them directly (i.e. Pentaho's connection to an external database) need an [IP range target](#egress-cidrs) to reach them.
* Monitoring systems in other namespaces can't scrape the pods' metrics.
* IPv6 egress beyond the release is closed.
