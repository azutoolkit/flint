require "file_utils"
require "./host_step"

module Flint
  # A step in the Docker that builds: this machine's, or the one of `builder.host`.
  abstract class BuilderStep < Saga::Step
    def initialize(@context : Context, id : String)
      super(id, [LOCAL])
    end

    private def docker(argv : Array(String), log : Log? = nil, input : String? = nil, timeout : Time::Span = 1.hour,
                       login : String? = nil) : Result
      env = @context.docker
      env = env.merge({"DOCKER_CONFIG" => login}) if login
      Exec.run(["docker"] + argv, input, log, timeout, env)
    rescue File::NotFoundError
      raise Error.new("The program docker is not installed on this machine")
    end

    private def place : String
      @context.config.builder.host.try { |host| " on #{host}" } || ""
    end
  end

  class BuildImage < BuilderStep
    def run(target : String, log : Log) : Nil
      plan, config = @context.plan, @context.config
      argv = ["build", "--platform", plan.platform, "--tag", plan.image, "--file", File.expand_path(config.builder.dockerfile, @context.dir),
              "--label", "#{Names::LABEL_SERVICE}=#{config.service}", "--label", "#{Names::LABEL_VERSION}=#{plan.version}"]
      config.builder.args.each { |name, value| argv << "--build-arg" << "#{name}=#{value}" }
      argv << File.expand_path(config.builder.context, @context.dir)
      result = docker(argv, log, timeout: 2.hours)
      raise Error.new("The build failed:\n#{result.problem}") unless result.success?
      check_volumes
    end

    # Docker gives a VOLUME without a name a new, empty one for each container: what the app wrote there would be gone
    # with the next release.
    private def check_volumes : Nil
      config = @context.config
      answer = docker(["image", "inspect", "--format", "{{json .Config.Volumes}}", @context.plan.image])
      kept = JSON.parse(answer.success? ? answer.stdout : "null").as_h?.try(&.keys) || [] of String
      lost = kept.map(&.rchop('/')).reject { |path| config.volumes.any? { |volume| volume.split(':')[1].rchop('/') == path } }
      return if lost.empty?
      raise Error.new("The image keeps data in #{lost.join(", ")} (VOLUME), and each release would start with none of it. Name a volume in deploy.yml:\nvolumes: [#{lost.map { |path| "#{config.service}-#{File.basename(path)}:#{path}" }.join(", ")}]")
    end

    def effect : String
      "build #{@context.plan.image} for #{@context.plan.platform}#{place}"
    end
  end

  class PushImage < BuilderStep
    def run(target : String, log : Log) : Nil
      registry = @context.config.registry
      password = registry.password.try { |name| @context.secrets[name.secret] }
      return push(log) unless password
      # A login of its own, so the password does not end up in the person's docker configuration.
      login = File.tempname("flint-docker")
      Dir.mkdir(login, 0o700)
      begin
        result = docker(["login", "--username", registry.username.to_s, "--password-stdin", registry.server].compact, input: password.reveal, login: login)
        raise Error.new("The registry refused the login: #{result.problem}") unless result.success?
        push(log, login)
      ensure
        FileUtils.rm_rf(login)
      end
    end

    private def push(log : Log, login : String? = nil) : Nil
      result = docker(["push", @context.plan.image], log, login: login)
      raise Error.new("The push failed: #{result.problem}") unless result.success?
    end

    def effect : String
      "push #{@context.plan.image}#{place}"
    end
  end

  # Without a registry: the image goes from the Docker that built it to a host, through this machine.
  class SendImage < HostStep
    PRESENT = %(docker image inspect "$1" >/dev/null 2>&1 && echo yes || true)

    LOAD = <<-'SH'
      docker load --quiet
      docker image inspect "$1" >/dev/null 2>&1 || { echo "$1 did not arrive whole" >&2; exit 1; }
      SH

    def run(target : String, log : Log) : Nil
      return log.call("it is there already") if done?(target)
      env = context.docker
      unless (Exec.run(["docker", "image", "inspect", plan.image], env: env).success? rescue false)
        raise Error.new("#{plan.image} is on the machine that built it (#{plan.by}), and only from there it can be sent. A builder.host or a registry can be reached from any machine")
      end
      command = Command.new(Command.script(LOAD, [plan.image]).argv, timeout: 2.hours, image: Command::Image.new(plan.image, env))
      context.transport.run!(target, command, log)
    end

    def done?(target : String) : Bool
      script(target, PRESENT, [plan.image]).strip == "yes"
    end

    def effect : String
      "send #{plan.image} over SSH, unless it is there"
    end
  end

  # Takes older releases out of the Docker that builds. The hosts keep theirs, to roll back to.
  class CleanBuilder < BuilderStep
    # Another deploy may be about to send one of the newest.
    KEEP = 3

    def run(target : String, log : Log) : Nil
      config = @context.config
      # A host of the service keeps what `Prune` keeps.
      return if config.builder.host.try { |host| config.hosts.includes?(host) }
      list = docker(["image", "ls", config.image, "--filter", "label=#{Names::LABEL_SERVICE}=#{config.service}", "--format", "{{.Tag}}"], timeout: 1.minute)
      return unless list.success?
      list.stdout.lines.select(&.matches?(Plan::ID)).sort!.reverse!.skip(KEEP).each do |release|
        docker(["image", "rm", "#{config.image}:#{release}"], timeout: 1.minute)
      end
    rescue ex : Error
      # A promotion may come from a machine without Docker. The next deploy cleans up.
      log.call("skipped: #{ex.message}")
    end

    def tidying? : Bool
      true
    end

    def effect : String
      "keep the newest #{KEEP} images where they are built#{place}, remove the rest"
    end
  end

  class PullImage < HostStep
    PULL = <<-'SH'
      if [ -z "$2" ]; then exec docker pull --quiet "$1"; fi
      login=$(mktemp -d); trap 'rm -rf "$login"' EXIT
      docker --config "$login" login --username "$2" --password-stdin ${3:+"$3"} >/dev/null 2>"$login/problem" || { cat "$login/problem" >&2; exit 1; }
      docker --config "$login" pull --quiet "$1"
      SH

    def run(target : String, log : Log) : Nil
      registry = config.registry
      password = registry.password.try { |name| context.secrets[name.secret].reveal }
      script(target, PULL, [plan.image, registry.username.to_s, registry.server.to_s], password || "", 30.minutes, log)
    end

    def effect : String
      "pull #{plan.image}"
    end
  end
end
