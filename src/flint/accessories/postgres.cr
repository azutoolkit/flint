require "./server"

module Flint
  class Postgres < ServerAccessory
    def image : String
      settings.image || "postgres:#{settings.version}"
    end

    def port : Int32
      5432
    end

    def database : String
      settings.database || config.service.tr("-", "_")
    end

    def address : String?
      "postgres://#{database}:<#{settings.password.try(&.secret)}>@#{container}:#{port}/#{database}"
    end

    def environment : Hash(String, String)
      {"PGDATA" => "#{DATA}/pg", "POSTGRES_USER" => database, "POSTGRES_DB" => database}
    end

    def secret_environment : Hash(String, Config::SecretName?)
      {"POSTGRES_PASSWORD" => settings.password} of String => Config::SecretName?
    end

    # Over TCP: the server that initialises the data answers on its socket only.
    def ready : String
      %(ready() { docker exec "$container" pg_isready --quiet --host 127.0.0.1 2>/dev/null; }\n)
    end

    def command : Array(String)
      %w[postgres]
    end

    def fits : String
      <<-'SH'
        fits() {
          docker run --rm --network none --volume "$volume:/data" --entrypoint sh "$image" -c '
            found=$(cat /data/pg/PG_VERSION 2>/dev/null || echo "$PG_MAJOR")
            [ "$found" = "$PG_MAJOR" ] || { echo "the volume has the data of PostgreSQL $found, and the image is PostgreSQL $PG_MAJOR. Boot the new version under another name and restore a backup of this one into it" >&2; exit 1; }'
        }

        SH
    end

    def suffix : String
      "dump"
    end

    def dump : String
      <<-'SH'
        dump() { docker exec "$container" sh -c 'exec pg_dump --format=custom --username "$POSTGRES_USER" "$POSTGRES_DB"'; }

        SH
    end

    # Into a new database, which then changes names with the old one: until that moment nothing has changed.
    def restore : String
      <<-'SH'
        restore() {
          docker exec --interactive "$container" sh -euc '
            sql() { psql --quiet --no-psqlrc --set ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres "$@" >/dev/null; }
            new="${POSTGRES_DB}_restore"; old="${POSTGRES_DB}_before"
            export PGOPTIONS="--client-min-messages=warning"
            sql --command "drop database if exists $new with (force)" --command "drop database if exists $old with (force)"
            sql --command "create database $new template template0"
            pg_restore --exit-on-error --username "$POSTGRES_USER" --dbname "$new" || { sql --command "drop database $new with (force)"; exit 1; }
            sql --command "alter database $POSTGRES_DB allow_connections false"
            if sql --command "select pg_terminate_backend(pid) from pg_stat_activity where datname = \$\$$POSTGRES_DB\$\$" \
              && sql --command "begin; alter database $POSTGRES_DB rename to $old; alter database $new rename to $POSTGRES_DB; commit"
            then sql --command "drop database $old with (force)"
            else sql --command "alter database $POSTGRES_DB allow_connections true" --command "drop database $new with (force)"; exit 1; fi' < "$1"
        }

        SH
    end

    def verify : String
      <<-'SH'
        verify() {
          scratch="$container-verify"
          docker rm --force --volumes "$scratch" >/dev/null 2>&1 || true
          trap 'docker rm --force --volumes "$scratch" >/dev/null 2>&1' EXIT
          docker run --detach --name "$scratch" --network none --env POSTGRES_HOST_AUTH_METHOD=trust --env POSTGRES_USER=check --env POSTGRES_DB=check "$image" >/dev/null
          tries=0
          until docker exec "$scratch" pg_isready --quiet --host 127.0.0.1; do
            tries=$((tries + 1)); [ "$tries" -lt 120 ] || { docker logs --tail 20 "$scratch" >&2; exit 1; }; sleep 0.5
          done
          docker exec --interactive "$scratch" pg_restore --exit-on-error --no-owner --no-privileges --username check --dbname check < "$1"
          docker exec "$scratch" psql --quiet --no-psqlrc --tuples-only --no-align --username check --dbname check --command analyze \
            --command "select count(*) || ' tables, about ' || coalesce(sum(greatest(reltuples, 0)), 0)::bigint || ' rows' from pg_class join pg_namespace on pg_namespace.oid = relnamespace where relkind = 'r' and nspname not in ('pg_catalog', 'information_schema')"
        }

        SH
    end
  end
end
