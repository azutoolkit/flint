require "../../src/flint/ssh/transport"

# Hosts that answer Flint's question about their state from a text, and everything else with success. Every command is
# kept.
class FakeHosts < Flint::Transport
  record Sent, host : String, command : Flint::Command

  READY = <<-TEXT
    arch x86_64
    user 1000:1000
    curl yes
    root yes
    docker 29.1.0
    network yes
    caddy running #{Flint::Caddy::IMAGE}
    TEXT

  getter sent = [] of Sent
  getter facts = Hash(String, String).new(READY)
  # Answers by a part of the script.
  getter answers = {} of String => Flint::Result

  def run(host : String, command : Flint::Command, log : (String -> Nil)? = nil) : Flint::Result
    @sent << Sent.new(host, command)
    script = command.argv[2]
    return Flint::Result.new(0, facts[host], "") if script.ends_with?(Flint::HostFacts::ASK)
    @answers.each { |part, answer| return answer if script.includes?(part) }
    Flint::Result.new(0, script.includes?("--unix-socket") ? "200\n{}" : "", "")
  end

  def follow(host : String, command : Flint::Command, &block : String -> Nil) : Nil
    @sent << Sent.new(host, command)
    block.call("web hello from #{host}")
  end

  def docker(host : String) : Hash(String, String?)
    {"DOCKER_HOST" => "unix:///#{host}"} of String => String?
  end

  # The exit code `attach` answers.
  property attached = 0

  def attach(host : String, command : Flint::Command, tty : Bool) : Int32
    @sent << Sent.new(host, command)
    attached
  end

  def scripts : Array(String)
    sent.map(&.command.argv[2])
  end
end

# Runs a command of the CLI against the fake hosts, in a checkout of its own.
def run_on(hosts : FakeHosts, dir : String, *args : String) : {Int32, String, String}
  output, err = IO::Memory.new, IO::Memory.new
  cli = Flint::CLI.new(output, err)
  cli.commands.each do |command|
    command.connect = ->(_config : Flint::Config) { hosts.as(Flint::Transport) } if command.is_a?(Flint::Commands::HostCommand)
  end
  name, *rest = args.to_a
  {cli.run([name, "--config", File.join(dir, "deploy.yml")] + rest), output.to_s, err.to_s}
end
