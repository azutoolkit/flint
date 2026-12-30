require "./host_command"

module Flint::Commands
  # A command about containers that run already: which of them is said with a role, a host and a release.
  abstract class ContainerCommand < HostCommand
    @host : String?
    @release : String?

    record Found, host : String, container : HostFacts::Container do
      # `web@203.0.113.10`
      def label : String
        "#{container.role}@#{host}"
      end
    end

    protected def options(parser : OptionParser) : Nil
      super
      preview_option(parser)
      parser.on("--host HOST", "Only on this host") { |name| @host = name }
      parser.on("--release ID", "Of this release, not of the one that serves") { |id| @release = id }
    end

    # The hosts of a role, or every host; `--host` picks one of them.
    protected def hosts(role : String?) : Array(String)
      if role && role != Names::MIGRATE && !config.roles.has_key?(role)
        raise UsageError.new("There is no role #{role} in #{@config_path}. There is #{config.roles.keys.join(", ")}")
      end
      found = role.try { |name| config.roles[name]?.try(&.hosts) } || config.hosts
      return found unless host = @host
      raise UsageError.new("#{host} is not a host of #{role || config.service}. There is #{found.join(", ")}") unless found.includes?(host)
      [host]
    end

    # The containers of the release that serves (or of `--release`), role by role. The container of the migrations is
    # left out unless it is asked for by its role.
    protected def containers(role : String?) : Array(Found)
      found = FanOut.map(hosts(role), config.deploy.parallel) do |host|
        facts = HostFacts.ask(transport, host, config.service)
        release = @release || facts.release
        facts.containers
          .select { |container| container.release == release && (role ? container.role == role : container.role != Names::MIGRATE) }
          .map { |container| Found.new(host, container) }
      end
      found.flatten.sort_by! { |one| {one.container.role, one.host} }
    end

    protected def none(role : String?) : Error
      Error.new("No container of #{role || config.service}#{@release.try { |id| " #{id}" }} is on #{hosts(role).join(", ")}. `flint status` shows what is")
    end
  end
end
