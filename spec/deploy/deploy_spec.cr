require "../spec_helper"
require "../support/fake_hosts"

FULL = <<-YAML
  service: shop
  image: ghcr.io/acme/shop
  registry: { server: ghcr.io, username: acme, password: { secret: REGISTRY_TOKEN } }
  roles:
    web: { hosts: [web1, web2], port: 4000 }
    worker: { hosts: [web1], command: [./shop, worker] }
  proxy: { host: shop.example.com, tls: { mode: off } }
  env:
    clear: { GREETING: "it's $(reboot); `reboot`" }
    secret: [DATABASE_URL]
  migrate: { command: [./shop, "db:migrate"] }
  YAML

SECRET = "postgres://correct-horse-battery"

private def checkout(yaml : String = FULL, &)
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), yaml)
    Dir.mkdir(File.join(dir, ".flint"))
    File.write(File.join(dir, ".flint", "secrets.env"), "DATABASE_URL=#{SECRET}\nREGISTRY_TOKEN=token-staple-9\n")
    File.write(File.join(dir, ".dockerignore"), ".flint\n")
    yield dir
  end
end

private def plan(yaml : String = FULL) : Flint::Plan
  Flint::Plan.new(id: "261229-120000-abcd", kind: Flint::Plan::Kind::Deploy, release: "261229-120000-abcd", version: "abc123",
    by: "ada@laptop", platform: "linux/amd64", config: Flint::Config.parse(yaml))
end

private def context(hosts : FakeHosts, dir : String, plan : Flint::Plan = plan) : Flint::Context
  Flint::Context.new(plan, hosts, Flint::Secrets.new(plan.config.secrets, {} of String => String, dir), dir)
end

SILENT = ->(_line : String) { }

