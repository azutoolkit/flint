require "../spec_helper"
require "../support/fake_hosts"

private SHOP = <<-YAML
  service: shop
  image: ghcr.io/acme/shop
  registry: { server: ghcr.io, username: acme, password: { secret: REGISTRY_TOKEN } }
  roles:
    web: { hosts: [web1, web2], port: 4000 }
    worker: { hosts: [web1], command: [./shop, worker] }
  proxy: { host: shop.example.com, canary_host: next.example.com, tls: { mode: off } }
  env:
    clear: { MODE: live, GREETING: hello }
    secret: [DATABASE_URL, REDIS_URL, STRIPE_KEY]
  volumes: [shop-files:/files, cache:/cache, "/etc/shop:/etc/shop:ro"]
  migrate: { command: [./shop, "db:migrate"], snapshot: db, on_failure: restore }
  accessories:
    db: { type: postgres, version: 17, host: web2, volume: precious, publish: "10.0.0.2:5432", password: { secret: DB_PASSWORD }, backup: { at: "03:00" } }
    jobs: { type: redis, version: 7, host: web2 }
    old: { type: redis, version: 7, host: web2 }
    file: { type: sqlite, host: web1, volume: shop-files, file: shop.db }
  preview:
    host: spare
    domain: preview.example.com
    env: { MODE: preview, STRIPE_KEY: "" }
    addresses: { DATABASE_URL: db, REDIS_URL: jobs }
  YAML

private LIVE = "postgres://shop:correct-horse@shop-db:5432/shop"

private def checkout(yaml : String = SHOP, preview_env : String = "", &)
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), yaml)
    Dir.mkdir(File.join(dir, ".flint"))
    File.write(File.join(dir, ".flint", "secrets.env"), "DATABASE_URL=#{LIVE}\nREDIS_URL=redis://shop-jobs:6379\nSTRIPE_KEY=sk_live\nREGISTRY_TOKEN=token-staple-9\n")
    File.write(File.join(dir, ".flint", "preview.env"), preview_env)
    File.write(File.join(dir, ".dockerignore"), ".flint\n")
    yield dir
  end
end

private def preview(yaml : String = SHOP, name : String = "pr-12") : Flint::Preview
  Flint::Preview.new(Flint::Config.parse(yaml), name)
end

describe Flint::Preview do
  it "shares nothing with the app" do
    config = preview.config
    config.service.should eq "shop-pr-12"
    config.hosts.should eq ["spare"]
    config.machines.should eq ["spare"]
    config.roles.keys.should eq %w[web worker]
    proxy = config.proxy.should_not be_nil
    {proxy.host, proxy.canary_host}.should eq({"pr-12.preview.example.com", "canary.pr-12.preview.example.com"})
    config.volumes.should eq %w[shop-pr-12-files:/files shop-pr-12-cache:/cache /etc/shop:/etc/shop:ro]
    config.env.clear.should eq({"MODE" => "preview", "GREETING" => "hello", "STRIPE_KEY" => ""})
    config.env.secret.should eq %w[DATABASE_URL REDIS_URL]
    config.secrets.file.should eq ".flint/preview.env"
    migrate = config.migrate.should_not be_nil
    {migrate.command, migrate.snapshot, migrate.restore?}.should eq({["./shop", "db:migrate"], nil, false})
    config.preview.should be_nil
  end

  it "has databases of its own, without backups and unreachable from outside" do
    accessories = preview.config.accessories
    accessories.keys.should eq %w[db jobs file]
    accessories.each_value { |one| {one.host, one.publish, one.backup.at, one.backup.to}.should eq({"spare", nil, nil, nil}) }
    accessories["db"].volume.should be_nil
    accessories["file"].volume.should eq "shop-pr-12-files"
  end

  it "takes the addresses from what an Azu app declares" do
    yaml = SHOP.sub(/^\s+addresses: .*/m, "")
    declared = Flint::Declared.new(Flint::Declared.parse(%(Azu.infrastructure do\n  database :db, url: "DATABASE_URL", engine: :postgres\nend)))
    Flint::Preview.new(Flint::Config.parse(yaml), "pr-12", declared).addresses.should eq({"DATABASE_URL" => "db"})
  end

  it "makes a password once and then asks the container for it" do
    checkout do |dir|
      hosts = FakeHosts.new
      secrets = preview.secrets(hosts, dir)
      made = secrets["DATABASE_URL"].reveal
      made.should match(/\Apostgres:\/\/shop_pr_12:[0-9a-f]{48}@shop-pr-12-db:5432\/shop_pr_12\z/)
      made.should contain secrets["FLINT_PREVIEW_DB"].reveal
      secrets["REGISTRY_TOKEN"].reveal.should eq "token-staple-9"

      hosts.answers["range .Config.Env"] = Flint::Result.new(0, "known\n", "")
      preview.secrets(hosts, dir)["REDIS_URL"].reveal.should eq "redis://:known@shop-pr-12-jobs:6379"
    end
  end

  it "refuses what leads to the app's own data, without showing it" do
    without = SHOP.sub("DATABASE_URL: db, ", "")
    checkout(without, "DATABASE_URL=#{LIVE}\n") do |dir|
      error = expect_raises(Flint::Error, "DATABASE_URL leads to shop-db") { preview(without).secrets(FakeHosts.new, dir) }
      error.message.to_s.should_not contain "correct-horse"
      File.write(File.join(dir, ".flint", "secrets.env"), "DATABASE_URL=postgres://db.example.com/shop\nREGISTRY_TOKEN=t\n")
      File.write(File.join(dir, ".flint", "preview.env"), "DATABASE_URL=postgres://db.example.com/shop\n")
      expect_raises(Flint::Error, "the app's own") { preview(without).secrets(FakeHosts.new, dir) }
      File.write(File.join(dir, ".flint", "preview.env"), "DATABASE_URL=postgres://db.example.com/preview\n")
      preview(without).secrets(FakeHosts.new, dir)["DATABASE_URL"].reveal.should eq "postgres://db.example.com/preview"
    end
  end

  it "never falls back to a secret of the app" do
    yaml = SHOP.sub(%(, STRIPE_KEY: ""), "")
    checkout(yaml) do |dir|
      expect_raises(Flint::Secrets::Missing, "STRIPE_KEY") { preview(yaml).secrets(FakeHosts.new, dir) }
    end
  end

  it "has settings that fit together" do
    {
      SHOP.sub("DATABASE_URL: db", "DATABASE_URL: dv")           => "there is no accessory dv",
      SHOP.sub("DATABASE_URL: db", "DATABASE_URL: file")         => "is a file and has no address",
      SHOP.sub("/etc/shop:ro", "/etc/shop")                      => "a preview would write to /etc/shop",
      SHOP.sub("env: { MODE: preview", "env: { PATH: preview")   => "would change how docker itself runs",
      SHOP.sub("domain: preview.example.com", "domain: \"*.x\"") => "preview.domain",
    }.each { |yaml, problem| expect_raises(Flint::Config::Invalid, problem) { Flint::Config.parse(yaml) } }
  end

  it "is named after a pull request" do
    Flint::Preview.name("12").should eq "pr-12"
    Flint::Preview.name("new-cart").should eq "new-cart"
    ["", "-x", "a.b", "A", "x;y"].each { |text| expect_raises(Flint::UsageError) { Flint::Preview.name(text) } }
    expect_raises(Flint::UsageError, "40 characters") { Flint::Preview.service(Flint::Config.parse(SHOP), "x" * 36) }
  end
