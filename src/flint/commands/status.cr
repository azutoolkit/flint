require "./host_command"

module Flint::Commands
  class Status < HostCommand
    HISTORY = 10

    def name : String
      "status"
    end

    def summary : String
      "Show what runs where, who holds the lock, and the last deploys"
    end

    protected def options(parser : OptionParser) : Nil
      super
      preview_option(parser)
    end

    def work : Nil
      facts = FanOut.map(config.all_hosts, config.deploy.parallel) { |host| ask(host) }
      history = mirror.list(HISTORY) rescue [] of SagaMirror::Copy
      return stdout.puts(document(facts, history)) if json?
      facts.each { |fact| show(fact) }
      return if history.empty?
      stdout.puts "\nDeploys, newest first"
      table(history.map { |copy| row(copy) })
    end

    private def ask(host : String) : HostFacts | String
      HostFacts.ask(transport, host, config.service)
    rescue ex : Saga::Unreachable | Transport::Failed
      ex.message.to_s
    end

    private def show(fact : HostFacts | String) : Nil
      return stdout.puts("Not answering: #{fact}") if fact.is_a?(String)
      in_front = fact.host == config.edge && !config.hosts.includes?(fact.host)
      stdout.puts "#{fact.host}: #{in_front ? "in front of #{config.web_hosts.join(", ")}" : "#{fact.release || "no release"} is live"}"
      fact.missing(config.proxied?(fact.host)).each { |what| stdout.puts "  missing: #{what} (run `flint setup`)" }
      fact.lock.try { |lock| stdout.puts "  locked by #{lock}" }
      containers = fact.containers.sort_by { |container| {container.role, container.release} }
      table(containers.map { |container| [container.role, container.release, container.version, container.state] })
    end

    private def row(copy : SagaMirror::Copy) : Array(String)
      plan = Plan.from_json(copy.plan)
      [copy.id, plan.kind.to_s.downcase, plan.version, plan.by, Status.of(copy.state)]
    end

    # What a journal says about a saga nobody asked further.
    def self.of(state : Saga::State) : String
      return state.closed.to_s.underscore if state.closed
      return "waiting at the gate" if state.gate
      return "undo not finished" if state.turned_back?
      state.committed? ? "live, tidying up not finished" : "not finished"
    end

    private def document(facts : Array(HostFacts | String), history : Array(SagaMirror::Copy)) : String
      hosts = facts.zip(config.all_hosts).map do |fact, host|
        fact.is_a?(String) ? {host: host, error: fact} : {host: host, release: fact.release, lock: fact.lock, missing: fact.missing(config.proxied?(host)), containers: fact.containers}
      end
      deploys = history.map do |copy|
        plan = Plan.from_json(copy.plan)
        {id: copy.id, kind: plan.kind, release: plan.release, version: plan.version, by: plan.by, at: copy.created_at.to_rfc3339,
         status: Status.of(copy.state), gate: copy.state.gate, reason: copy.state.reason}
      end
      {ok: true, service: config.service, hosts: hosts, deploys: deploys}.to_json
    end
  end

  class Lock < HostCommand
    @yes = false

    # Prints what the lock said.
    REMOVE = %(readlink "$1/lock" || true; rm -f "$1/lock")

    def name : String
      "lock"
    end

    def summary : String
      "Show who holds the deploy lock, or remove one that was left behind"
    end

    def arguments : String
      "[status|release]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    def notes : String
      "A deploy that stopped is better ended with `flint deploy --resume` or `flint abort`: both undo or finish it, and unlock."
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--yes", "Remove the lock without asking") { @yes = true }
    end

    def work : Nil
      case action = positional.first? || "status"
      when "status"  then status
      when "release" then release
      else                raise UsageError.new("There is no `flint lock #{action}`: use status or release")
      end
    end

    private def holders : Hash(String, String?)
      facts = FanOut.map(config.all_hosts, config.deploy.parallel) { |host| HostFacts.ask(transport, host, config.service) }
      facts.to_h { |fact| {fact.host, fact.lock} }
    end

    private def status : Nil
      held = holders
      return stdout.puts({ok: true, service: config.service, locks: held}.to_json) if json?
      held.each { |host, lock| stdout.puts "#{host}: #{lock ? "locked by #{lock}" : "free"}" }
    end

    private def release : Nil
      held = holders.compact
      unless held.empty?
        confirm("Remove the lock of #{config.service} held by #{held.values.uniq!.join(", ")}? A deploy that still runs would go on without it.", @yes)
        FanOut.each(held.keys, config.deploy.parallel) { |host| transport.run!(host, Command.script(REMOVE, [Names.home(config.service)])); nil }
      end
      return stdout.puts({ok: true, service: config.service, released: held}.to_json) if json?
      stdout.puts held.empty? ? "#{config.service} is not locked" : "Unlocked #{held.keys.join(", ")}"
    end
  end
end