describe "flint deploy" do
  it "plans without changing anything" do
    checkout do |dir|
      hosts = FakeHosts.new
      code, output, _ = run_on(hosts, dir, "deploy", "--plan", "--json")
      code.should eq 0
      document = JSON.parse(output)
      document["steps"].as_a.map(&.["id"].as_s).should eq %w[lock build push pull boot migrate health route swap roll-worker drain prune clean unlock]
      document["steps"].as_a.reject(&.["after_commit"].as_bool).last["id"].should eq "roll-worker"
      hosts.scripts.uniq.size.should eq 1
      output.should_not contain "correct-horse"
      Dir.exists?(File.join(dir, ".flint", "state.db")).should be_false
    end
  end

  it "asks no server when it lacks something the app declares" do
    checkout do |dir|
      Dir.mkdir(File.join(dir, "src"))
      File.write(File.join(dir, "src", "shop.cr"), %(Azu.infrastructure do\n  database :main, url: "DATABASE_URL", engine: :postgres\n  secret "STRIPE_KEY"\nend\n))
      hosts = FakeHosts.new
      code, _, err = run_on(hosts, dir, "deploy", "--plan")
      code.should eq 1
      err.should contain "STRIPE_KEY (secret)"
      hosts.sent.should be_empty
      File.write(File.join(dir, "deploy.yml"), FULL.sub("[DATABASE_URL]", "[DATABASE_URL, STRIPE_KEY]"))
      File.write(File.join(dir, ".flint", "secrets.env"), "DATABASE_URL=#{SECRET}\nREGISTRY_TOKEN=token-staple-9\nSTRIPE_KEY=sk\n")
      run_on(hosts, dir, "deploy", "--plan")[0].should eq 0
    end
  end

  it "saves the database right before the migration, and puts it back when deploy.yml says so" do
    snapshot = FULL.sub(/migrate: .*/, <<-YAML)
      migrate: { command: [x], snapshot: db, on_failure: restore }
      accessories: { db: { type: postgres, version: 17, host: data1, password: { secret: DB_PASSWORD } } }
      YAML
    checkout(snapshot) do |dir|
      hosts = FakeHosts.new
      ids = Flint::Steps.for(context(hosts, dir, plan(snapshot))).map(&.id)
      ids[ids.index!("snapshot"), 2].should eq %w[snapshot migrate]
      migrate = Flint::Steps.for(context(hosts, dir, plan(snapshot))).find!(&.id.== "migrate")
      migrate.undo_effect.to_s.should contain "put the snapshot of db back"
      # There was no data before: nothing to put back, and nothing is broken.
      migrate.undo("web1", SILENT)
      hosts.scripts.none?(&.includes?("pg_restore")).should be_true

      hosts.answers["for file in *."] = Flint::Result.new(0, "9 261229-120000-abcd.dump\n8 261230-030000.dump\n", "")
      hosts.answers["dump > "] = Flint::Result.new(0, "261230-040000\n", "")
      migrate.undo("web1", SILENT)
      hosts.sent.last.host.should eq "data1"
      hosts.sent.last.command.argv.last.should eq "261229-120000-abcd.dump"
    end
  end

  it "puts one server with the certificate in front of several" do
    edge = FULL.sub("tls: { mode: off }", "tls: { mode: edge, node: lb, addresses: { web2: 10.0.0.2 } }")
    checkout(edge) do |dir|
      hosts = FakeHosts.new
      # Another architecture does not matter for a server that runs nothing of the app.
      hosts.facts["lb"] = FakeHosts::READY.sub("x86_64", "aarch64")
      code, output, _ = run_on(hosts, dir, "deploy", "--plan", "--json")
      code.should eq 0
      steps = JSON.parse(output)["steps"].as_a.to_h { |step| {step["id"].as_s, step["targets"].as_a.map(&.as_s)} }
      steps.keys.should eq %w[lock build push pull boot migrate health route swap edge roll-worker drain prune clean unlock]
      steps.values_at("lock", "pull", "route", "edge", "unlock").map(&.join(' ')).should eq({"lb web1 web2", "web1 web2", "web1 web2", "lb", "lb web1 web2"})

      plan = plan(edge)
      proxy = plan.config.proxy.should_not be_nil
      dials = ->(config : Flint::Config) { Flint::Caddy.edge_route(config, proxy)["handle"][0]["upstreams"].as_a.map(&.["dial"].as_s) }
      dials.call(plan.config).should eq %w[web1:80 10.0.0.2:80]
      Flint::Caddy.server(plan.config).should eq "http"

      # A web host in front of the others serves its own app without the way over port 80, and gets one route only.
      own = plan(edge.sub("node: lb", "node: web1"))
      dials.call(own.config).should eq ["{file./run/flint/upstreams/shop}", "10.0.0.2:80"]
      found = Flint::Steps.for(context(hosts, dir, own)).to_h { |step| {step.id, step.targets} }
      found.values_at("route", "swap", "edge").map(&.join(' ')).should eq({"web2", "web1 web2", "web1"})
    end
  end

  it "sends the image over SSH when there is no registry" do
    direct = FULL.sub(/registry: .*/, "registry: { mode: direct }").sub("ghcr.io/acme/shop", "shop")
    checkout(direct) do |dir|
      hosts = FakeHosts.new
      hosts.answers["docker image inspect"] = Flint::Result.new(0, "yes", "")
      code, output, _ = run_on(hosts, dir, "deploy", "--plan", "--json")
      code.should eq 0
      steps = JSON.parse(output)["steps"].as_a
      steps.map(&.["id"].as_s)[0, 4].should eq %w[lock build send boot]
      steps[2]["targets"].as_a.map(&.as_s).should eq %w[web1 web2]

      # An image that is there is not sent again; one that is here no more cannot be.
      step = Flint::Steps.for(context(hosts, dir, plan(direct)))[2]
      step.run("web1", SILENT)
      hosts.sent.last.command.image.should be_nil
      hosts.answers.clear
      expect_raises(Flint::Error, "on the machine that built it (ada@laptop)") { step.run("web1", SILENT) }
    end
  end

  it "asks the builder too, before it does anything" do
    checkout(FULL + "\nbuilder: { host: big1 }\n") do |dir|
      hosts = FakeHosts.new
      hosts.facts["big1"] = "arch aarch64\ndocker 29.1.0"
      code, output, err = run_on(hosts, dir, "deploy", "--plan")
      code.should eq 0
      output.should contain "build ghcr.io/acme/shop"
      output.should contain "linux/amd64 on big1"
      err.should contain "it has to emulate that"
      hosts.facts["big1"] = "arch x86_64\ndocker "
      code, _, err = run_on(hosts, dir, "deploy")
      {code, err.includes?("the builder big1 lacks Docker")}.should eq({1, true})
    end
  end

  it "puts the gate between the canary and the swap" do
    checkout(FULL + "\ndeploy: { canary_gate: true }\n") do |dir|
      _, output, _ = run_on(FakeHosts.new, dir, "deploy", "--plan", "--json")
      JSON.parse(output)["steps"].as_a.map(&.["id"].as_s)[6, 6].should eq %w[health canary-route canary gate route swap]
    end
  end

  {
    "a host that is not set up"      => {"web2", "arch x86_64\nuser 0:0\ncurl yes\ndocker \ncaddy ", "web2 lacks Docker"},
    "a lock"                         => {"web2", FakeHosts::READY + "\nlock 261229-110000-aaaa bob@ci", "locked on web2 by 261229-110000-aaaa bob@ci"},
    "hosts of two architectures"     => {"web2", FakeHosts::READY.sub("x86_64", "aarch64"), "different architectures"},
    "an architecture without images" => {"web1", FakeHosts::READY.sub("x86_64", "riscv64"), "web1 is a riscv64 machine"},
  }.each do |what, (host, facts, message)|
    it "refuses #{what} before it does anything" do
      checkout do |dir|
        hosts = FakeHosts.new
        hosts.facts[host] = facts
        code, _, err = run_on(hosts, dir, "deploy")
        code.should eq 1
        err.should contain message
        hosts.scripts.uniq.size.should eq 1
      end
    end
  end

  it "asks for every missing secret at once, before it does anything" do
    checkout do |dir|
      File.write(File.join(dir, ".flint", "secrets.env"), "")
      hosts = FakeHosts.new
      code, _, err = run_on(hosts, dir, "deploy")
      code.should eq 1
      err.should contain "DATABASE_URL, REGISTRY_TOKEN"
      hosts.scripts.uniq.size.should eq 1
    end
  end

  it "refuses changes that are not committed, unless told" do
    checkout do |dir|
      Process.run("git", ["init", "-q", dir])
      File.write(File.join(dir, ".gitignore"), ".flint\n")
      Process.run("sh", ["-c", "git -C \"$1\" add . && git -C \"$1\" -c user.name=a -c user.email=a@example.com commit -qm one", "sh", dir])
      run_on(FakeHosts.new, dir, "deploy", "--plan")[0].should eq 0
      File.write(File.join(dir, "new.txt"), "")
      code, _, err = run_on(FakeHosts.new, dir, "deploy", "--plan")
      {code, err.includes?("--dirty")}.should eq({1, true})
      run_on(FakeHosts.new, dir, "deploy", "--plan", "--dirty")[1].should contain "with uncommitted changes"
    end
  end