end

describe "flint preview" do
  it "plans one without changing anything" do
    checkout do |dir|
      hosts = FakeHosts.new
      code, output, err = run_on(hosts, dir, "preview", "up", "12", "--plan", "--dirty")
      {code, err}.should eq({0, ""})
      output.should contain "https://pr-12.preview.example.com, on spare, with shop-pr-12-db (postgres), shop-pr-12-jobs (redis)"
      output.should contain "shop-pr-12-web-"
      output.should_not contain "correct-horse"
      hosts.sent.map(&.host).uniq!.should eq ["spare"]
      hosts.scripts.none?(&.includes?("docker run")).should be_true
      Dir.exists?(File.join(dir, ".flint", "state.db")).should be_false
    end
  end

  it "takes one away by its service's name, and says when there is none" do
    checkout do |dir|
      hosts = FakeHosts.new
      code, output, _ = run_on(hosts, dir, "preview", "down", "12", "--json")
      {code, JSON.parse(output)["removed"]}.should eq({0, false})
      hosts.sent.last.command.argv.last.should eq "shop-pr-12"
      hosts.answers["down()"] = Flint::Result.new(0, "shop-pr-12\n", "")
      run_on(hosts, dir, "preview", "down", "12")[1].should contain "The preview pr-12 is gone"
    end
  end

  it "lists them" do
    checkout do |dir|
      hosts = FakeHosts.new
      hosts.answers["list()"] = Flint::Result.new(0, "shop-pr-12 1800000000 2 abc123 https://pr-12.preview.example.com\n", "")
      _, output, _ = run_on(hosts, dir, "preview", "list")
      output.should contain "pr-12  https://pr-12.preview.example.com  abc123  running  until 2027-01-15 08:00 UTC"
      JSON.parse(run_on(hosts, dir, "preview", "list", "--json")[1])["previews"][0]["name"].should eq "pr-12"
    end
  end

  it "refuses a wrong call before it asks a host" do
    checkout do |dir|
      hosts = FakeHosts.new
      [%w[preview], %w[preview gone 1], %w[preview up], %w[preview down 1 --plan], %w[preview list 1], %w[preview down ..]].each do |call|
        run_on(hosts, dir, *{call[0]}, call[1]? || "x", call[2]? || "--json", call[3]? || "--json")[0].should eq 2
      end
      hosts.sent.should be_empty
    end
  end

  it "shows the containers of a preview" do
    checkout do |dir|
      hosts = FakeHosts.new
      run_on(hosts, dir, "status", "--preview", "12", "--json")
      hosts.sent.map(&.host).uniq!.should eq ["spare"]
      hosts.sent.first.command.argv.last.should eq "shop-pr-12"
    end
  end
end

describe Flint::PreviewHost do
  it "is a script that a shell can read" do
    file = File.tempfile("previews", ".sh") { |io| io.print Flint::PreviewHost::WHOLE }
    begin
      Process.run("sh", ["-n", file.path]).success?.should be_true
    ensure
      file.delete
    end
  end
end
