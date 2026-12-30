require "./lock"
require "./image"
require "./containers"
require "./traffic"
require "./tidy"

module Flint
  # The steps of a plan, in order. They follow from the plan alone, so a resume on another machine builds the same ones.
  module Steps
    def self.for(context : Context) : Array(Saga::Step)
      steps = [LockHosts.new(context, "lock", context.config.all_hosts)] of Saga::Step
      if context.plan.kind.deploy?
        steps << BuildImage.new(context, "build")
        if context.config.registry.direct?
          steps << SendImage.new(context, "send", context.config.hosts)
        else
          steps << PushImage.new(context, "push") << PullImage.new(context, "pull", context.config.hosts)
        end
      end
      traffic(context, steps)
      roles(context, steps)
      steps << Drain.new(context, "drain", context.config.hosts)
      steps << Prune.new(context, "prune", context.config.hosts)
      steps << CleanBuilder.new(context, "clean") if context.plan.kind.deploy?
      steps << UnlockHosts.new(context, "unlock", context.config.all_hosts)
    end

    # Everything up to the swap: the new release runs and is healthy before anyone is sent to it.
    private def self.traffic(context : Context, steps : Array(Saga::Step)) : Nil
      config = context.config
      proxy = config.proxy
      web = proxy.try { |found| config.roles[found.role] }
      port = web.try(&.port)
      steps << BootRole.new(context, "boot", proxy.role, web) if proxy && web
      if (migrate = config.migrate) && context.plan.kind.deploy?
        migrate.snapshot.try { |name| steps << SaveSnapshot.new(context, "snapshot", name) }
        steps << Migrate.new(context, "migrate", config.migrate_host, migrate.command)
      end
      return unless proxy && web && port

      steps << CheckHealth.new(context, "health", web.hosts, port)
      if config.deploy.canary_gate? && context.plan.kind.deploy?
        expose(context, steps, web.hosts, port, canary: true)
        steps << Saga::Gate.new("gate", "wait for `flint promote`; the release is at #{proxy.canary_host}")
      end
      expose(context, steps, web.hosts, port)
    end

    private def self.expose(context : Context, steps : Array(Saga::Step), hosts : Array(String), port : Int32, canary : Bool = false) : Nil
      edge = context.config.edge
      direct = hosts - [edge]
      steps << SetRoute.new(context, canary ? "canary-route" : "route", direct, canary) unless direct.empty?
      steps << Swap.new(context, canary ? "canary" : "swap", hosts, port, canary)
      steps << SetEdge.new(context, canary ? "canary-edge" : "edge", [edge], canary) if edge
    end

    private def self.roles(context : Context, steps : Array(Saga::Step)) : Nil
      config = context.config
      config.roles.each do |name, role|
        next if name == config.proxy.try(&.role)
        steps << RollRole.new(context, "roll-#{name}", name, role)
      end
    end
  end
end
