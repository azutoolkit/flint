require "azu"
require "./monitor/meter"

# Opt-in, for an Azu app: `require "flint/monitor"` after `require "azu"` lets `flint monitor` show the app's requests,
# queries, jobs and memory. It opens no port and starts only in a container that Flint made.
module Flint::Monitor
  # Listens to what Azu reports anyway, and writes a `Snapshot` every two seconds.
  class Recorder
    INTERVAL = 2.seconds
    # Routes and queues are named in the app's source, so there are not many. This is for an app that makes them up.
    NAMES = 500

    @database : Meter?
    @requests : Meter?
    @mine = false

    def initialize(@file : String = Snapshot::FILE)
      @started = Time.utc
      @mutex = Mutex.new
      @routes = {} of String => Meter
      @queues = {} of String => Meter
      @slow = 0_i64
    end

    def listen : Nil
      Azu::Instrumentation.on_response { |event| request(event.method, event.route_pattern, event.status, event.duration) }
      listen_to_queries
      Azu::Instrumentation.on_job { |job| job(job.queue, job.state, job.duration_ms) }
    end

    # Azu keeps statements in development only, so in production CQL itself is asked: how long, and whether it failed.
    # When everything is loaded, as the app may require CQL after this file.
    macro finished
      private def listen_to_queries : Nil
        {% if @top_level.has_constant?("CQL") && @top_level.constant("CQL").has_constant?("Telemetry") %}
          ::CQL::Telemetry.subscribe("flint.monitor") { |event| query(event.duration.total_milliseconds, !event.error.nil?) }
        {% else %}
          Azu::Instrumentation.on_query { |query| query(query.duration_ms, query.error?) }
        {% end %}
      end
    end

    def request(method : String, pattern : String?, status : Int32, duration : Time::Span) : Nil
      ms, failed = duration.total_milliseconds, status >= 500
      @mutex.synchronize do
        (@requests ||= Meter.new).add(ms, failed)
        meter(@routes, "#{method} #{pattern}").try(&.add(ms, failed)) if pattern
      end
    end

    def query(ms : Float64, failed : Bool) : Nil
      threshold = Azu::CONFIG.database.slow_query_ms
      @mutex.synchronize do
        (@database ||= Meter.new).add(ms, failed)
        @slow += 1 if threshold > 0 && ms >= threshold
      end
    end

    def job(queue : String, state : String, ms : Float64?) : Nil
      return unless state.in?("completed", "failed", "retrying", "dead")
      @mutex.synchronize { meter(@queues, queue).try(&.add(ms || 0.0, state != "completed")) }
    end

    private def meter(meters : Hash(String, Meter), name : String) : Meter?
      meters[name]? || (meters[name] = Meter.new if meters.size < NAMES)
    end

    def snapshot : Snapshot
      heap = GC.stats
      pool = Azu::QueryStore.instance.pool rescue nil
      @mutex.synchronize do
        routes = @routes.map { |name, meter| Snapshot::Route.new(name, meter.rate) }.select(&.rate.p95_ms)
        database = @database.try { |meter| Snapshot::Database.new(meter.rate, @slow, pool.try(&.active), pool.try(&.max)) }
        Snapshot.new(Time.utc.to_unix, @started.to_unix, resident, heap.heap_size.to_i64, heap.free_bytes.to_i64, @requests.try(&.rate),
          routes.sort_by! { |route| -(route.rate.p95_ms || 0.0) }.first(Snapshot::ROUTES), database,
          @queues.map { |name, meter| Snapshot::Queue.new(name, meter.rate) })
      end
    end

    private def resident : Int64?
      File.read("/proc/self/status")[/^VmRSS:\s+(\d+) kB/m, 1]?.try(&.to_i64.*(1024))
    rescue IO::Error
      nil
    end

    # A task that is run in the container (`flint exec`) is the app too, and must not write over the one that serves.
    private def mine? : Bool
      @mine ||= begin
        other = File.exists?(@file) ? Snapshot.parse?(File.read(@file)) : nil
        other.nil? || other.started_at > @started.to_unix
      end
    end

    # Through another name, so a reader never sees half of it.
    def write : Nil
      return unless mine?
      File.write("#{@file}.new", snapshot.to_json, perm: 0o600)
      File.rename("#{@file}.new", @file)
    end

    def start : Nil
      listen
      spawn(name: "flint-monitor") do
        loop do
          write
          sleep INTERVAL
        rescue ex
          # An app must not notice that nobody can watch it.
          Log.for("flint.monitor").warn(exception: ex) { "`flint monitor` cannot show this app: #{@file} cannot be written" }
          break
        end
      end
    end
  end

  Recorder.new.start if ENV["FLINT_RELEASE"]?
end
