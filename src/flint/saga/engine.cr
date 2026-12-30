require "./journal"
require "./step"
require "./fan_out"

module Flint
  module Saga
    # Runs the steps of a saga in order, each on its targets at once, and writes down every move first.
    #
    # - A step that fails turns the saga round: what happened is undone, newest first, the failed step included, since
    #   part of it may have happened.
    # - A target that cannot be reached stops the saga where it is, to be resumed (see `turn_back_when_unreachable?`).
    # - After the commit nothing is undone; tidying up is tried again.
    #
    # `run` goes on from whatever the journal says, so a first run and a resume are the same call.
    class Engine
      # `log` gets the output of a step: step, target, line. `clean` takes secrets out of every line and error before
      # anyone sees or stores it.
      def initialize(@journal : Journal, @steps : Array(Step), @parallel : Int32 = 10,
                     @pause : Int32 -> Nil = ->(attempt : Int32) { sleep (2 ** (attempt - 1)).seconds },
                     @clean : String -> String = ->(text : String) { text },
                     &@log : String, String, String -> Nil)
        ids = @steps.map(&.id)
        raise ArgumentError.new("two steps have one id") unless ids.uniq.size == ids.size
        if (first = @steps.index(&.tidying?)) && !@steps.skip(first).all?(&.tidying?)
          raise ArgumentError.new("a step after the commit must be tidying up")
        end
      end

      def self.new(journal : Journal, steps : Array(Step), parallel : Int32 = 10)
        new(journal, steps, parallel) { |_, _, _| }
      end

      def run : Status
        if closed = state.closed
          return closed
        end
        @steps.each do |step|
          break if state.turned_back?
          status = advance(step)
          return status if status
        end
        return undo if state.turned_back?
        commit
        close(Status::Completed)
      end

      # Lets the saga past the gate it waits at.
      def promote(by : String) : Nil
        gate = state.gate || raise Error.new("This deploy is not waiting at a gate")
        @journal.append(Event::Kind::GatePassed, gate, detail: by)
      end

      # Turns the saga round; `run` then undoes it.
      def abort(reason : String) : Nil
        raise Error.new("The new release is already live: use `flint rollback`") if state.committed? || state.closed.try(&.completed?)
        @journal.append(Event::Kind::TurnedBack, detail: reason) unless state.turned_back?
      end

      private def state : State
        @journal.state
      end

      # Does what is left of the step. Answers a status when the saga stops here, nil when it goes on (or back).
      private def advance(step : Step) : Status?
        return wait_at(step) if step.is_a?(Gate)
        commit if step.tidying?
        open = step.targets.reject { |target| state.progress(step.id, target).done? }
        FanOut.each(open, @parallel) { |target| perform(step, target) }
        left = step.targets.reject { |target| state.progress(step.id, target).done? }
        return if left.empty?
        return Status::Unfinished if step.tidying?

        failed = left.select { |target| state.progress(step.id, target).failed? }
        failed = left if failed.empty? && step.turn_back_when_unreachable?
        return Status::Interrupted if failed.empty?
        @journal.append(Event::Kind::TurnedBack, detail: failed.map { |target| describe(step, target) }.join("; "))
        nil
      end

      private def wait_at(gate : Gate) : Status?
        return if state.gate_passed?(gate.id)
        @journal.append(Event::Kind::GateReached, gate.id) unless state.gate == gate.id
        Status::Waiting
      end

      private def commit : Nil
        @journal.append(Event::Kind::Committed) unless state.committed?
      end

      private def close(status : Status) : Status
        @journal.append(Event::Kind::Closed, detail: status.to_s)
        status
      end

      private def describe(step : Step, target : String) : String
        "#{step.id}#{" on #{target}" unless target == Step::LOCAL}: #{state.error(step.id, target)}"
      end

      private def perform(step : Step, target : String) : Nil
        log = ->(line : String) { say(step, target, line) }
        attempt(step, target, Event::Kind::Failed, Event::Kind::Unreachable) do
          # Any earlier try leaves the step in doubt, also one that failed or lost its host.
          if !state.progress(step.id, target).pending? && step.done?(target)
            log.call("already done")
          else
            @journal.append(Event::Kind::Started, step.id, target)
            step.run(target, log)
          end
          @journal.append(Event::Kind::Done, step.id, target)
        end
      end

      private def say(step : Step, target : String, line : String) : Nil
        @log.call(step.id, target, @clean.call(line))
      end

      # Undoes every step that was at least started. A target whose undo failed is left alone from then on: undoing an
      # earlier step there could take away what still serves.
      private def undo : Status
        stuck = Set(String).new
        @steps.reverse_each do |step|
          next if step.tidying? || step.undo_effect.nil?
          next if step.undone_last? && !stuck.empty?
          targets = step.targets.reject do |target|
            progress = state.progress(step.id, target)
            stuck.includes?(target) || progress.pending? || progress.undone?
          end
          FanOut.each(targets, @parallel) { |target| undo(step, target) }
          targets.each { |target| stuck << target unless state.progress(step.id, target).undone? }
        end
        stuck.empty? ? close(Status::Undone) : Status::UndoIncomplete
      end

      private def undo(step : Step, target : String) : Nil
        log = ->(line : String) { say(step, target, line) }
        attempt(step, target, Event::Kind::UndoFailed, Event::Kind::UndoFailed) do
          @journal.append(Event::Kind::UndoStarted, step.id, target)
          step.undo(target, log)
          @journal.append(Event::Kind::Undone, step.id, target)
        end
      end

      # Tries the block again while the target cannot be reached, then writes down how it ended.
      private def attempt(step : Step, target : String, failed : Event::Kind, unreachable : Event::Kind, &) : Nil
        tried = 0
        loop do
          tried += 1
          begin
            yield
            return
          rescue ex : Unreachable
            if tried >= step.attempts
              @journal.append(unreachable, step.id, target, @clean.call(ex.message.to_s))
              return
            end
            say(step, target, "#{ex.message}; trying again")
            @pause.call(tried)
          rescue ex : Journal::Broken
            raise ex
          rescue ex
            # A bug in a step must also lead to an undo, not to a saga that stops half way.
            message = ex.is_a?(Flint::Error) ? ex.message.to_s : "#{ex.class}: #{ex.message}"
            @journal.append(failed, step.id, target, @clean.call(message))
            return
          end
        end
      end
    end
  end
end
