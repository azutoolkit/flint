require "./host_step"

module Flint
  # Stops every container of the service that is not of the live release, giving it time to finish: the old web
  # containers, and those of a role that deploy.yml no longer has.
  class Drain < HostStep
    STOP = <<-'SH'
      rm -f "$4"
      docker ps --filter "label=flint.service=$1" --format '{{.Label "flint.release"}} {{.Names}}' | while read -r release old; do
        [ "$release" != "$2" ] || continue
        docker stop --time "$3" "$old" >/dev/null </dev/null; echo "stopped $old"
      done
      SH

    def run(target : String, log : Log) : Nil
      drain = config.deploy.drain_timeout
      script(target, STOP, [service, plan.release, drain.to_s, Names.upstream(service, canary: true)],
        timeout: (drain * 4 + 60).seconds, log: log)
    end

    def tidying? : Bool
      true
    end

    def effect : String
      "stop the old containers, waiting up to #{config.deploy.drain_timeout}s for their requests and WebSockets"
    end
  end

  # Removes the releases beyond `retain_releases`: containers, images and notes, of this service only.
  class Prune < HostStep
    # An image without a container is one of a deploy that was undone. Other services may use the same image name, and one
    # may have pulled a release that it did not start yet: `before` tells which releases are of this service.
    PRUNE = <<-'SH'
      service=$1; live=$2; keep=$3; image=$4; home=$5
      kept=$(docker ps --all --filter "label=flint.service=$service" --format '{{.Label "flint.role"}} {{.Label "flint.release"}}' \
        | sed -n '/^migrate /!s/^[^ ]* //p' | sort -ru | grep -vx "$live" | head -n "$keep" || true)
      kept=$(printf '%s\n%s\n' "$live" "$kept")
      docker ps --all --filter "label=flint.service=$service" --format '{{.Label "flint.release"}} {{.Names}}' | while read -r release name; do
        printf '%s\n' "$kept" | grep -qx "$release" || { docker rm --force "$name" >/dev/null </dev/null; echo "removed $name"; }
      done
      docker image ls "$image" --format '{{.Tag}}' | grep -E '^[0-9]{6}-[0-9]{6}-[a-z0-9]{4}$' | while read -r release; do
        [ -d "$home/before/$release" ] || continue
        printf '%s\n' "$kept" | grep -qx "$release" || docker image rm "$image:$release" >/dev/null 2>&1 </dev/null || true
      done
      ls "$home/before" | sort -r | tail -n +21 | while read -r old; do rm -rf "$home/before/$old"; done
      ls "$home/sagas" | sort -r | tail -n +101 | while read -r old; do rm -f "$home/sagas/$old"; done
      SH

    def run(target : String, log : Log) : Nil
      script(target, PRUNE, [service, plan.release, config.deploy.retain_releases.to_s, config.image, home], log: log)
    end

    def tidying? : Bool
      true
    end

    def effect : String
      "keep #{config.deploy.retain_releases} older releases to roll back to, remove the rest"
    end
  end
end
