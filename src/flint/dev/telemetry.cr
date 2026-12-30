require "socket"
require "./program"

module Flint::Dev
  # Sends the deploys to `azu dev` once a second, as a stream of its own beside the app's snapshot. Nothing runs
  # without `AZU_TELEMETRY_SOCKET`, which `azu dev` sets.
  module Telemetry
    INTERVAL = 1.second
    # What `azu dev` reads in one line.
    MAXIMUM = 1_048_576

    @@started = false

    def self.start(path : String? = ENV["AZU_TELEMETRY_SOCKET"]?, program : Program = Program.instance) : Nil
      return if @@started || path.nil? || path.empty?
      @@started = true
      spawn(name: "flint-telemetry") do
        socket : UNIXSocket? = nil
        loop do
          sleep INTERVAL
          socket = send(socket, path, program)
        end
      end
    end

    # Answers the socket to go on with; nil when `azu dev` went away.
    def self.send(socket : UNIXSocket?, path : String, program : Program) : UNIXSocket?
      line = snapshot(program)
      return socket unless line && line.bytesize < MAXIMUM
      socket ||= UNIXSocket.new(path).tap(&.write_timeout=(250.milliseconds))
      socket.puts line
      socket.flush
      socket
    rescue IO::Error | Socket::Error
      socket.try(&.close) rescue nil
      nil
    end

    # nil when this directory has no deploys to show.
    def self.snapshot(program : Program) : String?
      %({"v":1,"stream":"deploy","deploy":#{program.history_json.strip}})
    rescue Program::Failed
      nil
    end
  end
end
