require "./plan"
require "./host_facts"
require "./git"
require "./context"
require "../saga/fan_out"

module Flint
  # Decides what a deploy or a rollback will do. It looks at the hosts and changes nothing.
  class Planner
    getter config : Config
    getter facts : Array(HostFacts)
    # What a person should know, though it stops nothing.
    getter notes = [] of String

    def initialize(@config : Config, @transport : Transport)
      @facts = FanOut.map(@config.all_hosts, @config.deploy.parallel) { |host| HostFacts.ask(@transport, host, @config.service) }
    end

    def self.who : String
      "#{ENV["USER"]? || "someone"}@#{System.hostname}"
    end

    def deploy(git : Git, secrets : Secrets, allow_dirty : Bool = false) : Plan
      if git.dirty && !allow_dirty
        raise Error.new("There are changes that are not committed, so the release could not be told from #{git.commit}. Commit them, or pass --dirty")
      end
      check_hosts
      check_builder
      # Now, not when half of the hosts have started.
      secrets.fetch((config.env.secret + [config.registry.password.try(&.secret)].compact).uniq)
      id = Plan.new_id
      Plan.new(id: id, kind: Plan::Kind::Deploy, release: id, previous: previous, version: git.commit, dirty: git.dirty,
        by: Planner.who, platform: platform, config: config)
    end

    # `deployed` is the plan that made the release: its containers have its port, its roles and its environment, so the
    # rollback follows its configuration. How hosts are reached and how long things may take stays as it is now.
    def rollback(deployed : Plan) : Plan
      check_hosts
      raise Error.new("#{deployed.release} is the release that is live") if deployed.release == previous
      old = deployed.config.with_rollout_of(config)
      unless old.all_hosts == config.all_hosts
        raise Error.new("#{deployed.release} ran on #{old.all_hosts.join(", ")}, and deploy.yml now says #{config.all_hosts.join(", ")}. Deploy the old commit instead")
      end
      gone = old.roles.flat_map { |name, role| role.hosts.reject { |host| fact(host).release?(deployed.release, name) }.map { |host| "#{name} on #{host}" } }
      raise Error.new("The containers of #{deployed.release} are gone (#{gone.join(", ")}). Deploy its commit #{deployed.version} instead") unless gone.empty?
      Plan.new(id: Plan.new_id, kind: Plan::Kind::Rollback, release: deployed.release, previous: previous, version: deployed.version,
        dirty: deployed.dirty?, by: Planner.who, platform: deployed.platform, config: old)
    end

    # The release that is live.
    def previous : String?
      releases = facts.select { |fact| config.web_hosts.empty? || config.web_hosts.includes?(fact.host) }.map(&.release).uniq!
      notes << "The hosts serve different releases now: #{facts.map { |fact| "#{fact.host} #{fact.release || "none"}" }.join(", ")}" if releases.size > 1
      fact(config.primary).release
    end

    # The older releases every host still has, newest first.
    def rollback_releases : Array(String)
      live = fact(config.primary).release
      fact(config.primary).containers.reject { |container| container.role == Names::MIGRATE }.map(&.release).uniq!
        .reject { |release| live.nil? || release >= live }.sort!.reverse!
    end

    private def fact(host : String) : HostFacts
      facts.find! { |fact| fact.host == host }
    end

    private def check_hosts : Nil
      missing = facts.compact_map do |fact|
        list = fact.missing(proxied: config.proxied?(fact.host))
        "#{fact.host} lacks #{list.join(", ")}" unless list.empty?
      end
      raise Error.new("Not ready: #{missing.join("; ")}. Run `flint setup`") unless missing.empty?
      facts.each do |fact|
        next unless lock = fact.lock
        raise Error.new("#{config.service} is locked on #{fact.host} by #{lock}. See `flint status`")
      end
    end

    private def check_builder : Nil
      return unless host = config.builder.host
      found = facts.find { |fact| fact.host == host } || HostFacts.ask(@transport, host, config.service)
      raise Error.new("Not ready: the builder #{host} lacks Docker, usable by the ssh user. Run `flint setup`") unless found.docker
      notes << "The builder #{host} is #{found.platform}, and the image is for #{platform}: it has to emulate that, which is slow" if found.platform != platform
    end

    # The image has one architecture, so the hosts do too.
    private def platform : String
      running = facts.select { |fact| config.hosts.includes?(fact.host) }
      found = running.map(&.platform).uniq!
      if found.size > 1
        raise Error.new("The hosts have different architectures: #{running.map { |fact| "#{fact.host} #{fact.platform}" }.join(", ")}")
      end
      wanted = config.builder.platform
      raise Error.new("builder.platform is #{wanted}, and the hosts are #{found.first}") if wanted && wanted != found.first
      found.first
    end
  end
end
