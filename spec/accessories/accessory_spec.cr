require "../spec_helper"
require "../support/fake_hosts"

private FILE = <<-YAML
  service: shop
  image: shop
  roles:
    web: { hosts: [web1], port: 4000 }
  proxy: { host: shop.example.com, tls: { mode: off } }
  volumes: [shop-files:/data]
  accessories:
    db:
      type: postgres
      version: "17"
      host: data1
      password: { secret: DB_PASSWORD }
      backup: { at: "03:00", keep: 3, to: s3://bucket/shop, access_key: { secret: S3_KEY }, secret_key: { secret: S3_SECRET } }
    jobs: { type: redis, version: "7", host: data1, password: { secret: DB_PASSWORD } }
    files: { type: sqlite, host: web1, volume: shop-files, file: shop.db }
  YAML

private VALUES  = {"DB_PASSWORD" => "correct horse", "S3_KEY" => "key-of-the-bucket", "S3_SECRET" => "secret-of-the-bucket"}
private ANSWER  = "ready yes\ncontainer \nschedule \nlast \ntimers yes\n"
private BACKUPS = "120 261229-030000.dump\n130 261230-030000.dump\n9 notes.dump\n"

private def hosts(state : String = ANSWER) : FakeHosts
  hosts = FakeHosts.new
  hosts.answers["echo \"ready $("] = Flint::Result.new(0, state, "")
  hosts.answers["for file in *."] = Flint::Result.new(0, BACKUPS, "")
  hosts.answers["dump > "] = Flint::Result.new(0, "261230-040000\n", "")
  hosts
end

private def on(hosts : FakeHosts, *args : String) : {Int32, String, String}
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), FILE)
    Dir.mkdir_p(File.join(dir, ".flint"))
    File.write(File.join(dir, ".flint", "secrets.env"), VALUES.map { |name, value| "#{name}=#{value}\n" }.join)
    Dir.cd(dir) { return run_on(hosts, dir, *args) }
  end
  raise "unreachable"
end

private def problems(accessory : String) : Array(String)
  Flint::Config.parse("#{MINIMAL}\naccessories: { db: #{accessory} }")
  [] of String
rescue ex : Flint::Config::Invalid
  ex.problems.map(&.message)
end

private def accessory(name : String, source : String = FILE) : Flint::Accessory
  config = Flint::Config.parse(source)
  Flint::Accessory.for(name, config, FakeHosts.new, Flint::Secrets.new(config.secrets, VALUES))
end

describe "accessories in deploy.yml" do
  it "says what a type needs, and what does nothing" do
    problems("{ type: postgres, host: a, version: 17 }").should eq ["postgres needs password"]
    problems("{ type: postgres, host: a, password: { secret: P } }").should eq ["give a version or an image, one of them"]
    problems("{ type: redis, host: a, version: 7, image: 'redis:7' }").should eq ["give a version or an image, one of them"]
    problems("{ type: redis, host: a, version: 7, database: x }").should eq ["redis has no database"]
    problems("{ type: sqlite, host: a }").should eq ["sqlite needs volume", "sqlite needs file"]
    problems("{ type: sqlite, host: a, volume: vol, file: a.db }").should eq ["the service has no volume vol"]
    problems("{ type: redis, host: a, version: 7, backup: { to: 's3://bucket' } }").should eq ["a bucket needs access_key and secret_key"]
    problems("{ type: redis, host: a, version: 7, backup: { endpoint: 'https://a.b' } }").first.should contain "do nothing without `to`"
  end

  it "refuses values that would leave their place" do
    ["file: ../x", "file: /etc/x", "file: 'a b'", "volume: 'a/b'"].each do |field|
      problems("{ type: sqlite, host: a, volume: v, file: a.db, #{field} }").should_not be_empty
    end
    ["at: 25:00", "to: 's3://b/../c'", "to: 's3://bucket/a b'", "endpoint: 'https://a/;x'"].each do |field|
      problems("{ type: redis, host: a, version: 7, backup: { #{field} } }").should_not be_empty
    end
  end

  it "makes their hosts ready too" do
    Flint::Config.parse(FILE).machines.should eq ["web1", "data1"]
  end
end

