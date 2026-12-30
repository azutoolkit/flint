require "./snapshot"

module Flint
  module Monitor
    # Counts what happens and how long it takes, over the last minute, in a fixed amount of memory. Durations are kept in
    # steps of a fifth, so a percentile is at most that much too high.
    class Meter
      SLOT  =   5
      SLOTS =  12
      STEPS =  80
      BASE  = 1.2
      # The first step, in milliseconds; the last is over half an hour.
      FIRST = 0.05

      class Slot
        property at = 0_i64
        property count = 0
        property errors = 0
        getter steps = StaticArray(UInt32, STEPS).new(0_u32)

        def clear(@at : Int64) : Nil
          @count = @errors = 0
          @steps = StaticArray(UInt32, STEPS).new(0_u32)
        end

        def add(step : Int32, failed : Bool) : Nil
          @count += 1
          @errors += 1 if failed
          @steps[step] += 1
        end
      end

      getter total = 0_i64
      getter errors = 0_i64

      def initialize(@started : Int64 = Time.utc.to_unix)
        @slots = Array(Slot).new(SLOTS) { Slot.new }
      end

      def add(duration_ms : Float64, failed : Bool = false, now : Int64 = Time.utc.to_unix) : Nil
        @total += 1
        @errors += 1 if failed
        at = now // SLOT
        slot = @slots[at % SLOTS]
        slot.clear(at) unless slot.at == at
        slot.add(Meter.step(duration_ms), failed)
      end

      def self.step(duration_ms : Float64) : Int32
        return 0 unless duration_ms > FIRST
        Math.log(duration_ms / FIRST, BASE).ceil.clamp(0, STEPS - 1).to_i
      end

      def rate(now : Int64 = Time.utc.to_unix) : Snapshot::Rate
        slots = @slots.select { |slot| slot.count > 0 && slot.at > now // SLOT - SLOTS }
        count, failed = slots.sum(&.count), slots.sum(&.errors)
        # A process that just started has not seen a whole minute.
        seconds = (now - @started).clamp(1, SLOT * SLOTS).to_f
        Snapshot::Rate.new(@total, @errors, (count / seconds).round(2), (failed / seconds).round(2),
          percentile(slots, count, 0.5), percentile(slots, count, 0.95), percentile(slots, count, 0.99))
      end

      private def percentile(slots : Array(Slot), count : Int32, share : Float64) : Float64?
        return if count == 0
        wanted, seen = (count * share).ceil, 0_i64
        STEPS.times do |step|
          seen += slots.sum(&.steps.[step].to_i64)
          return (FIRST * BASE ** step).round(2) if seen >= wanted
        end
      end
    end
  end
end
