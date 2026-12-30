require "file_utils"
require "./host_step"

module Flint
  # Builds the image here and pushes it to the registry.
  class BuildImage < Saga::Step
    def initialize(@context : Context, id : String)
      super(id, [LOCAL])
    end

    def run(target : String, log : Log) : Nil
      plan, config = @context.plan, @context.config
      argv = ["docker", "build", "--platform", plan.platform, "--tag", plan.image, "--file", File.expand_path(config.builder.dockerfile, @context.dir),
              "--label", "#{Names::LABEL_SERVICE}=#{config.service}", "--label", "#{Names::LABEL_VERSION}=#{plan.version}"]
      config.builder.args.each { |name, value| argv << "--build-arg" << "#{name}=#{value}" }
      argv << File.expand_path(config.builder.context, @context.dir)
      execute(argv, "The build failed", log)
      check_volumes
    end

    # Docker gives a VOLUME without a name a new, empty one for each container: what the app wrote there would be gone
    # with the next release.
    private def check_volumes : Nil
      config = @context.config
      answer = Exec.run(["docker", "image", "inspect", "--format", "{{json .Config.Volumes}}", @context.plan.image])
      kept = JSON.parse(answer.success? ? answer.stdout : "null").as_h?.try(&.keys) || [] of String
      lost = kept.map(&.rchop('/')).reject { |path| config.volumes.any? { |volume| volume.split(':')[1].rchop('/') == path } }
      return if lost.empty?
      raise Error.new("The image keeps data in #{lost.join(", ")} (VOLUME), and each release would start with none of it. Name a volume in deploy.yml:\nvolumes: [#{lost.map { |path| "#{config.service}-#{File.basename(path)}:#{path}" }.join(", ")}]")
    end

    def effect : String
      "build #{@context.plan.image} for #{@context.plan.platform}"
    end

    private def execute(argv : Array(String), failure : String, log : Log, env : Process::Env = nil) : Nil
      result = Exec.run(argv, log: log, timeout: 2.hours, env: env)
      raise Error.new("#{failure}:\n#{result.problem}") unless result.success?
    rescue File::NotFoundError
      raise Error.new("The program docker is not installed on this machine")
    end
  end

  class PushImage < Saga::Step
    def initialize(@context : Context, id : String)
      super(id, [LOCAL])
    end

    def run(target : String, log : Log) : Nil
      registry = @context.config.registry
      password = registry.password.try { |name| @context.secrets[name.secret] }
      return push(nil, log) unless password
      # A login of its own, so the password does not end up in the person's docker configuration.
      login = File.tempname("flint-docker")
      Dir.mkdir(login, 0o700)
      begin
        argv = ["docker", "login", "--username", registry.username.to_s, "--password-stdin"]
        registry.server.try { |server| argv << server }
        result = Exec.run(argv, password.reveal, env: {"DOCKER_CONFIG" => login})
        raise Error.new("The registry refused the login: #{result.problem}") unless result.success?
        push({"DOCKER_CONFIG" => login}, log)
      ensure
        FileUtils.rm_rf(login)
      end
    end

    private def push(env : Process::Env, log : Log) : Nil
      result = Exec.run(["docker", "push", @context.plan.image], log: log, timeout: 1.hour, env: env)
      return if result.success?
      raise Error.new("The push failed: #{result.problem}")
    end

    def effect : String
      "push #{@context.plan.image}"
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
