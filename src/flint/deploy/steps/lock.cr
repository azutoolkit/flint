require "./host_step"

module Flint
  # Keeps two deploys of one service apart. The lock is a symbolic link that points nowhere: making one is atomic, and
  # its text says who holds it.
  class LockHosts < HostStep
    TAKE = <<-'SH'
      mkdir -p "$1/before/$2" "$1/sagas"
      if ln -sn "$2 $3" "$1/lock" 2>/dev/null; then exit 0; fi
      held=$(readlink "$1/lock" || true)
      [ "${held%% *}" = "$2" ] || { echo "$held"; exit 9; }
      SH

    # Lets go only of this saga's own lock.
    RELEASE = <<-'SH'
      held=$(readlink "$1/lock" || true)
      if [ "${held%% *}" = "$2" ]; then rm -f "$1/lock"; fi
      SH

    def run(target : String, log : Log) : Nil
      script(target, TAKE, [home, plan.id, plan.by])
    rescue ex : Transport::Failed
      raise ex unless ex.result.status == 9
      holder, _, by = ex.result.stdout.strip.partition(' ')
      raise Error.new("#{service} is locked on #{target} by #{holder} (#{by}). See `flint status`; `flint lock release` removes a lock that was left behind")
    end

    def undo(target : String, log : Log) : Nil
      script(target, RELEASE, [home, plan.id])
    end

    def undone_last? : Bool
      true
    end

    def effect : String
      "lock #{service}, so no other deploy changes it"
    end

    def undo_effect : String?
      "unlock"
    end
  end

  class UnlockHosts < HostStep
    # Notes that no deploy needs any more go too, also on a server that runs nothing of the service.
    TIDY = <<-'SH'
      ls "$1/before" | sort -r | tail -n +21 | while read -r old; do rm -rf "$1/before/$old"; done
      ls "$1/sagas" | sort -r | tail -n +101 | while read -r old; do rm -f "$1/sagas/$old"; done

      SH

    def run(target : String, log : Log) : Nil
      script(target, TIDY + LockHosts::RELEASE, [home, plan.id])
    end

    def tidying? : Bool
      true
    end

    def effect : String
      "unlock #{service}"
    end
  end
end
