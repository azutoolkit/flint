require "../spec_helper"
require "../support/fake_hosts"

private SHOP = <<-YAML
  service: shop
  image: shop
  registry: { mode: direct }
  roles: { web: { hosts: [web1], port: 4000 } }
  proxy: { host: shop.example.com }
  env: { secret: [DATABASE_URL] }
  YAML

# A quote and a backslash look different once they are in JSON.
private SECRET = %q(correct-horse "staple" \x)

private def checkout(&)
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), SHOP)
    Dir.mkdir(File.join(dir, ".flint"))
    File.write(File.join(dir, ".flint", "secrets.env"), "DATABASE_URL='#{SECRET}'\n")
    %w[.dockerignore .gitignore].each { |file| File.write(File.join(dir, file), ".flint\n") }
    commit(dir, "first")
    yield dir
  end
end

private def commit(dir : String, text : String) : Nil
  File.write(File.join(dir, "app"), text)
  [%w[init -q], %w[add .], %w[-c user.name=spec -c user.email=spec@example.com commit -qm x]].each do |words|
    Process.run("git", words, chdir: dir).success?.should be_true
  end
end

private def propose(hosts : FakeHosts, dir : String) : String
  code, output, _ = run_on(hosts, dir, "deploy", "--propose", "--json")
  code.should eq 0
  JSON.parse(output)["id"].as_s
end

private def approve(dir : String, answer : String?, id : String? = nil) : {Int32, String, String}
  output, err = IO::Memory.new, IO::Memory.new
  command = Flint::Commands::Approve.new
  command.stdout, command.stderr, command.ask = output, err, ->(_question : String) { answer.as(String?) }
  {command.call(["--config", File.join(dir, "deploy.yml"), id].compact), output.to_s, err.to_s}
end

private class Agent
  getter calls = [] of Array(String)
  property answer : {Int32, String} = {0, %({"ok":true})}

  def initialize(dir : String)
    runner = Flint::MCPServer::Runner.new do |words, _started, said|
      @calls << words
      said.call("a line with #{SECRET}")
      answer
    end
    @output = IO::Memory.new
    @server = Flint::MCPServer.new(File.join(dir, "deploy.yml"), IO::Memory.new, @output, runner)
  end

  def progress : String
    @output.to_s
  end

  def ask(method : String, params = {} of String => String) : JSON::Any
    JSON.parse(@server.handle({jsonrpc: "2.0", id: 1, method: method, params: params}.to_json).to_s)
  end

  def tool(name : String, arguments = {} of String => String) : JSON::Any
    ask("tools/call", {name: name, arguments: arguments, _meta: {progressToken: "t"}})["result"]
  end
end

