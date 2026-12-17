# Run with ruby tests/sing-box-egress.rb. Only synthetic credentials are used.
require "base64"
require "json"
require "minitest/autorun"
require "open3"
require "yaml"

class SingBoxEgressTest < Minitest::Test
  CHART = File.expand_path("../charts/sing-box", __dir__)
  LOCAL = {
    kind: "DaemonSet", nodeSelector: { "devcm-proxy/enabled" => "true" },
    service: { internalTrafficPolicy: "Local" },
    hysteria2: { enabled: true, tlsSecretName: "example-tls" },
    ingress: { enabled: true, host: "*.example.com",
               annotations: { "nginx.ingress.kubernetes.io/service-upstream" => "true" } }
  }
  SOCKS = "socks5://one%40test:p%3Aa%2Fb+%25%23%40@192.0.2.1:1080/"
  HTTP = "http://two:pass@proxy.example.com:3128"
  HOST = "kubernetes.io/hostname"

  def template(values)
    Open3.capture3("helm", "template", "proxy", CHART, "-f", "-", stdin_data: JSON.generate(values))
  end

  def render(values)
    out, err, status = template(values)
    assert status.success?, err
    YAML.load_stream(out).group_by { |resource| resource["kind"] }
  end

  def test_defaults_and_explicit_direct
    assert_equal 1, render({}).fetch("Deployment").size
    direct = render(LOCAL)
    assert_equal direct, render(LOCAL.merge(egress: { uk: "direct" }))
    refute direct.key?("Secret")
    assert_equal ["run", "-c", "/etc/sing-box/config.json"],
                 direct["DaemonSet"].first.dig("spec", "template", "spec", "containers", 0, "args")
  end

  def test_node_isolation_and_protocols
    doc = render(LOCAL.merge(egress: { uk: SOCKS, hk: "direct", jp: HTTP, sg: "socks5://[2001:db8::1]:1080" }))
    assert_equal 1, doc["Ingress"].size
    assert_equal 1, doc["Service"].size
    selector = doc["Service"].first.dig("spec", "selector")
    assert_equal 4, doc["DaemonSet"].size
    assert_equal 3, doc["Secret"].size
    assert_equal 4, doc["DaemonSet"].map { |ds| ds.dig("spec", "selector") }.uniq.size
    refute_match(/one@test|p:a|socks5:|two:pass/, JSON.generate(doc.reject { |kind, _| kind == "Secret" }))
    configs = {}
    doc["DaemonSet"].each do |ds|
      template = ds.dig("spec", "template")
      labels = template.dig("metadata", "labels")
      assert selector.all? { |key, value| labels[key] == value }
      assert_equal ds.dig("spec", "selector", "matchLabels", "app"), labels["app"]
      pod = template["spec"]
      assert_equal "true", pod.dig("nodeSelector", "devcm-proxy/enabled")
      assert_equal 443, pod.dig("containers", 0, "ports", 1, "hostPort")
      assert_equal "example-tls", pod.dig("volumes", 1, "secret", "secretName")
      node = pod.dig("nodeSelector", HOST)
      unless node
        assert_equal "sing-box-config", pod.dig("volumes", 0, "secret", "secretName")
        terms = pod.dig("affinity", "nodeAffinity", "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms")
        assert_equal [%w[jp sg uk]], terms.map { |term| term["matchExpressions"].find { |r| r["key"] == HOST && r["operator"] == "NotIn" }["values"] }
        next
      end
      sources = pod.dig("volumes", 0, "projected", "sources")
      assert_equal ["proxy-sing-box-#{node}", "sing-box-config"], sources.map { |s| s.dig("secret", "name") }
      assert_equal "/etc/sing-box/00-egress.json", pod.dig("containers", 0, "args", 2)
      secret = doc["Secret"].find { |s| s.dig("metadata", "name") == sources.first.dig("secret", "name") }
      config = JSON.parse(Base64.strict_decode64(secret.dig("data", "00-egress.json")))
      assert_equal 1, config["outbounds"].size
      configs[node] = config["outbounds"].first
      assert_equal configs[node]["tag"], config.dig("route", "final")
      refute config.key?("dns")
      assert_equal [{ "network" => "udp", "action" => "reject" }], config.dig("route", "rules")
    end
    assert_equal ["socks", "5", "tcp", "one@test", "p:a/b+%#@", "192.0.2.1", 1080],
                 configs["uk"].values_at("type", "version", "network", "username", "password", "server", "server_port")
    assert_equal ["http", "two", "pass", "proxy.example.com", 3128],
                 configs["jp"].values_at("type", "username", "password", "server", "server_port")
    assert_equal "2001:db8::1", configs["sg"]["server"]
    refute configs["sg"].key?("username")
    refute configs["sg"].key?("password")
  end

  def test_ipv4_only_affects_only_proxy_destinations
    values = LOCAL.merge(egress: { uk: SOCKS, jp: HTTP, hk: "direct" })
    before = render(values)
    after = render(values.merge(egressIPv4Only: true))
    assert_equal before["Service"], after["Service"]
    assert_equal before["Ingress"], after["Ingress"]
    assert_equal 2, after["Secret"].size
    after["Secret"].each do |secret|
      config = JSON.parse(Base64.strict_decode64(secret.dig("data", "00-egress.json")))
      assert_equal({ "strategy" => "ipv4_only" }, config["dns"])
      assert_equal [{ "network" => "udp", "action" => "reject" },
                    { "ip_version" => 6, "action" => "reject" }], config.dig("route", "rules")
      out = config["outbounds"].first
      assert_equal "tcp", out["network"] if out["type"] == "socks"
    end
    after["DaemonSet"].each do |ds|
      old = before["DaemonSet"].find { |r| r["metadata"] == ds["metadata"] }
      if ds.dig("metadata", "name") == "proxy-sing-box"
        assert_equal old, ds
      else
        assert_equal old.dig("spec", "template", "spec"), ds.dig("spec", "template", "spec")
        refute_equal old.dig("spec", "template", "metadata", "annotations", "checksum/egress"),
                     ds.dig("spec", "template", "metadata", "annotations", "checksum/egress")
      end
    end
    assert_equal render(LOCAL), render(LOCAL.merge(egressIPv4Only: true))
  end

  def test_rotation_only_changes_the_target_pod
    templates = [SOCKS, SOCKS.sub("1080", "1081")].map do |url|
      render(LOCAL.merge(egress: { uk: url, jp: HTTP }))["DaemonSet"].to_h do |ds|
        [ds.dig("metadata", "name"), ds.dig("spec", "template")]
      end
    end
    assert_equal ["proxy-sing-box-uk"], templates.first.keys.select { |key| templates.first[key] != templates.last[key] }
  end

  def test_direct_affinity_excludes_proxy_nodes_from_each_alternative
    terms = %w[zone1 zone2].map { |key| { matchExpressions: [{ key: key, operator: "Exists" }] } }
    affinity = { nodeAffinity: { requiredDuringSchedulingIgnoredDuringExecution: { nodeSelectorTerms: terms } } }
    ds = render(LOCAL.merge(egress: { uk: SOCKS }, affinity: affinity))["DaemonSet"]
    direct = ds.find { |resource| resource.dig("metadata", "name") == "proxy-sing-box" }
    actual = direct.dig("spec", "template", "spec", "affinity", "nodeAffinity",
                        "requiredDuringSchedulingIgnoredDuringExecution", "nodeSelectorTerms")
    assert_equal %w[zone1 zone2], actual.map { |term| term.dig("matchExpressions", 0, "key") }
    actual.each do |term|
      assert_includes term["matchExpressions"], { "key" => HOST, "operator" => "Exists" }
      assert_includes term["matchExpressions"], { "key" => HOST, "operator" => "NotIn", "values" => ["uk"] }
    end
  end

  def test_invalid_values_fail_without_printing_the_url
    invalid = ["", 3, { default: SOCKS }, "https://u:private@host:443", "socks5://u:private%xx@host:1080",
               "socks5://u:private@host:0", "http://u:private@host:65536", "http://u:private@host:80/path",
               "http://u:private@host:80?x", "socks5://u:private@host", "socks5://u:private@other@host:80"]
    cases = invalid.map { |url| LOCAL.merge(egress: { uk: url }) }
    cases += [{ egress: { uk: SOCKS } }, LOCAL.merge(egress: { uk: SOCKS }, service: { internalTrafficPolicy: "Cluster" }),
              LOCAL.merge(egress: { uk: SOCKS }, ingress: { enabled: true, host: "test.example.com" })]
    cases.each do |values|
      out, err, status = template(values)
      refute status.success?
      refute_match(/private|one%40test/, out + err)
    end
  end
end
