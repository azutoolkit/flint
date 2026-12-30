require "file_utils"
require "../config/config"
require "./command"
require "./exec"
require "../saga/step"

module Flint
  # How commands reach a host.
  abstract class Transport
    # The command ran and answered with an exit code other than 0.
    class Failed < Flint::Error
      getter result : Result

      def initialize(@result : Result, message : String? = nil)
        super(message || result.problem)
      end
    end

    # Runs the command. Raises `Saga::Unreachable` when nobody can tell whether it ran.
    abstract def run(host : String, command : Command, log : (String -> Nil)? = nil) : Result

    # Like `run`, for a command that must succeed; answers its stdout.
    def run!(host : String, command : Command, log : (String -> Nil)? = nil) : String
      result = run(host, command, log)
      raise Failed.new(result) unless result.success?
      result.stdout
    end

    # Runs a command that goes on until its stdin ends, which is when Flint does, and hands over each line it prints.
    # `Unreachable` when the connection breaks.
    abstract def follow(host : String, command : Command, &block : String -> Nil) : Nil

    # Runs the command on this terminal, or on Flint's own stdin and stdout, and answers its exit code.
    abstract def attach(host : String, command : Command, tty : Bool) : Int32

    # The environment in which this machine's `docker` works with the host's Docker.
    abstract def docker(host : String) : Hash(String, String?)

    # Logs out of the host; the next command logs in again.
    def disconnect(host : String) : Nil
    end

    def close : Nil
    end
  end

  # OpenSSH, so `~/.ssh/config`, agents, jump hosts and hardware keys work as they do in a terminal. One connection per
  # host is kept and shared by every command.
  class SSHTransport < Transport
    HARDENED = %w[BatchMode=yes StrictHostKeyChecking=yes ForwardAgent=no ForwardX11=no PermitLocalCommand=no
      RemoteCommand=none RequestTTY=no ConnectTimeout=10 ServerAliveInterval=5 ServerAliveCountMax=3 LogLevel=ERROR
      ControlMaster=auto ControlPersist=60]

    @sockets : String
    @used = Set(String).new
    @tunnels = {} of String => Process
    @tunneling = Mutex.new

    def initialize(@config : Config::SSH, @program : String = "ssh")
      # A socket's path may have about 100 characters, so it does not go under the project or a long TMPDIR.
      @sockets = "/tmp/flint-#{Random::Secure.hex(6)}"
      Dir.mkdir(@sockets, 0o700)
    end

    def arguments(host : String) : Array(String)
      args = [@program]
      @config.config.try { |path| args << "-F" << path }
      HARDENED.each { |option| args << "-o" << option }
      args << "-o" << "ControlPath=#{@sockets}/%C"
      @config.identity.try { |path| args << "-i" << path }
      @config.port.try { |port| args << "-p" << port.to_s }
      args << "-l" << @config.user << "--" << host
    end

    def run(host : String, command : Command, log : (String -> Nil)? = nil) : Result
      @used << host
      argv = arguments(host) << command.to_shell
      image = command.image
      argv = ["sh", "-c", SEND_IMAGE, "flint", image.name] + argv if image
      result = Exec.run(argv, command.input, log, command.timeout, image.try(&.env))
      # 255 is ssh's own failure: the connection, not the command.
      raise Saga::Unreachable.new("#{host}: #{explain(result)}") if result.status == 255
      result
    rescue Exec::TimedOut
      raise Saga::Unreachable.new("#{host}: no answer in #{command.timeout.total_seconds.to_i}s")
    rescue File::NotFoundError
      raise Error.new("The program ssh is not installed on this machine")
    end

    # The exit code is ssh's. When the save breaks off, the host gets an incomplete archive and refuses it.
    SEND_IMAGE = <<-'SH'
      image=$1; shift
      docker save "$image" | if command -v zstd >/dev/null; then zstd -q -T0; else gzip -1; fi | "$@"
      SH

    # Docker's socket on the host, as a socket of this machine, for as long as this transport is open.
    def docker(host : String) : Hash(String, String?)
      socket = "#{@sockets}/docker-#{host.hash.to_s(36)}"
      @tunneling.synchronize { open_tunnel(host, socket) unless @tunnels[host]?.try { |tunnel| !tunnel.terminated? } }
      # `docker build` would use the builder that was chosen for this machine.
      {"DOCKER_HOST" => "unix://#{socket}", "BUILDX_BUILDER" => "default", "DOCKER_TLS_VERIFY" => nil} of String => String?
    end

    private def open_tunnel(host : String, socket : String) : Nil
      File.delete?(socket)
      problem = IO::Memory.new
      own = %w[-S none -N -o ExitOnForwardFailure=yes -L] << "#{socket}:/var/run/docker.sock"
      argv = arguments(host)
      tunnel = @tunnels[host] = Process.new(argv.first, own + argv.skip(1), error: problem)
      200.times do
        return if File.exists?(socket)
        break if tunnel.terminated?
        sleep 100.milliseconds
      end
      raise Saga::Unreachable.new("#{host}: #{explain(Result.new(255, "", problem.to_s))}")
    end

    def follow(host : String, command : Command, &block : String -> Nil) : Nil
      @used << host
      Process.run(arguments(host).first, arguments(host).skip(1) << command.to_shell, error: Process::Redirect::Inherit) do |process|
        process.output.each_line { |line| block.call(line.scrub) }
      end
      raise Saga::Unreachable.new("#{host}: the connection broke") if $?.exit_code? == 255
    end

    def attach(host : String, command : Command, tty : Bool) : Int32
      # Not over the shared connection: the first use of a value wins in ssh, and a terminal should end with its program.
      argv = arguments(host).insert(1, "-o").insert(2, tty ? "RequestTTY=force" : "RequestTTY=no").insert(3, "-S").insert(4, "none")
      status = Process.run(argv.first, argv.skip(1) << command.to_shell, input: Process::Redirect::Inherit, output: Process::Redirect::Inherit,
        error: Process::Redirect::Inherit)
      raise Saga::Unreachable.new("#{host}: the connection failed or broke") if status.exit_code? == 255
      status.exit_code? || 128 + (status.exit_signal?.try(&.value) || 0)
    end

    private def explain(result : Result) : String
      problem = result.problem
      case problem
      when .includes?("Host key verification failed"), .includes?("host key is known")
        "its host key is not known. Connect once with `ssh #{@config.user}@…`, compare the fingerprint, and try again"
      when .includes?("Permission denied")
        "#{@config.user} may not log in (#{problem.lines.last.strip}). Is the key loaded in the agent?"
      else
        problem
      end
    end

    def disconnect(host : String) : Nil
      Exec.run(arguments(host).insert(1, "-O").insert(2, "exit"), timeout: 5.seconds) rescue nil
    end

    def close : Nil
      @tunnels.each_value { |tunnel| tunnel.terminate rescue nil }
      @tunnels.clear
      @used.each { |host| disconnect(host) }
      @used.clear
      FileUtils.rm_rf(@sockets)
    end
  end
end
