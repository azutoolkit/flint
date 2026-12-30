require "./postgres"
require "./redis"
require "./sqlite"
require "./schedule"

module Flint
  # How an accessory is on its host now, and what has to be done to make it as deploy.yml says.
  class AccessoryState
    ASK = <<-'SH'
      echo "ready $([ -w /var/lib/flint ] && docker network inspect flint-net >/dev/null 2>&1 && echo yes)"
      echo "container $(docker container inspect --format '{{.State.Status}} {{index .Config.Labels "flint.settings"}}' "$container" 2>/dev/null || true)"
      echo "schedule $(cat "/var/lib/flint/accessories/$container.settings" 2>/dev/null || true)"
      echo "last $(cat "$dir/last" 2>/dev/null || true)"
      echo "timers $(command -v systemctl >/dev/null && as_root true 2>/dev/null && echo yes)"
      SH

    getter accessory : Accessory
    @ready : String?
    @timers : String?
    @settings : String
    @schedule : String?
    # `running`, `exited`, ...; nil when there is no container.
    getter container : String?
    # How the last backup ended: `ok ID` or `failed ID WHERE`.
    getter last : String?

    def initialize(@accessory : Accessory)
      values = @accessory.script(HostSetup::ROOT_SHELL + ASK, timeout: 1.minute).lines.to_h(&.partition(' ').values_at(0, 2))
      @ready, @timers = values["ready"]?.presence, values["timers"]?.presence
      @last = values["last"]?.presence
      state, _, settings = (values["container"]? || "").partition(' ')
      @container, @settings, @schedule = state.presence, settings, values["schedule"]?
    end

    private def server : ServerAccessory?
      accessory.as?(ServerAccessory)
    end

    private def outdated? : Bool
      server.try { |server| server.digest != @settings || container != "running" } || false
    end

    # In words; empty when all is as deploy.yml says.
    def changes(force : Bool = false) : Array(String)
      found = [] of String
      if (server = self.server) && (force || outdated?)
        found << (container ? "replace the container #{accessory.container} (#{accessory.image}); it is away for some seconds" : "start #{accessory.image} as #{accessory.container}, with its data in the volume #{server.volume}")
      end
      found << schedule if force || @schedule != Schedule.new(accessory).digest
      found
    end

    private def schedule : String
      backup = accessory.settings.backup
      text = backup.at ? "save it every day at #{backup.at} UTC and keep #{backup.keep} backups" : "prepare for backups by hand"
      backup.to ? "#{text}, with a copy of each in #{backup.to}" : text
    end

    def obstacle : String?
      return "#{accessory.host} is not ready. Run `flint setup`" unless @ready
      return if accessory.settings.backup.at.nil? || @timers
      "#{accessory.host}: a daily backup needs systemd, and sudo without a password. Leave out `at` to save by hand"
    end

    # Starts the server when it does not run as it should; says whether it had to.
    def start : Bool
      return false unless outdated?
      server.try(&.boot)
      true
    end

    def apply(force : Bool = false) : Nil
      server.try(&.boot) if force || outdated?
      Schedule.new(accessory).install
    end
  end
end