describe Flint::Accessory do
  it "has scripts that a shell can read" do
    %w[db jobs files].each do |name|
      one = accessory(name)
      ready = one.is_a?(Flint::ServerAccessory) ? one.ready + one.fits + Flint::ServerAccessory::BOOT : ""
      program = Flint::Backups.program(one).first
      [program, one.dump + one.restore + one.verify, ready].each do |script|
        error = IO::Memory.new
        Process.run("sh", ["-n"], input: IO::Memory.new(script), error: error).success?.should be_true, error.to_s
      end
    end
  end

  # A deploy stops and removes what carries the service's label.
  it "does not look like a container of a release" do
    hosts = hosts()
    on(hosts, "accessory", "boot", "--yes")
    words = hosts.sent.flat_map(&.command.argv)
    words.should contain "flint.accessory=shop/db"
    words.any?(&.starts_with?("#{Flint::Names::LABEL_SERVICE}=")).should be_false
  end

  it "keeps a new password out of its digest, and everything else in it" do
    db = accessory("db").as(Flint::ServerAccessory)
    accessory("db", FILE.sub("version: \"17\"", "version: \"17.2\"")).as(Flint::ServerAccessory).digest.should_not eq db.digest
    accessory("db").as(Flint::ServerAccessory).digest.should eq db.digest
  end
end

describe "flint accessory" do
  it "starts them, and gives no secret away" do
    hosts = hosts()
    code, output, err = on(hosts, "accessory", "boot", "--yes")
    code.should eq 0
    output.should contain "postgres://shop:<DB_PASSWORD>@shop-db:5432/shop"
    err.should contain "save it every day at 03:00 UTC and keep 3 backups, with a copy of each in s3://bucket/shop"
    everything = hosts.sent.map(&.command.argv.join(' ')).join('\n') + output + err
    VALUES.each_value { |value| everything.should_not contain value }
    hosts.sent.map(&.command.input.to_s).join.should contain "POSTGRES_PASSWORD #{Base64.strict_encode("correct horse")}"
  end

  it "changes nothing without a yes, and nothing on a host that is not ready" do
    asked = hosts
    on(asked, "accessory", "boot").first.should eq 2
    unready = hosts(ANSWER.sub("ready yes", "ready "))
    code, _, err = on(unready, "accessory", "boot", "--yes")
    code.should eq 1
    err.should contain "Run `flint setup`"
    no_timers = hosts(ANSWER.sub("timers yes", "timers "))
    on(no_timers, "accessory", "boot", "--yes").last.should contain "needs systemd"
    [asked, unready, no_timers].each { |hosts| hosts.scripts.none?(&.includes?("docker run --detach")).should be_true }
  end

  it "saves the data before a restore" do
    hosts = hosts()
    code, output, _ = on(hosts, "accessory", "restore", "files", "latest", "--yes")
    code.should eq 1
    output.should be_empty # the list has no backups of SQLite

    code, output, _ = on(hosts, "accessory", "restore", "db", "latest", "--yes")
    code.should eq 0
    output.should contain "What was there is saved as 261230-040000"
    saved = hosts.scripts.index!(&.includes?("dump > "))
    restored = hosts.scripts.index!(&.ends_with?(%(restore "$dir/$1"\n)))
    saved.should be < restored
    hosts.sent[saved].command.argv.last.should eq "all"
    hosts.sent[restored].command.argv.last.should eq "261230-030000.dump"
  end

  it "leaves the data alone when it cannot be saved" do
    hosts = hosts()
    hosts.answers["dump > "] = Flint::Result.new(1, "", "no space left, says correct horse")
    code, _, err = on(hosts, "accessory", "restore", "db", "latest", "--yes")
    code.should eq 1
    err.should contain "no space left, says [secret DB_PASSWORD]"
    hosts.scripts.none?(&.ends_with?(%(restore "$dir/$1"\n))).should be_true
  end

  it "says that the last backup failed" do
    code, output, _ = on(hosts(ANSWER.sub("last ", "last failed 261230-030000 upload")), "accessory", "list")
    code.should eq 0
    output.should match /db +postgres +data1 +not started +THE LAST BACKUP FAILED .* \(upload\)/
  end

  it "answers a wrong call with 2" do
    on(hosts, "accessory", "start").first.should eq 2
    on(hosts, "accessory", "restore").first.should eq 2
    on(hosts, "accessory", "restore", "db").first.should eq 2
    on(hosts, "accessory", "verify", "nope").last.should contain "it has db, jobs, files"
    on(hosts, "accessory", "backup", "db", "latest").first.should eq 2
  end
end
