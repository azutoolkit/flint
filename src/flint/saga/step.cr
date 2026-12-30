require "../error"

module Flint
  module Saga
    # The target could not be reached, so nobody knows whether the step happened.
    class Unreachable < Flint::Error
    end

    # One step of a saga, done once on each of its targets: a host, or `LOCAL` for the machine Flint runs on.
    #
    # `run`, `done?` and `undo` must be safe to repeat. A crash can come between an effect and its record, so `run` can
    # meet its own finished work, and `undo` can be asked to undo what never happened.
    abstract class Step
      LOCAL = "local"

      # Where a step's output lines go.
      alias Log = String -> Nil

      getter id : String
      getter targets : Array(String)

      def initialize(@id : String, @targets : Array(String))
      end

      # Raises `Unreachable`, or any other `Flint::Error` when it failed.
      abstract def run(target : String, log : Log) : Nil

      # Whether the effect is in place: asked after a crash, about a step that was started and has no result.
      def done?(target : String) : Bool
        false
      end

      def undo(target : String, log : Log) : Nil
      end

      # What a plan says about it.
      abstract def effect : String

      # What a plan says about undoing it; nil when there is nothing to undo.
      def undo_effect : String?
      end

      # Runs after the commit: never undone, only tried again.
      def tidying? : Bool
        false
      end

      # Whether to turn back when a target cannot be reached. By default the saga stops there and can be resumed;
      # a step that changes what the public sees must not stay half done.
      def turn_back_when_unreachable? : Bool
        false
      end

      # Undone only when everything else was: the lock.
      def undone_last? : Bool
        false
      end

      # How often one target is tried when it cannot be reached.
      def attempts : Int32
        3
      end
    end

    # Waits for a person.
    class Gate < Step
      def initialize(id : String, @effect : String)
        super(id, [] of String)
      end

      def run(target : String, log : Log) : Nil
      end

      def effect : String
        @effect
      end
    end
  end
end
