require "./accessory"

module Flint
  # An accessory that runs as a container of its own.
  abstract class ServerAccessory < Accessory
    # `ready`: whether the server answers.
    abstract def ready : String
    # What `docker run` gets after the image.
    abstract def command : Array(String)
    # The variables without secrets.
    abstract def environment : Hash(String, String)
    # The secrets, by the variable that takes each.
    abstract def secret_environment : Hash(String, Config::SecretName?)
    abstract def port : Int32

    # The address with this password, at `HOST:PORT`.
    abstract def url(password : String?, at : String) : String

    def address : String?
      url(settings.password.try { |name| "<#{name.secret}>" }, "#{container}:#{port}")
    end

    # Refuses an image that cannot read the data that is there.
    def fits : String
      "fits() { :; }\n"
    end

    # The container before steps aside, and comes back when the new one does not answer.
    BOOT = <<-'SH'
      with_secrets
      docker image inspect "$image" >/dev/null 2>&1 || docker pull --quiet "$image" >/dev/null
      fits
      before="$container-before"
      if docker container inspect "$before" >/dev/null 2>&1; then
        # Left by a start that was cut off.
        if docker container inspect "$container" >/dev/null 2>&1; then docker rm --force --volumes "$container" >/dev/null; fi
        docker rename "$before" "$container"
      fi
      if docker container inspect "$container" >/dev/null 2>&1; then
        docker stop --time 120 "$container" >/dev/null
        docker rename "$container" "$before"
      fi
      problem=""
      if docker run --detach --name "$container" "$@" >/dev/null; then
        end=$(($(date +%s) + 120))
        until ready; do
          state=$(docker container inspect --format '{{.State.Running}} {{.RestartCount}}' "$container")
          if [ "$state" != "true 0" ] || [ "$(date +%s)" -ge "$end" ]; then problem=$(docker logs --tail 20 "$container" 2>&1); break; fi
          sleep 0.5
        done
      else problem="docker run failed"; fi
      if [ -z "$problem" ]; then
        if docker container inspect "$before" >/dev/null 2>&1; then docker rm --volumes "$before" >/dev/null; fi
        exit 0
      fi
      docker rm --force --volumes "$container" >/dev/null 2>&1 || true
      if docker container inspect "$before" >/dev/null 2>&1; then
        docker rename "$before" "$container"; docker start "$container" >/dev/null
        echo "it does not start with the new settings, so the old ones are back:" >&2
      else echo "it does not start:" >&2; fi
      printf '%s\n' "$problem" >&2
      exit 1
      SH

    def boot : Nil
      args = options + ["--label", "#{Names::LABEL_SETTINGS}=#{digest}", image] + command + settings.args
      script(ready + fits + BOOT, args, values(secret_environment), 15.minutes)
    end

    # What the container is made with. A value of a secret that changed does not show in it.
    def digest : String
      Digest::SHA256.hexdigest((options + [image] + command + settings.args).join('\0'))[0, 16]
    end

    private def options : Array(String)
      options = ["--network", Names::NETWORK, "--restart", "unless-stopped", "--stop-timeout", "120", "--shm-size", "256m",
                 "--log-driver", "local", "--log-opt", "max-size=10m", "--log-opt", "max-file=5",
                 "--label", label, "--volume", "#{volume}:#{DATA}"]
      settings.publish.try { |address| options << "--publish" << "#{address}:#{port}" }
      environment.each { |name, value| options << "--env" << "#{name}=#{value}" }
      secret_environment.compact.each_key { |name| options << "--env" << name }
      options
    end
  end
end
