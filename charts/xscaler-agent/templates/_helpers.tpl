{{/* Common name helpers */}}
{{- define "xscaler-agent.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "xscaler-agent.fullname" -}}
{{- if .Values.fullnameOverride -}}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name (include "xscaler-agent.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}

{{- define "xscaler-agent.labels" -}}
app.kubernetes.io/name: {{ include "xscaler-agent.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" }}
{{- end -}}

{{- define "xscaler-agent.serviceAccountName" -}}
{{- default (include "xscaler-agent.fullname" .) .Values.serviceAccount.name -}}
{{- end -}}

{{/*
Image tag. Defaults to the chart's appVersion (the release version the image
was published under), so releases drive the tag — set image.tag only to pin a
one-off (e.g. a locally built dev tag).
*/}}
{{- define "xscaler-agent.imageTag" -}}
{{- .Values.image.tag | default .Chart.AppVersion -}}
{{- end -}}

{{/*
"true" when image.repository is the xscaler-collector image (every build has
OBI, supervisor 0.163+), empty for the legacy xscaler-agent images.
*/}}
{{- define "xscaler-agent.collectorImage" -}}
{{- $flavor := .Values.image.flavor | default "" -}}
{{- if eq $flavor "collector" -}}true
{{- else if eq $flavor "legacy" -}}
{{- else if not (hasSuffix "/xscaler-agent" .Values.image.repository) -}}true
{{- end -}}
{{- end -}}

{{/*
Node agent image. On the legacy xscaler-agent images the OBI eBPF receiver
ships only in the `-ebpf` variant, so the DaemonSet uses `<tag>-ebpf` when eBPF
is on. xscaler-collector has OBI in every build and one tag. The cluster
Deployment always uses the plain tag.
*/}}
{{- define "xscaler-agent.nodeImage" -}}
{{- $tag := include "xscaler-agent.imageTag" . -}}
{{- if and .Values.nodeAgent.ebpf.enabled (not (include "xscaler-agent.collectorImage" .)) -}}
{{- $tag = printf "%s-ebpf" $tag -}}
{{- end -}}
{{- printf "%s:%s" .Values.image.repository $tag -}}
{{- end -}}

{{/* Cluster agent image: always the plain (non-ebpf) tag. */}}
{{- define "xscaler-agent.clusterImage" -}}
{{- printf "%s:%s" .Values.image.repository (include "xscaler-agent.imageTag" .) -}}
{{- end -}}

{{/* Secret name holding the enrollment token (existing or chart-created) */}}
{{- define "xscaler-agent.secretName" -}}
{{- if .Values.existingSecret.name -}}
{{- .Values.existingSecret.name -}}
{{- else -}}
{{- printf "%s-enrollment" (include "xscaler-agent.fullname" .) -}}
{{- end -}}
{{- end -}}

{{/*
kube-state-metrics subchart values, or an empty dict when the dependency is
absent. `kube-state-metrics` is hyphenated, so it needs `index`, not `.foo`.
*/}}
{{- define "xscaler-agent.ksmValues" -}}
{{- default dict (index .Values "kube-state-metrics") | toYaml -}}
{{- end -}}

{{/*
Service name of the kube-state-metrics subchart. Mirrors that chart's own
fullname helper — the value has to be computed here rather than read from it,
since a parent template can't call a subchart's defines.
*/}}
{{- define "xscaler-agent.ksmFullname" -}}
{{- $ksm := include "xscaler-agent.ksmValues" . | fromYaml -}}
{{- if $ksm.fullnameOverride -}}
{{- $ksm.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name := default "kube-state-metrics" $ksm.nameOverride -}}
{{- if contains $name .Release.Name -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
dbAgent.credentials, validated and defaulted, as a YAML list of
{name, secretName, key, files}. A name becomes a volume name and a path segment, so
it must be a DNS label short enough for "db-cred-<name>" (63 chars), and
unique. Read back with fromYamlArray.
*/}}
{{- define "xscaler-agent.dbCredentials" -}}
{{- $out := list -}}
{{- $seen := dict -}}
{{- range $i, $c := (.Values.dbAgent.credentials | default list) -}}
{{- $name := toString (required (printf "dbAgent.credentials[%d].name is required" $i) $c.name) -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]{0,53}[a-z0-9])?$" $name) -}}
{{- fail (printf "dbAgent.credentials[%d].name %q: use lowercase letters, digits and '-', start and end with a letter or digit, at most 55 characters" $i $name) -}}
{{- end -}}
{{- if hasKey $seen $name -}}
{{- fail (printf "dbAgent.credentials: name %q is listed twice" $name) -}}
{{- end -}}
{{- $_ := set $seen $name true -}}
{{- $secret := toString (required (printf "dbAgent.credentials[%d].secretName is required" $i) $c.secretName) -}}
{{- if and (hasKey $c "files") (not (kindIs "bool" $c.files)) -}}
{{- fail (printf "dbAgent.credentials[%d].files: true or false" $i) -}}
{{- end -}}
{{- $out = append $out (dict "name" $name "secretName" $secret "key" (toString ($c.key | default "password")) "files" (eq $c.files true)) -}}
{{- end -}}
{{- toYaml $out -}}
{{- end -}}

{{/* host:port a pushed prometheus receiver should scrape kube-state-metrics at */}}
{{- define "xscaler-agent.ksmEndpoint" -}}
{{- $ksm := include "xscaler-agent.ksmValues" . | fromYaml -}}
{{- $port := 8080 -}}
{{- if $ksm.service -}}
{{- $port = default 8080 $ksm.service.port -}}
{{- end -}}
{{- printf "%s.%s.svc.cluster.local:%v" (include "xscaler-agent.ksmFullname" .) .Release.Namespace $port -}}
{{- end -}}

{{/*
supervisor.yaml body. Arg is a dict: { "ctx": $, "role": "node"|"cluster" }.
The bearer token is injected at runtime from a Secret via env expansion
(${XSCALER_ENROLLMENT_TOKEN}), which the supervisor resolves in headers.
*/}}
{{- define "xscaler-agent.supervisorConfig" -}}
{{- $ctx := .ctx -}}
{{- $role := .role -}}
server:
  endpoint: {{ $ctx.Values.opampEndpoint | quote }}
  headers:
    Authorization: "Bearer ${XSCALER_ENROLLMENT_TOKEN}"

capabilities:
  accepts_remote_config: true
  reports_effective_config: true
  {{- if not (include "xscaler-agent.collectorImage" $ctx) }}
  # The 0.151 supervisor in the legacy images needs this to send config status;
  # 0.163 sends it whenever accepts_remote_config is on and refuses to start
  # when it is set.
  reports_remote_config: true
  {{- end }}
  reports_health: true
  # Required since OTEL 0.151: heartbeat is opt-in. Without it the supervisor
  # connects once and goes silent, so agent-api's stale sweep marks it offline.
  reports_heartbeat: true
  # The collector's component list, recorded by agent-api's inventory.
  reports_available_components: true

agent:
  {{- if include "xscaler-agent.collectorImage" $ctx }}
  executable: /usr/local/bin/xscaler-collector
  {{- else }}
  executable: /usr/local/bin/otelcol-contrib
  {{- end }}
  # How long a pushed config has to start healthy. The supervisor decides
  # when this ends: healthy then is applied, else failed (a status only:
  # automatic rollback is off). So a rollout shows applying this long. The
  # default 5s is about a database agent's restart, when each receiver
  # connects to its database again, and working configs were reported failed.
  config_apply_timeout: 30s
  description:
    identifying_attributes:
      service.name: io.opentelemetry.collector
    non_identifying_attributes:
      role: {{ $role | quote }}
      # The cluster this agent runs in, for agent-api's inventory and so pushed
      # configs can be matched per cluster.
      k8s.cluster.name: {{ include "xscaler-agent.clusterName" $ctx | quote }}
      agent_name: {{ printf "%s-%s" (include "xscaler-agent.fullname" $ctx) $role | quote }}
      {{- range $k, $v := $ctx.Values.labels }}
      {{ $k }}: {{ $v | quote }}
      {{- end }}
      {{- if include "xscaler-agent.collectorImage" $ctx }}
      # agent-api reads this to offer the xscaler_policy processor. Only the
      # xscaler-collector image has it (legacy 0.151 images do not), and it
      # sits after the user labels so values.yaml cannot override it.
      xscaler.distribution: "xscaler-collector"
      {{- end }}
      {{- if eq $role $ctx.Values.nodeAgent.name }}
      # Capability flag: this pod spec sets K8S_NODE_IP, so a pushed config may
      # dial the node by IP. Assignments select it with `Exists`. Node role only
      # (the cluster Deployment has no such var), and placed after the user
      # labels so values.yaml cannot contradict the pod spec.
      node_ip: "true"
      # The node's IP (status.hostIP), resolved by the supervisor from the pod's
      # env when it loads this file. agent-api renders the kubelet endpoint of
      # a pushed config from its address family: "https://[ip]:10250" for IPv6,
      # "https://ip:10250" for IPv4. No one literal form parses on both.
      k8s.node.ip: "${env:K8S_NODE_IP}"
      {{- end }}
      {{- if and (eq $role $ctx.Values.clusterAgent.name) (dig "enabled" false (default dict (index $ctx.Values "kube-state-metrics"))) }}
      # Capability flag: this release installs the kube-state-metrics subchart,
      # so a pushed prometheus receiver can scrape it at the endpoint below.
      # Cluster role only — one exporter wants one scraper, not one per node.
      # Chart-emitted like node_ip, and placed after the user labels so
      # values.yaml cannot contradict what is actually deployed.
      kube_state_metrics: "true"
      kube_state_metrics_endpoint: {{ include "xscaler-agent.ksmEndpoint" $ctx | quote }}
      {{- end }}
      {{- if and (eq $role $ctx.Values.clusterAgent.name) (dig "enabled" false (default dict (index $ctx.Values "opencost"))) }}
      # This release's OpenCost, so the cluster agent scrapes only it: with a
      # second OpenCost in the cluster every cost would count twice.
      opencost_endpoint: {{ include "xscaler-agent.opencostEndpoint" $ctx | quote }}
      {{- end }}
      {{- if eq $role $ctx.Values.dbAgent.name }}
      {{- $names := list }}
      {{- $files := list }}
      {{- range (include "xscaler-agent.dbCredentials" $ctx | fromYamlArray) }}
      {{- $names = append $names .name }}
      {{- if .files }}{{ $files = append $files .name }}{{ end }}
      {{- end }}
      {{- if $names }}
      # The credentials mounted at /etc/xscaler/db/<name>/password, so the
      # portal can offer them for a database this agent monitors. Names only.
      db_credentials: {{ join "," $names | quote }}
      # Each password also percent-encoded, at
      # /etc/xscaler/db-url/<name>/password-url, for a connection string.
      db_password_url: "true"
      {{- end }}
      {{- if $files }}
      # The credentials with every file of their Secret mounted (files: true),
      # such as an Oracle wallet, which a pushed config can point a driver at.
      db_credential_files: {{ join "," $files | quote }}
      {{- end }}
      {{- end }}

storage:
  directory: {{ $ctx.Values.storageDir | quote }}
{{- end -}}

{{- define "xscaler-agent.deriveUidScript" -}}
set -eu
: "${XSCALER_AGENT_IDENTITY:?identity is empty}"
uid=$(printf '%s' "$XSCALER_AGENT_IDENTITY" | sha256sum | sed -E 's/(.{8})(.{4})(.{4})(.{4})(.{12}).*/\1-\2-\3-\4-\5/')
printf 'instance_id: %s\n' "$uid" > "$STORAGE_DIR/persistent_state.yaml"
echo "derived OpAMP instance_uid=$uid identity=$XSCALER_AGENT_IDENTITY"
{{- end -}}

{{/*
Percent-encodes each mounted database password (RFC 3986: every byte but
A-Z a-z 0-9 - . _ ~) into /etc/xscaler/db-url/<name>/password-url, for a
connection string that carries it (Oracle's, with TLS or as SYSDG). A
credential without a password (a wallet alone) gets none. Trailing newlines
are dropped, as the collector's file provider reads the password.
*/}}
{{- define "xscaler-agent.dbPasswordUrlScript" -}}
set -eu
for dir in /etc/xscaler/db/*/; do
  [ -f "${dir}password" ] || continue
  name=$(basename "$dir")
  mkdir -p "/etc/xscaler/db-url/$name"
  printf '%s' "$(cat "${dir}password")" | od -An -v -tx1 | tr -s ' \n' '\n\n' | while read -r h; do
    [ -n "$h" ] || continue
    case "$h" in
      3[0-9]|4[1-9a-f]|5[0-9a]|6[1-9a-f]|7[0-9a]|2d|2e|5f|7e) printf "\\$(printf '%03o' "0x$h")" ;;
      *) printf '%%%s' "$(printf '%s' "$h" | tr 'a-f' 'A-F')" ;;
    esac
  done > "/etc/xscaler/db-url/$name/password-url"
  chmod 0400 "/etc/xscaler/db-url/$name/password-url"
  echo "encoded the password of $name"
done
{{- end -}}

{{/*
The image init steps run their shell scripts in: the agent image itself
(Alpine, with sh, sha256sum, sed and od), so they need no second registry: no
Docker Hub, and one image to mirror. Legacy images may lack a shell, so they
keep a separate one.
*/}}
{{- define "xscaler-agent.shellImage" -}}
{{- .Values.instanceUid.image | default (ternary (include "xscaler-agent.clusterImage" .) "alpine:3.21" (eq (include "xscaler-agent.collectorImage" .) "true")) -}}
{{- end -}}

{{- define "xscaler-agent.identityInit" -}}
{{- $ctx := .ctx -}}
{{- $role := .role -}}
{{- $cluster := include "xscaler-agent.clusterName" $ctx -}}
- name: derive-instance-uid
  image: {{ include "xscaler-agent.shellImage" $ctx | quote }}
  imagePullPolicy: {{ $ctx.Values.image.pullPolicy }}
  securityContext:
    runAsUser: 10001
    runAsGroup: 10001
    runAsNonRoot: true
    allowPrivilegeEscalation: false
    capabilities: { drop: [ALL] }
    seccompProfile: { type: RuntimeDefault }
  command: ["/bin/sh", "-c"]
  args:
    - |
      {{- include "xscaler-agent.deriveUidScript" $ctx | nindent 6 }}
  env:
    - name: STORAGE_DIR
      value: {{ $ctx.Values.storageDir | quote }}
    {{- if .nodeScoped }}
    - name: K8S_NODE_NAME
      valueFrom:
        fieldRef:
          fieldPath: spec.nodeName
    - name: XSCALER_AGENT_IDENTITY
      value: {{ printf "%s/$(K8S_NODE_NAME)" $cluster | quote }}
    {{- else }}
    - name: XSCALER_AGENT_IDENTITY
      value: {{ printf "%s/%s" $cluster $role | quote }}
    {{- end }}
  volumeMounts:
    - { name: storage, mountPath: {{ $ctx.Values.storageDir | quote }} }
{{- end -}}

{{/*
The cluster's name: clusterName, else the `cluster` label (what the portal's
Connect cluster sets), else "kubernetes". It is part of every agent's OpAMP
identity ("<cluster>/<role>", "<cluster>/<node>"), so two clusters left at
"kubernetes" in one organization would share their agents' identities.
*/}}
{{- define "xscaler-agent.clusterName" -}}
{{- .Values.clusterName | default (get (default dict .Values.labels) "cluster") | default "kubernetes" -}}
{{- end -}}

{{/*
Proxy and extra environment for every agent container. HTTP(S)_PROXY are
read by the OpAMP client and by every exporter; NO_PROXY always keeps
in-cluster traffic (Services, the API server) direct. The node agent adds its
own node's IP so kubeletstats is never sent through the proxy.
*/}}
{{- define "xscaler-agent.proxyEnv" -}}
{{- $ctx := .ctx -}}
{{- $p := $ctx.Values.proxy | default dict -}}
{{- if or $p.httpProxy $p.httpsProxy -}}
{{- $no := list ".svc" ".cluster.local" "localhost" "127.0.0.1" "::1" "kubernetes.default.svc" -}}
{{- if .node }}{{- $no = append $no "$(K8S_NODE_IP)" -}}{{- end -}}
{{- with $p.noProxy }}{{- $no = append $no . -}}{{- end -}}
{{- with $p.httpProxy }}
- { name: HTTP_PROXY, value: {{ . | quote }} }
- { name: http_proxy, value: {{ . | quote }} }
{{- end }}
{{- with $p.httpsProxy }}
- { name: HTTPS_PROXY, value: {{ . | quote }} }
- { name: https_proxy, value: {{ . | quote }} }
{{- end }}
- { name: NO_PROXY, value: {{ join "," $no | quote }} }
- { name: no_proxy, value: {{ join "," $no | quote }} }
{{- end }}
{{- with $ctx.Values.extraEnv }}
{{ toYaml . }}
{{- end }}
{{- end -}}

{{/* Restricted-profile container settings for the agents that need no host access. */}}
{{- define "xscaler-agent.restrictedContainer" -}}
# Numeric, as the image's user (opampsupervisor, 10001): the kubelet cannot
# verify runAsNonRoot against a user name.
runAsUser: 10001
runAsGroup: 10001
runAsNonRoot: true
allowPrivilegeEscalation: false
capabilities: { drop: [ALL] }
seccompProfile: { type: RuntimeDefault }
{{- end -}}

{{/*
The OpenCost subchart's Service, named as its own opencost.fullname does.
*/}}
{{- define "xscaler-agent.opencostEndpoint" -}}
{{- $oc := default dict (index .Values "opencost") -}}
{{- $name := "" -}}
{{- if $oc.fullnameOverride -}}
{{- $name = $oc.fullnameOverride | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $base := default "opencost" $oc.nameOverride -}}
{{- if contains $base .Release.Name -}}
{{- $name = .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- else -}}
{{- $name = printf "%s-%s" .Release.Name $base | trunc 63 | trimSuffix "-" -}}
{{- end -}}
{{- end -}}
{{- $port := dig "opencost" "exporter" "apiPort" 9003 $oc -}}
{{- printf "%s.%s.svc.cluster.local:%v" $name .Release.Namespace $port -}}
{{- end -}}


{{/*
The node agent's PriorityClass: one named in priorityClassName, else the one
this chart creates, else none.
*/}}
{{- define "xscaler-agent.nodePriorityClassName" -}}
{{- if .Values.nodeAgent.priorityClassName -}}
{{- .Values.nodeAgent.priorityClassName -}}
{{- else if .Values.nodeAgent.priorityClass.create -}}
{{- include "xscaler-agent.fullname" . }}-{{ .Values.nodeAgent.name -}}
{{- end -}}
{{- end -}}

{{/*
How the node agent rolls out. A new pod starts beside the old one and the old
one goes only once the new one runs, so a node whose new pod cannot be placed
keeps its old agent rather than losing it. A pod bound to host ports (hostPort
traces, or the host network) cannot share its node with a second copy, so it
is replaced in place instead, one node at a time. nodeAgent.updateStrategy, when
set, is used as given.
*/}}
{{- define "xscaler-agent.nodeUpdateStrategy" -}}
{{- $traces := .Values.nodeAgent.traces | default dict -}}
{{- $hostPorts := and $traces.enabled (eq ($traces.expose | default "service") "hostPort") -}}
{{- $hostNet := and .Values.nodeAgent.ebpf.enabled .Values.nodeAgent.ebpf.hostNetwork -}}
{{- if .Values.nodeAgent.updateStrategy -}}
{{- toYaml .Values.nodeAgent.updateStrategy -}}
{{- else if or $hostPorts $hostNet -}}
type: RollingUpdate
rollingUpdate:
  maxUnavailable: 1
  maxSurge: 0
{{- else -}}
type: RollingUpdate
rollingUpdate:
  maxUnavailable: 0
  maxSurge: "10%"
{{- end -}}
{{- end -}}
