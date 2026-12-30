require "./server"

module Flint
  class Redis < ServerAccessory
    def image : String
      settings.image || "redis:#{settings.version}"
    end

    def port : Int32
      6379
    end

    def address : String?
      "redis://#{settings.password.try { |name| ":<#{name.secret}>@" }}#{container}:#{port}"
    end

    def environment : Hash(String, String)
      {} of String => String
    end

    # The variable redis-cli reads its password from; the server's configuration is written from it as well.
    def secret_environment : Hash(String, Config::SecretName?)
      {"REDISCLI_AUTH" => settings.password} of String => Config::SecretName?
    end

    def ready : String
      %(ready() { docker exec "$container" redis-cli ping 2>/dev/null | grep -q PONG; }\n)
    end

    # The password goes in a file inside the container, not on the server's command line. Not in /tmp: there root may not
    # write to a file of another user, so the container would start once only. Every write is kept
    # (`appendonly`): jobs live in Redis.
    START = <<-'SH'
      umask 077
      if [ -n "${REDISCLI_AUTH:-}" ]; then printf 'requirepass "%s"\n' "$(printf %s "$REDISCLI_AUTH" | sed 's/[\\"]/\\&/g')" > /etc/flint.conf; else : > /etc/flint.conf; fi
      chown redis /etc/flint.conf
      exec docker-entrypoint.sh redis-server /etc/flint.conf --dir /data --appendonly yes "$@"
      SH

    def command : Array(String)
      ["sh", "-euc", START, "redis"]
    end

    def suffix : String
      "rdb"
    end

    def dump : String
      <<-'SH'
        dump() { docker exec "$container" sh -euc 'trap "rm -f /tmp/dump.rdb" EXIT; redis-cli --rdb /tmp/dump.rdb >/dev/null 2>&1; cat /tmp/dump.rdb'; }

        SH
    end

    # The server reads its append-only files when it starts, so the backup becomes the first of a new set. The set before
    # stays in the volume, in `before`, until the next restore; it comes back when the server does not start.
    def restore : String
      ready + <<-'SH'
        in_volume() { docker run --rm --interactive --network none --volume "$volume:/data" --entrypoint sh "$image" -euc "$1"; }
        answers() {
          tries=0
          until ready; do
            [ "$(docker container inspect --format '{{.State.Running}} {{.RestartCount}}' "$container")" = "true 0" ] || return 1
            tries=$((tries + 1)); [ "$tries" -lt 1200 ] || return 1; sleep 0.5
          done
        }
        restore() {
          in_volume 'cat > /data/new.rdb; redis-check-rdb /data/new.rdb >/dev/null || { rm /data/new.rdb; echo "the backup is damaged" >&2; exit 1; }' < "$1"
          docker stop --time 120 "$container" >/dev/null
          in_volume 'cd /data; rm -rf before; mkdir before; for old in dump.rdb appendonlydir; do [ ! -e "$old" ] || mv "$old" before/; done
            mkdir appendonlydir; mv new.rdb appendonlydir/appendonly.aof.1.base.rdb; : > appendonlydir/appendonly.aof.1.incr.aof
            printf "file appendonly.aof.1.base.rdb seq 1 type b\nfile appendonly.aof.1.incr.aof seq 1 type i\n" > appendonlydir/appendonly.aof.manifest
            chown -R redis:redis appendonlydir before' </dev/null
          docker start "$container" >/dev/null
          if answers; then return 0; fi
          docker logs --tail 20 "$container" >&2
          docker stop "$container" >/dev/null
          in_volume 'cd /data; rm -rf appendonlydir; mv before/* .' </dev/null
          docker start "$container" >/dev/null
          echo "Redis does not start with the backup, so the data from before is back" >&2
          exit 1
        }

        SH
    end

    def verify : String
      <<-'SH'
        verify() {
          docker run --rm --interactive --network none --entrypoint sh "$image" -euc '
            mkdir /tmp/check; cd /tmp/check; cat > dump.rdb; redis-check-rdb dump.rdb >/dev/null
            redis-server --dir /tmp/check --save "" --port 0 --unixsocket /tmp/check/socket --daemonize yes >/dev/null
            tries=0; until found=$(redis-cli -s socket dbsize 2>/dev/null) && [ "${found#LOADING}" = "$found" ]; do tries=$((tries + 1)); [ "$tries" -lt 600 ] || exit 1; sleep 0.2; done
            echo "$found keys"' < "$1"
        }

        SH
    end
  end
end
