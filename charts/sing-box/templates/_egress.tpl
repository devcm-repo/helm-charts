{{/* Only proxy nodes need a dedicated DaemonSet. Keep the list stable across renders. */}}
{{- define "sing-box.egressNodes" -}}
{{- if not (kindIs "map" .Values.egress) }}{{ fail "egress must map hostnames to proxy URLs or direct" }}{{ end -}}
{{- $nodes := list -}}
{{- range $node, $value := .Values.egress -}}
  {{- if or (gt (len $node) 63) (not (regexMatch "^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$" $node)) -}}
    {{- fail "egress keys must be Kubernetes hostnames" -}}
  {{- end -}}
  {{- if not (kindIs "string" $value) }}{{ fail (printf "egress.%s must be a proxy URL or direct" $node) }}{{ end -}}
  {{- if ne $value "direct" }}{{ $nodes = append $nodes $node }}{{ end -}}
{{- end -}}
{{- if $nodes -}}
  {{- if or (ne .Values.kind "DaemonSet") (ne .Values.service.internalTrafficPolicy "Local") -}}
    {{- fail "node egress requires kind=DaemonSet and service.internalTrafficPolicy=Local" -}}
  {{- end -}}
  {{- if and .Values.ingress.enabled (ne (index .Values.ingress.annotations "nginx.ingress.kubernetes.io/service-upstream") "true") -}}
    {{- fail "node egress requires nginx.ingress.kubernetes.io/service-upstream=true when ingress is enabled" -}}
  {{- end -}}
{{- end -}}
{{- $nodes | toJson -}}
{{- end -}}

{{/* Validate before urlParse: its error messages include the entire input URL. */}}
{{- define "sing-box.egressConfig" -}}
{{- $invalid := printf "invalid egress URL for node %s: expected socks5://[user:password@]host:port or http://[user:password@]host:port" .node -}}
{{- $pattern := `^(socks5|http)://([-a-zA-Z0-9._~!$&'()*+,;=%]+:[-a-zA-Z0-9._~!$&'()*+,;=:%]+@)?([a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?|\[[0-9a-fA-F:.]+\]):[0-9]{1,5}/?$` -}}
{{- if or (not (regexMatch $pattern .url)) (contains "%" (regexReplaceAll "%[[:xdigit:]]{2}" .url "")) -}}
  {{- fail $invalid -}}
{{- end -}}
{{- $url := urlParse .url -}}
{{- $port := regexFind "[0-9]+$" $url.host | atoi -}}
{{- if or (lt $port 1) (gt $port 65535) }}{{ fail $invalid }}{{ end -}}
{{- $out := dict "type" "http" "tag" "node-egress" "server" $url.hostname "server_port" $port -}}
{{- if eq $url.scheme "socks5" -}}
  {{- $_ := set $out "type" "socks" -}}
  {{- $_ := set $out "version" "5" -}}
  {{- $_ := set $out "network" "tcp" -}}
{{- end -}}
{{- if $url.userinfo -}}
  {{- $auth := splitn ":" 2 $url.userinfo -}}
  {{/* Sprig returns escaped userinfo. Parse as a path to decode once, preserving '+'. */}}
  {{- $user := (urlParse (print "/" $auth._0)).path | trimPrefix "/" -}}
  {{- $pass := (urlParse (print "/" $auth._1)).path | trimPrefix "/" -}}
  {{- if or (regexMatch "[[:cntrl:]]" (cat $user $pass)) (and (eq $url.scheme "http") (contains ":" $user)) (and (eq $url.scheme "socks5") (or (gt (len $user) 255) (gt (len $pass) 255))) -}}
    {{- fail $invalid -}}
  {{- end -}}
  {{- $_ := set $out "username" $user -}}
  {{- $_ := set $out "password" $pass -}}
{{- end -}}
{{- $rules := list (dict "network" "udp" "action" "reject") -}}
{{- $config := dict "outbounds" (list $out) -}}
{{- if not (kindIs "bool" .ipv4Only) }}{{ fail "egressIPv4Only must be a boolean" }}{{ end -}}
{{- if .ipv4Only -}}
  {{- /* The base resolve rule inherits this strategy. IPv6 literals bypass DNS. */}}
  {{- $_ := set $config "dns" (dict "strategy" "ipv4_only") -}}
  {{- $rules = append $rules (dict "ip_version" 6 "action" "reject") -}}
{{- end -}}
{{- $_ := set $config "route" (dict "final" $out.tag "rules" $rules) -}}
{{- $config | mustToJson -}}
{{- end -}}