end

describe Flint::Workdir do
  it "refuses secrets that are in git" do
    checkout do |dir|
      Process.run("sh", ["-c", "cd \"$1\" && git init -q && git add .", "sh", dir])
      code, _, err = run_on(FakeHosts.new, dir, "deploy")
      code.should eq 1
      err.should contain ".flint/secrets.env is in git"
    end
  end

  builder = Flint::Config.parse(FULL).builder

  it "refuses to build an image that could hold the secrets" do
    with_dir do |dir|
      file = File.join(dir, ".dockerignore")
      expect_raises(Flint::Error, "add a line `.flint` to .dockerignore") { Flint::Workdir.check_image(dir, builder) }
      File.write(file, "lib\n.flint-old\n")
      expect_raises(Flint::Error, "add a line") { Flint::Workdir.check_image(dir, builder) }
      [".flint", "/.flint/", "**/.flint", "*\n!src"].each do |lines|
        File.write(file, lines)
        Flint::Workdir.check_image(dir, builder)
      end
      File.write("#{dir}/Dockerfile.dockerignore", "lib")
      expect_raises(Flint::Error, "to Dockerfile.dockerignore") { Flint::Workdir.check_image(dir, builder) }
    end
  end

  it "has nothing to say about a context without it" do
    with_dir { |dir| Flint::Workdir.check_image(dir, Flint::Config.parse(FULL + "\nbuilder: { context: app }").builder) }
  end
end

describe Flint::Steps do
  it "keeps secrets out of every command line, and hands other values over as they are" do
    checkout do |dir|
      hosts = FakeHosts.new
      hosts.answers["docker login"] = Flint::Result.new(0, "", "")
      Flint::Steps.for(context(hosts, dir)).each do |step|
        next if step.targets == [Flint::Saga::Step::LOCAL]
        step.targets.each { |host| step.run(host, SILENT) }
      end
      lines = hosts.sent.map(&.command.to_shell)
      lines.join.should_not match(/correct-horse|token-staple/)
      boot = hosts.sent.find! { |sent| sent.command.argv.includes?("shop-web-261229-120000-abcd") && sent.command.argv.includes?("--detach") == false && !sent.command.input.to_s.empty? }
      Base64.decode_string(boot.command.input.to_s.split(' ').last).should eq SECRET
      # Nothing is looked for in a registry when a container starts.
      boot.command.argv.join(' ').should contain "--pull never"
      boot.command.argv.should contain "GREETING=it's $(reboot); `reboot`"
      Process.parse_arguments(boot.command.to_shell).should eq boot.command.argv
    end
  end

  it "takes secrets out of what a container prints" do
    checkout do |dir|
      context(FakeHosts.new, dir).redact("connecting to #{SECRET}!").should eq "connecting to [secret DATABASE_URL]!"
    end
  end
end

