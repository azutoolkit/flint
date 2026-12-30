require "json"

module Flint
  module Saga
    # One line of a saga's journal. The journal is only added to; everything known about a saga is read back from it.
    struct Event
      include JSON::Serializable

      enum Kind
        # A step on one target. `Started` is written before the effect and `Done` after it, so a step that is started
        # and not done may or may not have happened.
        Started
        Done
        Failed
        # The target could not be reached. The step is tried again when the saga is resumed.
        Unreachable
        GateReached
        GatePassed
        # From here on nothing is undone: what is left is tidying up.
        Committed
        # The saga turned round: `detail` says why. What happened so far is undone, newest first.
        TurnedBack
        UndoStarted
        Undone
        UndoFailed
        # Nothing is left to do. `detail` is the final `Status`.
        Closed
      end

      # Position in the journal, from 1.
      getter number : Int32
      getter kind : Kind
      getter step : String
      getter target : String
      getter detail : String
      @[JSON::Field(converter: Time::EpochMillisConverter)]
      getter at : Time

      def initialize(@number : Int32, @kind : Kind, @step : String = "", @target : String = "", @detail : String = "",
                     @at : Time = Time.utc)
        @at = Time.unix_ms(@at.to_unix_ms)
      end
    end

    enum Status
      Running
      # At a gate: `flint promote` or `flint abort` goes on.
      Waiting
      # A target could not be reached before anything needed undoing. `--resume` goes on from there.
      Interrupted
      # Undone: the hosts are as they were.
      Undone
      # Something could not be undone. A person has to look; `--resume` tries the rest again.
      UndoIncomplete
      # The new release serves, but tidying up is not finished. `--resume` finishes it.
      Unfinished
      Completed

      # Nothing will change any more.
      def closed? : Bool
        completed? || undone?
      end
    end
  end
end
