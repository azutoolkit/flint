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
      result = Exec.run(arguments(host) << command.to_shell, command.input, log, command.timeout)
      # 255 is ssh's own failure: the connection, not the command.
      raise Saga::Unreachable.new("#{host}: #{explain(result)}") if result.status == 255
      result
    rescue Exec::TimedOut
      raise Saga::Unreachable.new("#{host}: no answer in #{command.timeout.total_seconds.to_i}s")
    rescue File::NotFoundError
      raise Error.new("The program ssh is not installed on this machine")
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
      @used.each { |host| disconnect(host) }
      @used.clear
      FileUtils.rm_rf(@sockets)
    end
  end
end
