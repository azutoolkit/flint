require "base64"
require "./plan"
require "./names"
require "./caddy"
require "../config/secrets"

module Flint
  # What the steps of a plan share.
  class Context
    getter plan : Plan
    getter transport : Transport
    getter secrets : Secrets
    getter caddy : Caddy
    # The directory of deploy.yml: where the image is built.
    getter dir : String

    def initialize(@plan : Plan, @transport : Transport, @secrets : Secrets, @dir : String = ".")
      @caddy = Caddy.new(@transport)
    end

    def config : Config
      plan.config
    end

    def service : String
      config.service
    end

    def home : String
      Names.home(service)
    end

    # The environment for this machine's `docker`, so that it works in the Docker that builds.
    def docker : Hash(String, String?)
      config.builder.host.try { |host| transport.docker(host) } || local_docker
    end

    # A `docker` with a login of its own has not heard of the context that was chosen, as Docker Desktop and Colima do.
    private getter local_docker : Hash(String, String?) do
      found = {} of String => String?
      address = Exec.run(["docker", "context", "inspect", "--format", "{{.Endpoints.docker.Host}}"]).stdout.strip rescue ""
      found["DOCKER_HOST"] = address if address.starts_with?("unix://") && !ENV.has_key?("DOCKER_HOST")
      found
    end

    # Runs one of Flint's scripts on a host. Its functions are in `PRELUDE`.
    def script(host : String, source : String, args : Array(String) = [] of String, input : String? = nil,
               timeout : Time::Span = 1.minute, log : (String -> Nil)? = nil) : String
      transport.run!(host, Command.script(PRELUDE + source, args, input, timeout), log)
    end

    # `with_secrets` reads `NAME base64` lines on stdin into the environment, for `docker run --env NAME`: the values
    # are in no argument and in no file.
    PRELUDE = <<-'SH'
      with_secrets() {
        while read -r name value; do
          value=$(printf %s "$value" | base64 -d; printf x)
          export "$name=${value%x}"
        done
      }
      # Replaces a file in one step, so a reader sees the old text or the new one.
      put() {
        printf %s "$2" > "$1.new"
        mv -f "$1.new" "$1"
      }

      SH

    # Stdin for `with_secrets`.
    def secret_lines : String
      secrets.fetch(config.env.secret).map { |secret| "#{secret.name} #{Base64.strict_encode(secret.reveal)}\n" }.join
    end

    # Every line a step prints and every error goes through here: an app may print its own settings.
    def redact(text : String) : String
      secret_values.reduce(text) { |clean, secret| clean.gsub(secret.reveal, secret.to_s) }
    end

    # Short values are left alone: hiding "1" would garble every line.
    @secret_values : Array(Secret)?

    private def secret_values : Array(Secret)
      @secret_values ||= begin
        names = config.env.secret + [config.registry.password.try(&.secret)].compact
        names.compact_map { |name| secrets[name] rescue nil }.select { |secret| secret.reveal.size >= 6 }.sort_by! { |secret| -secret.reveal.size }
      end
    end
  end
end
