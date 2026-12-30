require "./state"

module Flint
  module Saga
    # The journal of one saga, open for writing. An event is stored before anyone hears of it, and a store that fails
    # stops the saga at once: going on without a record is how a resume does the wrong thing.
    class Journal
      class Broken < Exception
      end

      getter events : Array(Event)
      getter state : State
      @lock = Mutex.new
      @listeners = [] of Event -> Nil

      def initialize(@events : Array(Event) = [] of Event, &@store : Event -> Nil)
        @state = State.new(@events)
      end

      def on_event(&block : Event -> Nil) : Nil
        @listeners << block
      end

      # Nothing is written from now on, so the engine stops at its next move. The saga can be resumed.
      def stop(reason : String) : Nil
        @stopped = reason
      end

      @stopped : String? = nil

      def append(kind : Event::Kind, step : String = "", target : String = "", detail : String = "") : Event
        event = @lock.synchronize do
          @stopped.try { |reason| raise Broken.new(reason) }
          fresh = Event.new(@events.size + 1, kind, step, target, detail)
          begin
            @store.call(fresh)
          rescue ex : Broken
            raise ex
          rescue ex
            raise Broken.new("The journal cannot be written: #{ex.message}", ex)
          end
          @events << fresh
          @state.apply(fresh)
          fresh
        end
        @listeners.each(&.call(event))
        event
      end
    end
  end
end
