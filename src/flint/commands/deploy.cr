require "./host_command"
require "../declared"

module Flint::Commands
  class Deploy < SagaCommand
    @plan_only = false
    @dirty = false
    @resume : String? = nil

    def name : String
      "deploy"
    end

    def summary : String
      "Build the app and put it live, or undo it all when a step fails"
    end

    def notes : String
      <<-TEXT
        Everything up to the moment a release is live is undone, newest step first, when something fails. A host that
        cannot be reached stops the deploy instead; --resume goes on where it stopped, also from another machine.
        What an Azu app declares with `Azu.infrastructure` must have a place under env, or nothing starts.
        The database keeps what a migration did: write migrations the release before can live with.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--plan", "Show what would be done, and change nothing") { @plan_only = true }
      parser.on("--dry-run", "The same as --plan") { @plan_only = true }
      parser.on("--dirty", "Deploy although there are changes that are not committed") { @dirty = true }
      parser.on("--resume ID", "Go on with a deploy or a rollback that stopped") { |id| @resume = id }
    end

    def work : Nil
      if id = @resume
        raise UsageError.new("--resume follows the plan it began with: leave out --plan and --dirty") if @plan_only || @dirty
        return carry_out(reopen(id))
      end
      Workdir.check_git(dir)
      Workdir.check_image(dir, config.builder)
      Declared.read(dir).check(config, secrets)
      planner = Planner.new(config, transport)
      plan = planner.deploy(Git.read(dir), secrets, @dirty)
      planner.notes.each { |note| stderr.puts "note: #{note}" }
      return PlanView.new(plan, Steps.for(context(plan))).print(stdout, json?) if @plan_only
      carry_out(open(plan))
    end
  end

  class Rollback < SagaCommand
    @plan_only = false

    def name : String
      "rollback"
    end

    def summary : String
      "Put an older release live again, from the containers that are still on the hosts"
    end

    def notes : String
      "Without a release it goes back to the one before. Only the code goes back: the database stays as it is."
    end

    def arguments : String
      "[RELEASE]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--plan", "Show what would be done, and change nothing") { @plan_only = true }
    end

    def work : Nil
      planner = Planner.new(config, transport)
      release = positional.first? || planner.rollback_releases.first? || raise Error.new("There is no older release of #{config.service} on the hosts")
      copy = mirror.read(release).try(&.plan) || store.find?(release).try(&.plan)
      raise Error.new("There is no release #{release} of #{config.service}. `flint status` lists them") unless copy
      plan = planner.rollback(Plan.from_json(copy))
      return PlanView.new(plan, Steps.for(context(plan))).print(stdout, json?) if @plan_only
      carry_out(open(plan))
    end
  end

  class Promote < SagaCommand
    def name : String
      "promote"
    end

    def summary : String
      "Send everyone to the release that waits at the canary gate"
    end

    def arguments : String
      "[ID]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    def work : Nil
      carry_out(reopen(positional.first?), &.promote(Planner.who))
    end
  end

  class Abort < SagaCommand
    def name : String
      "abort"
    end

    def summary : String
      "Undo a deploy that waits at the canary gate or was stopped"
    end

    def arguments : String
      "[ID]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    def work : Nil
      carry_out(reopen(positional.first?), &.abort("aborted by #{Planner.who}"))
    rescue ex : Unsuccessful
      # To be undone is what was asked for.
      raise ex unless ex.outcome.status.undone?
      json? ? stdout.puts(ex.outcome.as_wanted.to_json) : stdout.puts(ex.outcome.text)
    end
  end

  # A plan, for people and for `--json`.
  struct PlanView
    def initialize(@plan : Plan, @steps : Array(Saga::Step))
    end

    def print(io : IO, json : Bool) : Nil
      json ? io.puts(to_json) : text(io)
    end

    private def text(io : IO) : Nil
      io.puts "#{@plan.kind} #{@plan.config.service} #{@plan.release} (commit #{@plan.version}#{", with uncommitted changes" if @plan.dirty?}), #{@plan.platform}"
      io.puts "Live now: #{@plan.previous || "nothing"}\n\n"
      committed = false
      @steps.each_with_index(1) do |step, number|
        if step.tidying? && !committed
          committed = true
          io.puts "     From here on the release is live and nothing is undone."
        end
        io.puts "#{number.to_s.rjust(3)}. #{step.id}#{" on #{step.targets.join(", ")}" unless step.targets.empty? || step.targets == [Saga::Step::LOCAL]}: #{step.effect}"
        step.undo_effect.try { |undo| io.puts "     if a later step fails: #{undo}" }
      end
      io.puts "\nNothing was changed."
    end

    def to_json(json : JSON::Builder) : Nil
      {
        ok: true, plan: @plan, digest: @plan.digest,
        steps: @steps.map do |step|
          {id: step.id, targets: step.targets, effect: step.effect, undo: step.undo_effect, gate: step.is_a?(Saga::Gate), after_commit: step.tidying?}
        end,
      }.to_json(json)
    end

    def to_json : String
      JSON.build { |json| to_json(json) }
    end
  end
end
