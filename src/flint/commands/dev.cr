require "./base"
require "../accessories/local"

module Flint::Commands
  class DevCommand < Base
    @stop = false
    # Replaced in specs.
    property transport : Transport = LocalTransport.new
    property exec : Proc(Array(String), Hash(String, String), Nil) = ->(argv : Array(String), env : Hash(String, String)) do
      Process.exec(argv.first, argv.skip(1), env: env)
      nil
    end

    def name : String
      "dev"
    end

    def summary : String
      "Start the databases of deploy.yml on this machine, for development"
    end

    def arguments : String
      "[-- PROGRAM [ARGUMENTS]]"
    end

    def arity : Range(Int32, Int32)
      0..Int32::MAX
    end

    def notes : String
      <<-TEXT
        The same versions and settings as on the server, with data of their own. Prints how the app reaches them, as
        NAME=value lines, or runs a program with that environment: `flint dev -- azu dev`. They run on until `--stop`,
        which keeps the data. Nothing outside this machine is asked or changed.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      config_option(parser)
      parser.on("--stop", "Stop them") { @stop = true }
    end

    def execute : Nil
      raise UsageError.new("--json prints one document and runs no program") if json? && !positional.empty?
      raise UsageError.new("--stop runs no program") if @stop && !positional.empty?
      local = LocalAccessories.new(config, transport)
      @stop ? stop(local) : start(local)
    end

    private def stop(local : LocalAccessories) : Nil
      stopped = local.stop
      return stdout.puts({ok: true, stopped: stopped}.to_json) if json?
      stdout.puts stopped.empty? ? "Nothing was running" : "Stopped #{stopped.join(", ")}. The data stays"
    end

    private def start(local : LocalAccessories) : Nil
      stderr.puts "#{@config_path} has no accessory that runs as a server" if local.names.empty?
      running = local.start
      return stdout.puts({ok: true, accessories: running, env: running.to_h { |one| {one.variable, one.url} }}.to_json) if json?
      running.each { |one| stderr.puts "#{one.name} #{one.started ? "started" : "runs already"}" }
      return running.each { |one| stdout.puts "#{one.variable}=#{one.url}" } if positional.empty?
      begin
        exec.call(positional, running.to_h { |one| {one.variable, one.url} })
      rescue File::Error
        raise Error.new("#{positional.first} cannot be started: is it installed?")
      end
    end
  end
end
