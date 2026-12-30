require "../spec_helper"
require "../support/fake_hosts"

private FILE = <<-YAML
  service: my-shop
  image: shop
  roles:
    web: { hosts: [web1], port: 4000 }
  proxy: { host: shop.example.com }
  volumes: [files:/data]
  accessories:
    main: { type: postgres, version: "17", host: web1, volume: precious, publish: "10.0.0.1:5432", password: { secret: DB_PASSWORD } }
    stats: { type: postgres, version: "18", host: web1, password: { secret: DB_PASSWORD }, args: [-c, work_mem=8MB] }
    jobs: { type: redis, version: "7", host: web1 }
    files: { type: sqlite, host: web1, volume: files, file: x.db }
  YAML

private def dev(hosts : FakeHosts, *args, ran : Array({Array(String), Hash(String, String)}) = [] of {Array(String), Hash(String, String)}, file yaml : String? = FILE, source : String? = nil) : {Int32, String, String}
  output, err = IO::Memory.new, IO::Memory.new
  cli = Flint::CLI.new(output, err)
  command = cli.commands.find!(&.name.== "dev").as(Flint::Commands::DevCommand)
  command.transport = hosts
  command.exec = ->(argv : Array(String), env : Hash(String, String)) { ran << {argv, env}; nil }
  with_dir do |dir|
    file = File.join(dir, "deploy.yml")
    yaml.try { |text| File.write(file, text) }
    source.try { |text| Dir.mkdir(File.join(dir, "src")); File.write(File.join(dir, "src/app.cr"), text) }
    return {cli.run(["dev", "--config", file] + args.map(&.to_s).to_a), output.to_s, err.to_s}
  end
  raise "unreachable"
end

describe "flint dev" do
  it "starts what runs as a server, on this machine only, away from the data and the secrets of deploy.yml" do
    hosts = FakeHosts.new
    code, output, err = dev(hosts, "--json")
    code.should eq 0
    env = JSON.parse(output)["env"].as_h
    env.keys.should eq %w[DATABASE_URL STATS_DATABASE_URL REDIS_URL]
    env["DATABASE_URL"].as_s.should match /\Apostgres:\/\/my_shop:development@127\.0\.0\.1:\d+\/my_shop\z/
    env["REDIS_URL"].as_s.should match /\Aredis:\/\/127\.0\.0\.1:\d+\z/
    env.values.map(&.as_s[/:(\d+)(\/|\z)/, 1]).uniq!.size.should eq 3

    boots = hosts.sent.map(&.command.argv).select(&.includes?("--publish"))
    boots.size.should eq 3
    words = hosts.sent.flat_map(&.command.argv)
    words.should contain "my-shop-dev-main:/data"
    words.should contain "work_mem=8MB"
    (words + [output, err]).none? { |word| word.includes?("precious") || word.includes?("10.0.0.1") }.should be_true
  end

  it "leaves alone what runs already, and keeps its port" do
    hosts = FakeHosts.new
    digest = ""
    dev(hosts, "--json")
    hosts.sent.each { |sent| sent.command.argv.find(&.starts_with?("flint.settings=")).try { |label| digest = label.partition('=').last } }
    digest.should_not be_empty
    port = hosts.sent.flat_map(&.command.argv).reverse_each.find!(&.starts_with?("127.0.0.1:")).split(':')[1]
    again = FakeHosts.new
    again.answers["PortBindings"] = Flint::Result.new(0, "running #{digest} #{port}\n", "")
    _, output, err = dev(again)
    output.should contain "REDIS_URL=redis://127.0.0.1:#{port}"
    err.should contain "jobs runs already"
  end

  it "runs a program with the environment, and says nothing on stdout" do
    ran = [] of {Array(String), Hash(String, String)}
    code, output, _ = dev(FakeHosts.new, "--", "azu", "dev", "--verbose", ran: ran)
    code.should eq 0
    output.should be_empty
    ran.first.first.should eq %w[azu dev --verbose]
    ran.first.last.has_key?("DATABASE_URL").should be_true
  end

  it "starts what the app declares, under the names it reads, also without a deploy.yml" do
    source = %(Azu.infrastructure do\n  redis :queue, url: "QUEUE_URL"\n  redis :cache, url: "CACHE_URL"\n  database :main, url: "MAIN_URL", engine: :postgres\nend)
    env = JSON.parse(dev(FakeHosts.new, "--json", source: source)[1])["env"].as_h
    env.keys.should eq %w[MAIN_URL DATABASE_URL QUEUE_URL CACHE_URL]
    env = JSON.parse(dev(FakeHosts.new, "--json", source: source, file: nil)[1])["env"].as_h
    env.keys.should eq %w[QUEUE_URL CACHE_URL MAIN_URL]
    dev(FakeHosts.new, file: nil)[2].should contain "There is no"
  end

  it "stops them" do
    hosts = FakeHosts.new
    dev(hosts, "--stop")[1].should contain "Nothing was running"
    hosts.answers["echo stopped"] = Flint::Result.new(0, "stopped\n", "")
    dev(hosts, "--stop")[1].should contain "Stopped main, stats, jobs"
    dev(hosts, "--stop", "--", "azu").first.should eq 2
    dev(hosts, "--json", "--", "azu").first.should eq 2
  end
end
