require "./preview"

module Flint
  # The previews on their host. What takes one away is a script that stays there, so that a timer can run it as well:
  # nobody has to remember a preview.
  class PreviewHost
    PLACE = "#{Names::ROOT}/previews.sh"
    UNIT  = "flint-previews"

    # Everything a preview has is in its file `preview`, or carries its label. Without that file nothing is touched.
    SCRIPT = <<-'SH'
      set -eu
      root=/var/lib/flint; services=$root/services
      field() { sed -n "s/^$1 //p" "$2"; }

      # Caddy opens its socket anew with every change, so an answer can be cut; 404 is a route that is gone.
      unroute() {
        tries=0
        until code=$(curl -s --max-time 30 --unix-socket "$root/caddy/run/admin.sock" -X DELETE -o /dev/null -w '%{http_code}' "http://localhost/id/flint-$1") && { [ "$code" = 200 ] || [ "$code" = 404 ]; }; do
          tries=$((tries + 1)); [ "$tries" -lt 20 ] || { echo "Caddy does not take the route of $1 away ($code)" >&2; return 1; }
          sleep 1
        done
      }

      # Takes the lock, also from a deploy that nobody runs any more.
      lock() {
        ln -sn "down preview" "$1/lock" 2>/dev/null && return
        held=$(readlink "$1/lock" || true); held=${held%% *}
        if [ "$held" != down ] && read -r at rest < "$1/sagas/$held.running" 2>/dev/null && [ $(($(date +%s) - at)) -lt 30 ]; then
          echo "$held is being deployed right now" >&2; return 1
        fi
        ln -sfn "down preview" "$1/lock"
      }

      # $1 the service, $2 `expired` to leave one alone whose time was extended meanwhile.
      down() {
        home=$services/$1; note=$home/preview
        [ -e "$note" ] || return 0
        lock "$home"
        if [ "${2:-}" = expired ] && [ "$(date +%s)" -lt "$(field expires "$note")" ]; then rm -f "$home/lock"; return 0; fi
        unroute "$1"
        rm -f "$root/caddy/run/upstreams/$1"
        for one in $(docker ps --all --quiet --filter "label=flint.service=$1") $(docker ps --all --filter label=flint.accessory --format '{{.ID}} {{.Label "flint.accessory"}}' | sed -n "s|^\([^ ]*\) $1/.*|\1|p"); do
          docker rm --force --volumes "$one" >/dev/null
        done
        for volume in $(field volume "$note"); do
          if docker volume inspect "$volume" >/dev/null 2>&1; then docker volume rm "$volume" >/dev/null; fi
        done
        image=$(field image "$note")
        for release in $(ls "$home/before" 2>/dev/null); do docker image rm "$image:$release" >/dev/null 2>&1 || true; done
        # In one step, so a second run never finds half of it.
        rm -rf "$services/.gone-$1"; mv "$home" "$services/.gone-$1"; rm -rf "$services/.gone-$1"
        echo "$1"
      }

      sweep() {
        failed=0
        for note in "$services"/*/preview; do
          [ -e "$note" ] || continue
          [ "$(date +%s)" -ge "$(field expires "$note")" ] || continue
          name=${note%/preview}
          # A shell of its own: `set -e` does nothing in a function whose failure is asked for.
          sh "$0" down "${name##*/}" expired || failed=1
        done
        return $failed
      }

      list() {
        for note in "$services"/*/preview; do
          if [ -e "$note" ] && [ "$(field of "$note")" = "$1" ]; then
            name=${note%/preview}; name=${name##*/}
            running=$(docker ps --quiet --filter "label=flint.service=$name" | wc -l)
            echo "$name $(field expires "$note") $running $(field version "$note") $(field url "$note")"
          fi
        done
      }

      SH

    # Its name on the host is `$0`.
    WHOLE = %(#{SCRIPT}"$@"\n)

    record Listed, name : String, service : String, url : String, version : String, expires_at : Time, running : Int32 do
      include JSON::Serializable
    end

    def initialize(@transport : Transport, @app : Config)
      @settings = @app.preview || raise Error.new("deploy.yml has no `preview`: say where previews run, with a host and a domain")
    end

    def host : String
      @settings.host
    end

    private def script(source : String, args : Array(String) = [] of String, timeout : Time::Span = 1.minute) : String
      @transport.run!(host, Command.script(Context::PRELUDE + source, args, nil, timeout))
    end

    # Written before anything is started, so whatever comes of an `up` goes away in the end. $1 the service's directory,
    # $2 seconds, $3 the rest.
    NOTE = <<-'SH'
      if [ -d "$1" ] && [ ! -e "$1/preview" ]; then echo "$(basename "$1") runs on this host and is not a preview" >&2; exit 1; fi
      mkdir -p "$1"
      put "$1/preview" "expires $(($(date +%s) + $2))
      $3"
      SH

    def note(preview : Preview, version : String) : Nil
      config = preview.config
      volumes = config.volumes.reject(&.starts_with?('/')).map(&.partition(':').first) +
                config.accessories.compact_map { |name, accessory| "#{config.service}-#{name}" unless accessory.type == "sqlite" }
      lines = ["of #{@app.service}", "image #{config.image}", "version #{version}", "url #{preview.url}"] + volumes.map { |volume| "volume #{volume}" }
      script(NOTE, [Names.home(config.service), @settings.ttl.to_s, lines.join('\n') + "\n"])
    end

    SERVICE = <<-TEXT
      [Unit]
      Description=Previews that nobody uses any more (Flint)
      After=docker.service
      Requires=docker.service

      [Service]
      Type=oneshot
      ExecStart=/bin/sh #{PLACE} sweep

      TEXT

    TIMER = <<-TEXT
      [Unit]
      Description=Previews that nobody uses any more (Flint)

      [Timer]
      OnCalendar=hourly
      Persistent=true

      [Install]
      WantedBy=timers.target

      TEXT

    # The timer that takes forgotten previews away. It is there before the first preview is.
    def prepare : Nil
      digest = Digest::SHA256.hexdigest([WHOLE, SERVICE, TIMER].join('\0'))
      return if script(%(cat "$1.digest" 2>/dev/null || true), [PLACE]).strip == digest
      script(%(put "$1" "$2"), [PLACE, WHOLE])
      script(HostSetup::ROOT_SHELL + Schedule::INSTALL, [UNIT, SERVICE, TIMER])
      script(%(put "$1.digest" "$2"), [PLACE, digest])
    rescue ex : Transport::Failed
      raise Error.new("The timer that takes old previews away cannot be installed on #{host}. It needs systemd, and sudo without a password: #{ex.message}")
    end

    # Whether there was one.
    def down(service : String) : Bool
      script(%(#{SCRIPT}down "$1"\n), [service], 10.minutes).lines.includes?(service)
    end

    def list : Array(Listed)
      script(%(#{SCRIPT}list "$1"\n), [@app.service]).lines.map do |line|
        service, expires, running, version, url = line.split(' ', 5)
        Listed.new(service.lchop("#{@app.service}-"), service, url, version, Time.unix(expires.to_i64), running.to_i)
      end
    end
  end
end
