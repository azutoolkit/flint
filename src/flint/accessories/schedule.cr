require "./backups"
require "../deploy/host_setup"

module Flint
  # What the host does by itself: a systemd timer that saves the data every day, and what the saving needs.
  class Schedule
    PLACE = "#{Names::ROOT}/accessories"

    def initialize(@accessory : Accessory)
      @backups = Backups.new(@accessory)
    end

    private getter accessory : Accessory

    def unit : String
      "flint-#{accessory.container}-backup"
    end

    # Every word was checked against a pattern that leaves nothing for systemd to interpret.
    private def service : String
      words = Backups.program(accessory).last.map { |word| word.empty? ? %("") : word }
      <<-TEXT
        [Unit]
        Description=Backup of #{accessory.container} (Flint)
        After=docker.service
        Requires=docker.service

        [Service]
        Type=oneshot
        ExecStart=/bin/sh #{PLACE}/#{accessory.container}.sh #{words.join(' ')}

        TEXT
    end

    private def timer : String
      <<-TEXT
        [Unit]
        Description=Daily backup of #{accessory.container} (Flint)

        [Timer]
        OnCalendar=*-*-* #{accessory.settings.backup.at}:00 UTC
        Persistent=true

        [Install]
        WantedBy=timers.target

        TEXT
    end

    INSTALL = <<-'SH'
      { printf %s "$2"; echo "User=$(id -un)"; } | as_root tee "/etc/systemd/system/$1.service" >/dev/null
      printf %s "$3" | as_root tee "/etc/systemd/system/$1.timer" >/dev/null
      as_root systemctl daemon-reload
      as_root systemctl enable --now --quiet "$1.timer"
      SH

    REMOVE = <<-'SH'
      if [ -e "/etc/systemd/system/$1.timer" ]; then
        as_root systemctl disable --now --quiet "$1.timer"
        as_root rm -f "/etc/systemd/system/$1.timer" "/etc/systemd/system/$1.service"
        as_root systemctl daemon-reload
      fi
      SH

    # What is in place on the host is known by this.
    def digest : String
      Digest::SHA256.hexdigest([Backups.program(accessory).first, service, timer, @backups.uploader.join('\0')].join('\0'))[0, 16]
    end

    def install : Nil
      @backups.install_uploader
      accessory.script(%(mkdir -p "$1"; put "$1/$container.sh" "$2"), [PLACE, Backups.program(accessory).first])
      if accessory.settings.backup.at
        accessory.script(HostSetup::ROOT_SHELL + INSTALL, [unit, service, timer])
      else
        accessory.script(HostSetup::ROOT_SHELL + REMOVE, [unit])
      end
      accessory.script(%(put "$1/$container.settings" "$2"), [PLACE, digest])
    end

    def remove : Nil
      accessory.script(HostSetup::ROOT_SHELL + REMOVE, [unit])
      @backups.remove_uploader
      accessory.script(%(rm -f "/var/lib/flint/accessories/$container.sh" "/var/lib/flint/accessories/$container.settings"))
    end
  end
end
