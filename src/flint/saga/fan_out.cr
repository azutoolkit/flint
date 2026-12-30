module Flint
  # Runs a block for each item in fibers, at most `limit` at once, and waits for all of them. The first exception is
  # raised once every fiber has ended, so none is left working behind the caller's back.
  module FanOut
    def self.each(items : Array(T), limit : Int32, &block : T -> Nil) : Nil forall T
      return items.each { |item| block.call(item) } if items.size < 2
      queue = Channel(T).new(items.size)
      items.each { |item| queue.send(item) }
      queue.close
      ended = Channel(Exception?).new(items.size)
      workers = Math.min(limit, items.size)
      workers.times do
        spawn do
          failure = nil
          while item = queue.receive?
            begin
              block.call(item)
            rescue ex
              failure = ex
              break
            end
          end
          ended.send(failure)
        end
      end
      failures = Array.new(workers) { ended.receive }.compact
      raise failures.first unless failures.empty?
    end

    # The answers of the block, in the order of the items.
    def self.map(items : Array(T), limit : Int32, &block : T -> U) : Array(U) forall T, U
      answers = {} of Int32 => U
      each(items.each_with_index.to_a, limit) { |(item, index)| answers[index] = block.call(item); nil }
      Array.new(items.size) { |index| answers[index] }
    end
  end
end
