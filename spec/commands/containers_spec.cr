require "../spec_helper"
require "../support/fake_hosts"

private LIVE = "261230-120000-bbbb"
private OLD  = "261229-120000-aaaa"

private FILE = <<-YAML
  service: shop
  image: shop
  roles:
    web: { hosts: [web1, web2], port: 4000 }
    worker: { hosts: [web1], command: [./shop, worker] }
  proxy: { host: shop.example.com, tls: { mode: off } }
  YAML

private def running : FakeHosts
  hosts = FakeHosts.new
  {"web1" => %w[web worker migrate], "web2" => %w[web]}.each do |host, roles|
    containers = [LIVE, OLD].flat_map do |release|
      roles.map { |role| "container #{role} #{release} abc #{release == LIVE && role != "migrate" ? "running" : "exited"} shop-#{role}-#{release}" }
    end
    hosts.facts[host] = "#{FakeHosts::READY}\nlive shop-web-#{LIVE}:4000\n#{containers.join('\n')}"
  end
  hosts
end

private def on(hosts : FakeHosts, *args : String) : {Int32, String, String}
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), FILE)
    return run_on(hosts, dir, *args)
  end
  raise "unreachable"
end

# Which containers a script was started for.
private def named(hosts : FakeHosts) : Array(String)
  hosts.sent.select(&.command.argv[2].includes?("docker logs")).map { |sent| "#{sent.host} #{sent.command.argv[4]}" }.sort!
end

describe "flint logs" do
  it "reads the release that serves, on every host, in the order things happened" do
    hosts = running
    hosts.answers["docker logs"] = Flint::Result.new(0, "2026-12-30T12:00:02.0Z second: 1\n2026-12-30T12:00:01.0Z first\n", "")
    code, output, _ = on(hosts, "logs", "--lines", "5", "--since", "10m")
    code.should eq 0
    named(hosts).should eq ["web1 shop-web-#{LIVE}", "web1 shop-worker-#{LIVE}", "web2 shop-web-#{LIVE}"]
    hosts.sent.last.command.argv[-2..].should eq %w[5 10m]
    output.lines.first.should eq "web@web1     first"
    output.lines.last.should contain "second: 1"
  end

  it "reads one role, one host or an older release" do
    hosts = running
    on(hosts, "logs", "web", "--host", "web2", "--release", OLD)
    named(hosts).should eq ["web2 shop-web-#{OLD}"]
    hosts.sent.clear
    on(hosts, "logs", "migrate")
    named(hosts).should eq ["web1 shop-migrate-#{LIVE}"]
  end

  it "refuses what is not there, and to follow as one JSON document" do
    on(running, "logs", "db")[0].should eq 2
    on(running, "logs", "worker", "--host", "web2")[0].should eq 2
    on(running, "logs", "--release", "261111-111111-xxxx")[0].should eq 1
    on(running, "logs", "--follow", "--json")[0].should eq 2
    on(running, "logs", "--lines", "many")[0].should eq 2
  end

  it "follows every host" do
    _, output, _ = on(running, "logs", "--follow")
    output.lines.sort!.should eq ["web@web1     hello from web1", "web@web2     hello from web2"]
  end
end

describe "flint exec" do
  it "runs the program as it was written, in the release that serves" do
    hosts = running
    on(hosts, "exec", "--", "sh", "-c", "echo $HOME; exit")[0].should eq 0
    hosts.sent.last.host.should eq "web1"
    hosts.sent.last.command.argv.should eq ["docker", "exec", "-i", "shop-web-#{LIVE}", "sh", "-c", "echo $HOME; exit"]
    on(hosts, "exec", "--role", "worker", "--", "ls")
    hosts.sent.last.command.argv[3].should eq "shop-worker-#{LIVE}"
  end

  it "says how the program ended" do
    hosts = running
    hosts.attached = 3
    code, _, err = on(hosts, "exec", "--", "false")
    code.should eq 1
    err.should contain "false ended with exit code 3"
    code, output, _ = on(hosts, "exec", "--json", "--", "true")
    code.should eq 0
    JSON.parse(output)["exit_code"].should eq 0
  end

  it "does not start a stopped release" do
    on(running, "exec", "--release", OLD, "--", "ls")[0].should eq 1
  end
end
