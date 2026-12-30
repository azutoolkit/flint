require "./host_command"
require "../deploy/host_setup"

module Flint::Commands
  class Setup < HostCommand
    @yes = false
    @upgrade_proxy = false

    def name : String
      "setup"
    end

    def summary : String
      "Make the hosts ready: Docker, Flint's directory and network, and the proxy"
    end

    def notes : String
      "It checks every host first and lists what it would change. What is there already is left alone."
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--yes", "Make the changes without asking") { @yes = true }
      parser.on("--upgrade-proxy", "Replace a proxy of another version") { @upgrade_proxy = true }
    end

    def work : Nil
      hosts = FanOut.map((config.hosts + [config.builder.host].compact).uniq, config.deploy.parallel) do |host|
        HostSetup.new(transport, host, config.service, config.web_hosts.includes?(host), @upgrade_proxy)
      end
      obstacles = hosts.flat_map(&.obstacles)
      raise Error.new("Nothing was changed.\n#{obstacles.join('\n')}") unless obstacles.empty?
      hosts.compact_map(&.note).each { |note| stderr.puts "note: #{note}" }

      open = hosts.reject(&.changes.empty?)
      unless open.empty?
        open.each { |host| host.changes.each { |change| stderr.puts "#{host.host}: #{change.what}" } }
        confirm("Make these changes?", @yes)
        FanOut.each(open, config.deploy.parallel) { |host| host.apply { |line| stderr.puts "#{host.host} | #{line}" } }
      end
      return stdout.puts({ok: true, hosts: hosts.map { |host| {host: host.host, changed: host.changes.map(&.what)} }}.to_json) if json?
      stdout.puts "#{hosts.map(&.host).join(", ")} #{hosts.size == 1 ? "is" : "are"} ready"
    end
  end
end
