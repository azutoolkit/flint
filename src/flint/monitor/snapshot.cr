require "json"

module Flint
  module Monitor
    # What an app says about itself, once every two seconds, in a file of its container that `flint monitor` reads.
    #
    # Numbers and names from the app's own source, by a list of what is allowed: no address that was asked for, no
    # parameter, no statement, no error message.
    struct Snapshot
      include JSON::Serializable

      # In memory, so nothing is written to a disk; also there when the container's file system is read-only.
      FILE = "/dev/shm/flint-monitor.json"
      # Older than this it says nothing about now.
      FRESH   = 15.seconds
      MAXIMUM = 65_536
      ROUTES  =     10

      # Over the last minute; `total` and `errors` since the process started.
      record Rate, total : Int64, errors : Int64, per_second : Float64, failed_per_second : Float64,
        p50_ms : Float64?, p95_ms : Float64?, p99_ms : Float64? do
        include JSON::Serializable
      end

      # `route` is the pattern in the source: `GET /orders/:id`.
      record Route, route : String, rate : Rate do
        include JSON::Serializable
      end

      # `slow`: over the app's `database.slow_query_ms`, since the process started.
      record Database, rate : Rate, slow : Int64, connections : Int32?, connections_max : Int32? do
        include JSON::Serializable
      end

      record Queue, name : String, rate : Rate do
        include JSON::Serializable
      end

      getter v : Int32 = 1
      getter captured_at : Int64
      getter started_at : Int64
      getter memory_bytes : Int64?
      # What the garbage collector holds, and how much of it is free.
      getter heap_bytes : Int64
      getter heap_free_bytes : Int64
      getter requests : Rate?
      # The slowest first.
      getter routes : Array(Route)
      getter database : Database?
      getter queues : Array(Queue)

      def initialize(@captured_at, @started_at, @memory_bytes, @heap_bytes, @heap_free_bytes, @requests, @routes, @database, @queues)
      end

      # nil when it is not one, or an old one. The text comes from a container: a name that could play with a terminal is
      # left out.
      def self.parse?(text : String, now : Time = Time.utc) : Snapshot?
        return if text.bytesize > MAXIMUM
        found = from_json(text)
        return unless found.v == 1 && (now.to_unix - found.captured_at).abs <= FRESH.total_seconds
        found.clean
      rescue JSON::ParseException | JSON::SerializableError
        nil
      end

      protected def clean : Snapshot
        copy = self
        copy.routes = routes.select(&.route.matches?(/\A[!-~]{1,10} [!-~]{1,200}\z/)).first(ROUTES)
        copy.queues = queues.select(&.name.matches?(/\A[!-~]{1,100}\z/)).first(100)
        copy
      end

      protected setter routes, queues
    end
  end
end
