require "./host_command"
require "../monitor/reading"

module Flint::Commands
  class MonitorCommand < HostCommand
    INTERVAL = 3.seconds
    # From here on a disk is worth a word: a full one stops the database.
    FULL = 90

    alias Answer = Monitor::Reading | String

    @once = false
    # Replaced in specs.
    property terminal : Proc(Bool) = -> { STDOUT.tty? && ENV["TERM"]? != "dumb" }

    def name : String
      "monitor"
    end

    def summary : String
      "Watch the servers and the app: load, memory, requests, queries and jobs"
    end

    def notes : String
      "Requests, queries and jobs need `require \"flint/monitor\"` in the app. Reads only, over SSH. On a terminal it goes on until Ctrl-C."
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--once", "Show it once and end; always so with --json and without a terminal") { @once = true }
    end

    def work : Nil
      return stdout.puts(document(read)) if json?
      return show(read, stdout) if @once || !terminal.call
      {Signal::INT, Signal::TERM, Signal::HUP}.each(&.trap { transport.close; exit 130 })
      loop do
        screen = String.build { |text| show(read, text) }
        # Over the old lines, each cleared to its end, so nothing flickers.
        stdout << "\e[H" << screen.gsub("\n", "\e[K\n") << "\e[J"
        stdout.flush
        sleep INTERVAL
      end
    end

    private def read : Array(Answer)
      hosts = (config.all_hosts + config.accessories.values.map(&.host)).uniq
      FanOut.map(hosts, config.deploy.parallel) { |host| ask(host).as(Answer) }
    end

    private def ask(host : String) : Answer
      Monitor::Reading.ask(transport, host, config.service)
    rescue ex : Saga::Unreachable | Transport::Failed
      "#{host}: #{ex.message}"
    end

    private def document(answers : Array(Answer)) : String
      readings = answers.select(Monitor::Reading)
      {ok: readings.size == answers.size, service: config.service, hosts: readings, unreachable: answers.select(String)}.to_json
    end

    # --- for people

    private def show(answers : Array(Answer), io : IO) : Nil
      io.puts "#{config.service}  #{Time.utc.to_s("%H:%M:%S")} UTC, over the last minute"
      answers.each { |answer| host(answer, io) }
      apps = answers.select(Monitor::Reading).flat_map(&.containers.compact_map(&.app))
      routes(apps, io)
      queues(apps, io)
      return if apps.present?
      io.puts
      io.puts %(No container says what the app does: `require "flint/monitor"` in it, and deploy)
    end

    private def host(answer : Answer, io : IO) : Nil
      io.puts
      return io.puts("Not answering: #{answer}") if answer.is_a?(String)
      used = answer.memory_bytes - answer.memory_available_bytes
      io << answer.host << "  load " << answer.load << " on " << answer.cpus << " CPUs, memory " << size(used) << " of " << size(answer.memory_bytes)
      io << ", disk " << answer.disk_percent << "% full"
      io << "  <- THE DISK IS NEARLY FULL" if answer.disk_percent >= FULL
      io.puts
      rows = answer.containers.map { |container| row(container) }
      io.puts "  nothing of #{config.service} runs here" if rows.empty?
      table(rows, io) unless rows.empty?
    end

    private def row(container : Monitor::Reading::Container) : Array(String)
      app = container.app
      memory = "#{size(container.memory_bytes)}#{app.try { |found| " (heap #{size(found.heap_bytes)})" }}"
      [container.role, container.release || "", "#{container.cpu_percent}% CPU", memory, app.try(&.requests).try { |rate| "#{rate(rate)} req" } || "",
       app.try(&.database).try { |found| database(found) } || ""]
    end

    private def database(found : Monitor::Snapshot::Database) : String
      pool = found.connections_max.try { |max| ", #{found.connections} of #{max} connections" }
      "#{rate(found.rate)} SQL#{pool}"
    end

    # `12.5/s p50 3 ms p95 18 ms 0.2/s FAILED`
    private def rate(rate : Monitor::Snapshot::Rate) : String
      text = "#{rate.per_second}/s"
      rate.p50_ms.try { |ms| text += " p50 #{time(ms)}" }
      rate.p95_ms.try { |ms| text += " p95 #{time(ms)}" }
      rate.failed_per_second > 0 ? "#{text} #{rate.failed_per_second}/s FAILED" : text
    end

    private def routes(apps : Array(Monitor::Snapshot), io : IO) : Nil
      routes = apps.flat_map(&.routes).sort_by! { |route| -(route.rate.p95_ms || 0.0) }.uniq!(&.route).first(5)
      return if routes.empty?
      io.puts "\nSlowest routes"
      table(routes.map { |route| [route.route, rate(route.rate)] }, io)
    end

    private def queues(apps : Array(Monitor::Snapshot), io : IO) : Nil
      queues = apps.flat_map(&.queues)
      return if queues.empty?
      io.puts "\nJobs"
      table(queues.map { |queue| [queue.name, rate(queue.rate), "#{queue.rate.total} since the start, #{queue.rate.errors} failed"] }, io)
    end

    private def time(ms : Float64) : String
      return "#{(ms / 1000).round(1)} s" if ms >= 1000
      "#{ms < 10 ? ms.round(1) : ms.round.to_i} ms"
    end

    private def size(bytes : Int64) : String
      bytes >= 1024_i64 ** 3 ? "#{(bytes / 1024.0 ** 3).round(1)} GB" : "#{bytes // 1024 ** 2} MB"
    end
  end
end
