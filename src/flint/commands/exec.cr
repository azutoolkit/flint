require "./containers"

module Flint::Commands
  # `flint exec`. The class is not called Exec: `Flint::Exec` runs programs here.
  class ExecInContainer < ContainerCommand
    @role : String?
    # Whether a person is there, on both ends. Replaced in specs.
    property terminal : Proc(Bool) = -> { STDIN.tty? && STDOUT.tty? }

    class Ended < Flint::Error
      getter result : Result
      getter found : Found

      def initialize(@found : Found, @result : Result, program : String)
        super("#{program} ended with exit code #{result.status}")
      end
    end

    def name : String
      "exec"
    end

    def summary : String
      "Run a program in a container that is running"
    end

    def arguments : String
      "-- PROGRAM [ARGUMENTS]"
    end

    def arity : Range(Int32, Int32)
      1..Int32::MAX
    end

    def notes : String
      <<-TEXT
        It runs in the first container of the proxied role; pick another with --role and --host. On a terminal it is
        interactive: `flint exec -- sh`. The program has the app's environment, secrets included.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--role ROLE", "In a container of this role") { |name| @role = name }
    end

    def work : Nil
      role = @role || config.proxy.try(&.role) || config.roles.first_key
      found = containers(role).find { |one| one.container.state == "running" } || raise none(role)
      return answer(found) if json?
      tty = terminal.call
      status = transport.attach(found.host, Command.new(["docker", "exec", tty ? "-it" : "-i", found.container.name] + positional), tty)
      raise Ended.new(found, Result.new(status, "", ""), positional.first) unless status == 0
    end

    private def answer(found : Found) : Nil
      result = transport.run(found.host, Command.new(["docker", "exec", found.container.name] + positional, timeout: 1.hour))
      raise Ended.new(found, result, positional.first) unless result.success?
      stdout.puts document(found, result, true).to_json
    end

    private def document(found : Found, result : Result, ok : Bool)
      {ok: ok, command: name, host: found.host, container: found.container.name, exit_code: result.status, stdout: result.stdout.scrub, stderr: result.stderr.scrub}
    end

    protected def failure(error : Flint::Error)
      error.is_a?(Ended) ? document(error.found, error.result, false) : super
    end
  end
end
