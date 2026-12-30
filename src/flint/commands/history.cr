require "./host_command"
require "../history_document"

module Flint::Commands
  # What this machine knows of its deploys, without asking a host. `flint/dev` reads the JSON for the dashboard.
  class History < HostCommand
    alias Entry = HistoryDocument::Entry

    LIMIT = 20
    # So the document stays small enough to be read every second.
    MAX_LINES = 200

    @limit = LIMIT

    def name : String
      "history"
    end

    def summary : String
      "Show the deploys made from this directory, or one with its steps and output"
    end

    def arguments : String
      "[ID]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    def notes : String
      "It asks no host. `flint status` does, and also knows the deploys made on other machines."
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--limit N", "How many deploys to show (default: #{LIMIT})") do |text|
        @limit = text.to_i?.try { |count| count if 1 <= count <= 100 } || raise UsageError.new("--limit takes a number from 1 to 100")
      end
    end

    def work : Nil
      entries = read
      return stdout.puts(HistoryDocument.new(config.service, entries).to_json) if json?
      return show(entries.first) if positional.first?
      return stdout.puts("Nothing was deployed from this directory") if entries.empty?
      table(entries.map { |entry| [entry.id, entry.kind, entry.version, entry.by, entry.status.tr("_", " ")] })
    end

    private def read : Array(Entry)
      id = positional.first?
      sagas = File.exists?(File.join(dir, Saga::Store::PATH)) ? found(id) : [] of Saga::Store::Entry
      raise Error.new("There is no deploy #{id} of #{config.service} on this machine") if id && sagas.empty?
      sagas.map_with_index { |saga, index| entry(saga, with_lines: index == 0) }
    end

    private def found(id : String?) : Array(Saga::Store::Entry)
      return store.recent(config.service, @limit) unless id
      [store.find?(id)].compact.select(&.service.==(config.service))
    end

    private def entry(saga : Saga::Store::Entry, with_lines : Bool) : Entry
      plan = Plan.from_json(saga.plan)
      state = Saga::State.new(store.events(saga.id))
      lines = store.lines(saga.id, MAX_LINES).map { |line| "#{line.step}#{" #{line.target}" unless line.target == Saga::Step::LOCAL} | #{line.text}" } if with_lines
      Entry.new(id: saga.id, kind: plan.kind.to_s.underscore, release: plan.release, previous: plan.previous, version: plan.version, by: plan.by,
        status: status(state), reason: state.reason, gate: state.gate, committed: state.committed?, at: saga.created_at.to_unix_ms,
        steps: steps(plan, state), lines: lines)
    end

    # Nobody knows from the journal whether a process still works on it: `open` is both.
    private def status(state : Saga::State) : String
      return state.closed.to_s.underscore if state.closed
      return "waiting" if state.gate
      return "undoing" if state.turned_back?
      state.committed? ? "tidying_up" : "open"
    end

    private def steps(plan : Plan, state : Saga::State) : Array(HistoryDocument::Step)
      Steps.for(context(plan)).map do |step|
        places = step.is_a?(Saga::Gate) ? [Saga::Step::LOCAL] : step.targets
        targets = places.map do |target|
          HistoryDocument::Target.new(target, progress(step, target, state), state.error(step.id, target))
        end
        HistoryDocument::Step.new(step.id, step.effect, targets)
      end
    end

    private def progress(step : Saga::Step, target : String, state : Saga::State) : String
      return state.progress(step.id, target).to_s.underscore unless step.is_a?(Saga::Gate)
      return "done" if state.gate_passed?(step.id)
      state.gate == step.id ? "started" : "pending"
    end

    private def show(entry : Entry) : Nil
      stdout.puts "#{entry.kind.capitalize} #{entry.id} by #{entry.by}: #{entry.status.tr("_", " ")}"
      entry.reason.try { |reason| stdout.puts "Turned back: #{reason}" }
      stdout.puts
      table(entry.steps.flat_map { |step| step.targets.map { |target| [step.id, target.host, target.progress.tr("_", " "), target.error || ""] } })
      lines = entry.lines || [] of String
      stdout.puts unless lines.empty?
      lines.each { |line| stdout.puts line }
    end
  end
end
