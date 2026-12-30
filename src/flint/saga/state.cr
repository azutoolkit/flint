require "./event"

module Flint
  module Saga
    # What a journal says: the fold of its events. Nothing here is stored.
    class State
      enum Progress
        Pending
        Started
        Done
        Failed
        Unreachable
        Undoing
        Undone
        UndoFailed
      end

      getter gate : String? = nil
      getter? committed = false
      # Why the saga turned round, once it did.
      getter reason : String? = nil
      getter closed : Status? = nil
      @progress = {} of {String, String} => Progress
      @gates = Set(String).new
      @errors = {} of {String, String} => String

      def initialize(events : Enumerable(Event) = [] of Event)
        events.each { |event| apply(event) }
      end

      def progress(step : String, target : String) : Progress
        @progress.fetch({step, target}, Progress::Pending)
      end

      def error(step : String, target : String) : String?
        @errors[{step, target}]?
      end

      # Every step and target with an error, in the order they happened.
      def errors : Hash({String, String}, String)
        @errors
      end

      def gate_passed?(step : String) : Bool
        @gates.includes?(step)
      end

      def turned_back? : Bool
        !reason.nil?
      end

      def apply(event : Event) : Nil
        case event.kind
        in .gate_reached? then @gate = event.step
        in .gate_passed?
          @gates << event.step
          @gate = nil
        in .committed?   then @committed = true
        in .turned_back? then @reason, @gate = event.detail, nil
        in .closed?      then @closed = Status.parse(event.detail)
        in .started?, .done?, .failed?, .unreachable?, .undo_started?, .undone?, .undo_failed?
          apply_progress(event)
        end
      end

      private def apply_progress(event : Event) : Nil
        key = {event.step, event.target}
        @progress[key] = case event.kind
                         when .started?      then Progress::Started
                         when .done?         then Progress::Done
                         when .failed?       then Progress::Failed
                         when .unreachable?  then Progress::Unreachable
                         when .undo_started? then Progress::Undoing
                         when .undone?       then Progress::Undone
                         else                     Progress::UndoFailed
                         end
        case event.kind
        when .failed?, .unreachable?, .undo_failed? then @errors[key] = event.detail
        when .done?                                 then @errors.delete(key)
        end
      end
    end
  end
end
