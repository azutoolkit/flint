require "./host_step"
require "../../accessories/state"

module Flint
  # Starts one role's container of the release, next to what is running. No port of the host is used.
  class BootRole < HostStep
    # A release that is on the host already (a rollback, or a step that ran before) is started, not made again.
    BOOT = <<-'SH'
      with_secrets
      name=$1; shift
      if docker container inspect "$name" >/dev/null 2>&1; then docker start "$name" >/dev/null
      else docker run --detach --name "$name" "$@" >/dev/null; fi
      SH

    STOP   = %(if docker container inspect "$1" >/dev/null 2>&1; then docker stop --time "$2" "$1" >/dev/null; fi)
    REMOVE = %(if docker container inspect "$1" >/dev/null 2>&1; then docker rm --force "$1" >/dev/null; fi)

    def initialize(context : Context, id : String, @role : String, @settings : Config::Role)
      super(context, id, @settings.hosts)
    end

    def run(target : String, log : Log) : Nil
      if plan.kind.rollback?
        script(target, "docker start \"$1\" >/dev/null", [container(@role)])
      else
        script(target, BOOT, [container(@role)] + BootRole.options(context, @role, @settings) + [plan.image] + (@settings.command || [] of String),
          context.secret_lines, 5.minutes)
      end
    end

    # The options every container of the service gets.
    def self.options(context : Context, role : String, settings : Config::Role?) : Array(String)
      plan, config = context.plan, context.config
      clear = {"FLINT_RELEASE" => plan.release, "FLINT_VERSION" => plan.version}
      settings.try(&.port).try { |port| clear["PORT"] = port.to_s }
      clear.merge!(config.env.clear)
      # The image is there; a name without a registry must not be looked for on Docker Hub.
      options = ["--pull", "never", "--network", Names::NETWORK, "--log-driver", "local", "--log-opt", "max-size=10m", "--log-opt", "max-file=5"]
      {Names::LABEL_SERVICE => config.service, Names::LABEL_ROLE => role, Names::LABEL_RELEASE => plan.release, Names::LABEL_VERSION => plan.version}
        .each { |label, value| options << "--label" << "#{label}=#{value}" }
      config.volumes.each { |volume| options << "--volume" << volume }
      options << "--restart" << "unless-stopped" unless role == Names::MIGRATE
      clear.each { |name, value| options << "--env" << "#{name}=#{value}" }
      config.env.secret.each { |name| options << "--env" << name }
      options
    end

    # A deploy's container is new and goes; a rollback's was there before and only stops.
    def undo(target : String, log : Log) : Nil
      if plan.kind.rollback?
        script(target, STOP, [container(@role), config.deploy.drain_timeout.to_s], timeout: (config.deploy.drain_timeout + 60).seconds)
      else
        script(target, REMOVE, [container(@role)])
      end
    end

    def effect : String
      "start #{container(@role)}, without traffic"
    end

    def undo_effect : String?
      plan.kind.rollback? ? "stop #{container(@role)}" : "remove #{container(@role)}"
    end
  end

  # Runs the migration command in the new image, on one host. The container is detached and named: when the connection
  # drops, the migration goes on, and a resume waits for the same one.
  class Migrate < HostStep
    # Prints the log and leaves with the migration's own exit code.
    RUN = <<-'SH'
      with_secrets
      name=$1; shift
      if ! docker container inspect "$name" >/dev/null 2>&1; then docker run --detach --name "$name" "$@" >/dev/null; fi
      docker logs --follow "$name" 2>&1 || true
      code=$(docker wait "$name")
      [ "$code" = 0 ] || { echo "the migration ended with exit code $code" >&2; exit 1; }
      SH

    def initialize(context : Context, id : String, host : String, @command : Array(String))
      super(context, id, [host])
    end

    def run(target : String, log : Log) : Nil
      script(target, RUN, [container(Names::MIGRATE)] + BootRole.options(context, Names::MIGRATE, nil) + ["--entrypoint", @command.first, plan.image] + @command.skip(1),
        context.secret_lines, 6.hours, log)
    rescue ex : Transport::Failed
      raise Error.new("#{ex.message}\n#{ex.result.stdout.lines.last(15).join('\n')}".strip)
    end

    # Takes the container away, so an undone release leaves nothing. What the migration did stays, unless deploy.yml says
    # otherwise: the release before has written to the database in the meantime.
    def undo(target : String, log : Log) : Nil
      script(target, BootRole::REMOVE, [container(Names::MIGRATE)])
      restored.try { |accessory| restore(accessory, log) }
    end

    # Saves the data once more before, so what the old release wrote since the snapshot is not lost for good.
    private def restore(accessory : Accessory, log : Log) : Nil
      backups = Backups.new(accessory)
      copy = backups.snapshot?(plan.release) || return log.call("#{accessory.name} had no data before the migration, so there is nothing to put back")
      before = backups.restore(copy)
      log.call("#{accessory.name} is as it was before the migration. What it had until now is the backup #{before}")
    end

    private def restored : Accessory?
      migrate = config.migrate
      migrate.snapshot.try { |name| context.accessory(name) } if migrate && migrate.restore?
    end

    def effect : String
      "run #{Process.quote_posix(@command)} in the new image"
    end

    def undo_effect : String?
      accessory = restored || return "remove the container; the database keeps what the migration did"
      "remove the container, and put the snapshot of #{accessory.name} back: what the old release wrote since is then only in a backup"
    end
  end

  # Saves the database as it is before the migration.
  class SaveSnapshot < HostStep
    def initialize(context : Context, id : String, name : String)
      @accessory = context.accessory(name)
      super(context, id, [@accessory.host])
    end

    def run(target : String, log : Log) : Nil
      saved = Backups.new(@accessory).snapshot(plan.release)
      log.call(saved ? "`flint accessory restore #{@accessory.name} #{plan.release}` puts it back" : "#{@accessory.name} has no data yet")
    end

    def effect : String
      "save #{@accessory.name} as the backup #{plan.release}"
    end
  end

  # Waits until the new web container answers, asked the way Caddy will reach it.
  class CheckHealth < HostStep
    CHECK = <<-'SH'
      end=$(($(date +%s) + $4)); answer="no answer yet"
      while :; do
        [ "$(docker container inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" = true ] || { answer="the container stopped"; break; }
        if answer=$(docker exec flint-caddy wget -q -T 5 -O /dev/null --header "Host: $3" --header "X-Forwarded-Proto: https" "http://$1:$2" 2>&1); then exit 0; fi
        [ "$(date +%s)" -lt "$end" ] || break
        sleep 1
      done
      echo "not healthy: $answer" >&2; echo "The container's last lines:" >&2
      docker logs --tail 20 "$1" >&2 2>&1 || true
      exit 1
      SH

    def initialize(context : Context, id : String, targets : Array(String), @port : Int32)
      super(context, id, targets)
    end

    def run(target : String, log : Log) : Nil
      script(target, CHECK, [container(proxy.role), "#{@port}#{proxy.health}", proxy.host, config.deploy.health_timeout.to_s],
        timeout: (config.deploy.health_timeout + 60).seconds)
    end

    def effect : String
      "wait up to #{config.deploy.health_timeout}s for #{proxy.health} to answer 200"
    end
  end

  # Replaces the containers of a role without public traffic: starts the new one, sees it stay up, stops the old ones.
  class RollRole < HostStep
    # $1 the new container, $2 the seconds it must stay up: one that cannot reach its queue may need a while to give up.
    # The old ones are written down before the first is stopped.
    ROLL = <<-'SH'
      name=$1; stay=$2; file=$3; service=$4; role=$5; grace=$6
      [ -e "$file" ] || put "$file" "$(docker ps --filter "label=flint.service=$service" --filter "label=flint.role=$role" --format '{{.Names}}' | grep -vx "$name" || true)"
      end=$(($(date +%s) + stay))
      while :; do
        state=$(docker container inspect --format '{{.State.Running}} {{.RestartCount}}' "$name")
        [ "$state" = "true 0" ] || { echo "$name does not stay up:" >&2; docker logs --tail 20 "$name" >&2 2>&1; exit 1; }
        [ "$(date +%s)" -lt "$end" ] || break
        sleep 1
      done
      for old in $(cat "$file"); do docker stop --time "$grace" "$old" >/dev/null; done
      SH

    RESTORE = <<-'SH'
      if [ -e "$1" ]; then for old in $(cat "$1"); do docker start "$old" >/dev/null; done; fi
      SH

    def initialize(context : Context, id : String, @role : String, @settings : Config::Role)
      super(context, id, @settings.hosts)
      @boot = BootRole.new(context, id, @role, @settings)
    end

    def run(target : String, log : Log) : Nil
      @boot.run(target, log)
      drain, settle = config.deploy.drain_timeout, config.deploy.settle_time
      script(target, ROLL, [container(@role), settle.to_s, before, service, @role, drain.to_s], timeout: (drain * 4 + settle + 60).seconds)
    end

    private def before : String
      "#{home}/before/#{plan.id}/#{@role}"
    end

    def undo(target : String, log : Log) : Nil
      script(target, RESTORE, [before])
      @boot.undo(target, log)
    end

    def turn_back_when_unreachable? : Bool
      true
    end

    def effect : String
      "start #{container(@role)}, see it stay up for #{config.deploy.settle_time}s, then stop the old #{@role} containers"
    end

    def undo_effect : String?
      "start the old #{@role} containers again, #{@boot.undo_effect}"
    end
  end
end
