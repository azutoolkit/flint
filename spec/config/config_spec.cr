require "../spec_helper"

private def problems(source : String) : Array(String)
  Flint::Config.parse(source)
  [] of String
rescue ex : Flint::Config::Invalid
  ex.problems.map(&.to_s)
end

describe Flint::Config do
  it "fills in the defaults" do
    config = Flint::Config.parse(MINIMAL)
    config.ssh.user.should eq "root"
    config.registry.mode.should eq "remote"
    config.deploy.drain_timeout.should eq 30
    config.deploy.canary_gate?.should be_false
    config.secrets.file.should eq ".flint/secrets.env"
    proxy = config.proxy.should_not be_nil
    proxy.health.should eq "/health"
    proxy.canary_host.should eq "canary.shop.example.com"
    proxy.tls.auto?.should be_true
  end

  it "reads durations, and keeps an unquoted number as it is written" do
    config = Flint::Config.parse(MINIMAL + <<-YAML)

      env: { clear: { VERSION: 17.10, DEBUG: true } }
      deploy: { drain_timeout: 2m, health_timeout: 45 }
      YAML
    config.env.clear.should eq({"VERSION" => "17.10", "DEBUG" => "true"})
    config.deploy.drain_timeout.should eq 120
    config.deploy.health_timeout.should eq 45
    config.deploy.settle_time.should eq 15
  end

  it "survives being written to JSON and read back, which a frozen plan relies on" do
    config = Flint::Config.parse(MINIMAL)
    copy = Flint::Config.from_json(config.to_json)
    copy.should eq config
    copy.digest.should eq config.digest
  end

  it "names every problem at once, with its line and path" do
    problems(<<-YAML).should eq [
      service: Shop
      image: ghcr.io/acme/shop:latest
      roles:
        web:
          hosts: []
          prot: 4000
      YAML
      "line 1: service: expected a name of lower-case letters, digits and dashes, got \"Shop\"",
      "line 2: image: expected an image name without a tag, got \"ghcr.io/acme/shop:latest\"",
      "line 5: roles.web.hosts: expected at least 1 item",
      "line 6: roles.web: unknown key \"prot\" (did you mean port?)",
    ]
  end

  it "refuses values that would reach a shell or an ssh option as something else" do
    problems(MINIMAL.sub("10.0.0.1", "-oProxyCommand=x")).size.should eq 1
    problems(MINIMAL.sub("shop.example.com", "a b;c")).size.should eq 1
    problems(MINIMAL.sub("service: shop", "service: shop;rm")).size.should eq 1
  end

  it "says when settings do not fit together" do
    problems(MINIMAL.sub("[10.0.0.1]", "[10.0.0.1, 10.0.0.2]")).first.should contain "line 7: proxy.tls: 2 web hosts cannot each get"
    problems(MINIMAL + "\n  tls: { mode: edge }").first.should contain "mode edge needs a node"
    problems(MINIMAL + "\n  tls: { node: lb }").first.should contain "are for mode edge"
    problems(MINIMAL + "\n  tls: { mode: edge, node: lb, addresses: { web9: 10.0.0.9 } }").first.should contain "web9 is no host of the proxied role"
    problems(MINIMAL.sub("      port: 4000\n", "").sub("    port: 4000\n", "")).first.should contain "the proxied role needs a port"
    problems(MINIMAL + "\nenv: { clear: { A: 1 }, secret: [A] }").first.should contain "A is also in env.clear"
    problems(MINIMAL + "\nregistry: { mode: direct, server: ghcr.io }").first.should contain "mode direct uses no registry"
    problems(MINIMAL + "\nmigrate: { command: [x], snapshot: db }").should eq ["line 9: migrate.snapshot: there is no accessory db"]
    problems(MINIMAL + "\nmigrate: { command: [x], on_failure: restore }").first.should contain "restore needs a snapshot"
    problems(MINIMAL + "\naccessories: { db: { type: redis, version: 7, host: a } }\nmigrate: { command: [x], snapshot: db, on_failure: restore }\ndeploy: { canary_gate: true }")
      .first.should contain "restore does not go with deploy.canary_gate"
    problems(MINIMAL + "\nmigrate: { command: [x], role: jobs }").should eq ["line 9: migrate.role: there is no role jobs"]
  end

  it "explains a file that is empty, not YAML, or uses aliases" do
    problems("").should eq ["line 1: the file is empty"]
    problems("service: [").first.should contain "not valid YAML"
    problems("service: &a shop\nimage: *a\nroles: { web: { hosts: [h] } }").first.should contain "aliases are not supported"
    problems("service: a\nservice: b\nimage: x\nroles: { web: { hosts: [h] } }").first.should contain "service is given twice"
  end

  it "orders the hosts the same way whatever the file's order" do
    source = MINIMAL.sub("proxy:", "  worker: { hosts: [10.0.0.9, 10.0.0.1, 10.0.0.2] }\nproxy:")
    config = Flint::Config.parse(source)
    config.hosts.should eq %w[10.0.0.1 10.0.0.2 10.0.0.9]
    config.primary.should eq "10.0.0.1"
  end

  it "writes a JSON Schema from the same declaration" do
    schema = Flint::Config.json_schema
    schema["required"].as_a.map(&.as_s).should eq %w[service image roles]
    schema["additionalProperties"].as_bool.should be_false
    schema["properties"]["deploy"]["properties"]["retain_releases"]["maximum"].as_i.should eq 50
    schema["properties"]["service"]["pattern"].as_s.should start_with "^[a-z]"
  end
end