describe "flint approve" do
  it "is what a proposed plan waits for, and is used up by one deploy" do
    checkout do |dir|
      hosts = FakeHosts.new
      id = propose(hosts, dir)
      hosts.scripts.uniq.size.should eq 1
      File.read(File.join(dir, ".flint", "plans", "#{id}.json")).should_not contain "correct-horse"

      code, output, _ = run_on(hosts, dir, "deploy", "--approved", id, "--json")
      code.should eq 1
      JSON.parse(output)["error"].as_s.should contain "Nobody has approved"

      approve(dir, nil)[0].should eq 2
      approve(dir, "n")[2].should contain "Not approved"
      code, output, shown = approve(dir, "y")
      code.should eq 0
      output.should contain "--approved #{id}"
      shown.should contain "boot on web1"

      proposals = Flint::Proposals.new(dir)
      plan = proposals.approved(id)
      proposals.use(plan)
      expect_raises(Flint::Error, "deployed already") { proposals.use(plan) }
      expect_raises(Flint::Error, "deployed already") { proposals.approved(id) }
      expect_raises(Flint::Error, "deployed already") { proposals.approve(plan, "eve") }
      approve(dir, "y")[2].should contain "No plan waits"
    end
  end

  it "does not count for anything else than what was seen" do
    checkout do |dir|
      hosts = FakeHosts.new
      refused = ->(id : String) { run_on(hosts, dir, "deploy", "--approved", id)[2] }
      id = propose(hosts, dir)
      approve(dir, "y", id)[0].should eq 0
      commit(dir, "second")
      refused.call(id).should contain "the commit changed"

      id = propose(hosts, dir)
      approve(dir, "y", id)
      hosts.facts["web1"] = FakeHosts::READY + "\nlive shop-web-261229-120000-abcd:4000"
      refused.call(id).should contain "the release that is live changed"

      id = propose(hosts, dir)
      approve(dir, "y", id)
      file = File.join(dir, ".flint", "plans", "#{id}.json")
      File.write(file, File.read(file).sub(%("host":"shop.example.com"), %("host":"evil.example.com")))
      refused.call(id).should contain "not what was approved"

      id = propose(hosts, dir)
      approve(dir, "y", id)
      file = File.join(dir, ".flint", "plans", "#{id}.approved")
      File.write(file, File.read(file).sub(/"at":\d+/, %("at":#{2.hours.ago.to_unix_ms})))
      refused.call(id).should contain "older than an hour"
      hosts.scripts.none?(&.includes?("ln -sn")).should be_true
    end
  end

  it "does not go with changes that are not committed" do
    checkout do |dir|
      run_on(FakeHosts.new, dir, "deploy", "--propose", "--dirty")[0].should eq 2
      run_on(FakeHosts.new, dir, "deploy", "--approved", "../x")[0].should eq 2
    end
  end
end

describe Flint::MCPServer do
  it "says what it is and which tools change something" do
    checkout do |dir|
      agent = Agent.new(dir)
      agent.ask("initialize", {protocolVersion: "2025-06-18"})["result"]["protocolVersion"].should eq "2025-06-18"
      agent.ask("initialize", {protocolVersion: "1999-01-01"})["result"]["protocolVersion"].should eq Flint::MCPServer::PROTOCOLS.first
      tools = agent.ask("tools/list")["result"]["tools"].as_a
      tools.reject(&.["annotations"]["readOnlyHint"].as_bool).map(&.["name"].as_s).should eq %w[plan deploy]
      agent.ask("server/discover")["error"]["code"].should eq -32601
      agent.ask("tools/call", {name: "rollback"})["error"]["code"].should eq -32602
    end
  end

  it "runs commands that exist, with options they have" do
    known = Flint::CLI.new.commands.to_h { |command| {command.name, command.declared_options.flat_map(&.names)} }
    Flint::MCPServer::TOOLS.each do |tool|
      options = known[tool.words.first]
      tool.words.select(&.starts_with?("--")).each { |option| options.should contain option }
      tool.arguments.reject(&.name.in?("role", "id", "name")).each { |argument| options.should contain "--#{argument.name}" }
    end
  end

  it "takes no argument for an option" do
    checkout do |dir|
      agent = Agent.new(dir)
      agent.tool("logs", {role: "web", lines: 20})["isError"].should be_false
      agent.calls.last.should eq ["logs", "web", "--lines=20", "--json", "--config", File.join(dir, "deploy.yml")]
      [{"logs", {role: "--follow"}}, {"logs", {since: "--x"}}, {"logs", {lines: 100_000}}, {"logs", {lines: "5"}}, {"deploy", {id: "x --dirty"}},
       {"deploy", {dirty: true}}].each do |name, arguments|
        agent.tool(name, arguments)["isError"].should be_true
      end
      agent.tool("deploy")["content"][0]["text"].as_s.should contain "id is missing"
      agent.calls.size.should eq 1
    end
  end

  it "hides secrets, also in what a running command says" do
    checkout do |dir|
      agent = Agent.new(dir)
      agent.answer = {1, {ok: false, lines: [{text: "with #{SECRET}!"}]}.to_json}
      answer = agent.tool("logs")
      answer["isError"].should be_true
      answer["structuredContent"]["lines"][0]["text"].should eq "with [secret DATABASE_URL]!"
      (answer.to_json + agent.progress).should_not contain "correct-horse"
      agent.progress.should contain "notifications/progress"
    end
  end

  it "answers when a command prints nothing" do
    checkout do |dir|
      agent = Agent.new(dir)
      agent.answer = {1, ""}
      agent.tool("status")["structuredContent"]["error"].as_s.should contain "exit code 1"
    end
  end
end