# Caddy that cuts its answer to the first change, after making it.
private class CutOff < Flint::Transport
  getter asked = [] of String
  property routes = [] of JSON::Any
  # How many looks at the configuration are cut.
  property cut_looks = 0

  def initialize(@route : JSON::Any, @always = false)
  end

  def run(host : String, command : Flint::Command, log : (String -> Nil)? = nil) : Flint::Result
    @asked << command.argv[5]
    return Flint::Result.new(0, "000\n", "curl: (52) Empty reply from server") if @always
    if @asked.last == "GET" && @cut_looks > 0
      @cut_looks -= 1
      return Flint::Result.new(0, "000\n", "curl: (7) Failed to connect")
    end
    return Flint::Result.new(0, "200\n" + {http: {routes: @routes}}.to_json, "") if @asked.last == "GET"
    @routes = [@route]
    Flint::Result.new(0, "000\n", "curl: (52) Empty reply from server")
  end

  def follow(host : String, command : Flint::Command, &_block : String -> Nil) : Nil
  end

  def attach(host : String, command : Flint::Command, tty : Bool) : Int32
    0
  end

  def docker(host : String) : Hash(String, String?)
    {} of String => String?
  end
end

describe Flint::Caddy do
  it "looks again when the answer to a change was cut, and gives up in the end" do
    config = Flint::Config.parse(FULL)
    route = Flint::Caddy.route(config, config.proxy || raise("no proxy"))
    caddy = CutOff.new(route)
    Flint::Caddy.new(caddy, pause: Time::Span.zero).set("web1", "shop", false, "http", route)
    caddy.asked.should eq %w[GET POST GET]
    expect_raises(Flint::Caddy::Unanswered, "web1") do
      Flint::Caddy.new(CutOff.new(route, always: true), pause: Time::Span.zero).set("web1", "shop", false, "http", route)
    end
  end

  # A deploy looks at the route it replaces first, and another service's deploy may cut that answer too.
  it "looks again when the answer to a look was cut" do
    config = Flint::Config.parse(FULL)
    route = Flint::Caddy.route(config, config.proxy || raise("no proxy"))
    hosts = CutOff.new(route)
    hosts.cut_looks = 3
    hosts.routes = [route]
    Flint::Caddy.new(hosts, pause: Time::Span.zero).find("web1", "shop").should eq({"http", route})
    hosts.asked.size.should eq 4
  end

  it "sends a route only when it differs" do
    config = Flint::Config.parse(FULL)
    route = Flint::Caddy.route(config, config.proxy || raise("no proxy"))
    hosts = FakeHosts.new
    hosts.answers["--unix-socket"] = Flint::Result.new(0, "200\n" + {https: {routes: [] of String}, http: {routes: [route]}}.to_json, "")
    Flint::Caddy.new(hosts).set("web1", "shop", false, "http", route)
    hosts.sent.map(&.command.argv[5]).should eq %w[GET]
    hosts.sent.clear
    Flint::Caddy.new(hosts).set("web1", "shop", false, "https", route)
    hosts.sent.map(&.command.argv[5]).should eq %w[GET DELETE POST]
  end
end

describe "flint setup" do
  bare = "arch x86_64\nuser 1000:1000\ndocker \ncaddy "

  it "says what it would do, and does nothing without a yes" do
    checkout do |dir|
      hosts = FakeHosts.new
      hosts.facts["web1"] = bare
      hosts.answers["os-release"] = Flint::Result.new(0, "admin yes\nsystem ubuntu debian\nname Ubuntu 24.04\nlogin deploy\n", "")
      code, _, err = run_on(hosts, dir, "setup")
      code.should eq 2
      err.should contain "web1: install Docker (Ubuntu 24.04)"
      hosts.scripts.any?(&.includes?("apt-get install")).should be_false
      run_on(hosts, dir, "setup", "--yes")[0].should eq 0
      hosts.scripts.any?(&.includes?("apt-get install")).should be_true
    end
  end

  {
    "no sudo"                   => {"system debian\nlogin deploy", "no sudo without a password"},
    "a system it does not know" => {"admin yes\nsystem gentoo\nname Gentoo\nlogin root", "install Docker by hand"},
    "a port that is taken"      => {"admin yes\nsystem debian\nlogin root\ntaken 0.0.0.0:80", "something else listens on 0.0.0.0:80"},
  }.each do |what, (answer, message)|
    it "stops at #{what} before it changes anything" do
      checkout do |dir|
        hosts = FakeHosts.new
        hosts.facts["web1"] = bare
        hosts.answers["os-release"] = Flint::Result.new(0, answer, "")
        code, _, err = run_on(hosts, dir, "setup", "--yes")
        code.should eq 1
        err.should contain message
        hosts.scripts.uniq.size.should eq 2
      end
    end
  end
end
