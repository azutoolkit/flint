require "./host_command"
require "../accessories/state"

module Flint::Commands
  class AccessoryCommand < HostCommand
    ACTIONS = %w[list boot backup restore verify remove]

    @yes = false
    @force = false

    def name : String
      "accessory"
    end

    def summary : String
      "Start, save and restore the databases of deploy.yml"
    end

    def arguments : String
      "#{ACTIONS.join('|')} [NAME] [BACKUP]"
    end

    def arity : Range(Int32, Int32)
      1..3
    end

    def notes : String
      <<-TEXT
        list [NAME]            How they are, and the last backup; with a name also every backup
        boot [NAME]            Start it, or make it what deploy.yml says now, and set up its daily backup
        backup [NAME]          Save it now
        restore NAME BACKUP    Put a backup in place of the data. The data is saved first
        verify NAME [BACKUP]   Restore a backup, or the latest, into something that is thrown away, and say what is in it
        remove NAME            Take away the container and the timer. The data and the backups stay
        BACKUP is an id from the list, or `latest`.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--yes", "Go on without asking") { @yes = true }
      parser.on("--force", "boot: replace what runs, also when nothing changed, for a secret with a new value") { @force = true }
    end

    def work : Nil
      action, wanted, backup = positional[0], positional[1]?, positional[2]?
      raise UsageError.new("There is no `flint accessory #{action}`: use #{ACTIONS.join(", ")}") unless ACTIONS.includes?(action)
      return with_backup(action, one(wanted), backup) if action.in?("restore", "verify")
      raise UsageError.new("`flint accessory #{action}` takes no backup") if backup
      case action
      when "list"   then wanted ? show(one(wanted)) : list
      when "boot"   then boot(some(wanted))
      when "backup" then save(some(wanted))
      else               remove(one(wanted))
      end
    end

    private def with_backup(action : String, accessory : Accessory, backup : String?) : Nil
      return verify(accessory, backup || "latest") if action == "verify"
      name = accessory.name
      restore(accessory, backup || raise UsageError.new("Name the backup: `flint accessory restore #{name} latest`, or an id from `flint accessory list #{name}`"))
    end

    private def one(name : String?) : Accessory
      name || raise UsageError.new("Name the accessory: #{config.accessories.keys.join(", ")}")
      known = config.accessories.has_key?(name)
      raise UsageError.new("There is no accessory #{name} in #{@config_path}#{": it has #{config.accessories.keys.join(", ")}" unless config.accessories.empty?}") unless known
      Accessory.for(name, config, transport, secrets)
    end

    private def some(name : String?) : Array(Accessory)
      raise UsageError.new("#{@config_path} has no accessories") if config.accessories.empty?
      name ? [one(name)] : config.accessories.keys.map { |key| one(key) }
    end

    # --- list

    private def list : Nil
      return stdout.puts(json? ? %({"ok":true,"accessories":[]}) : "#{@config_path} has no accessories") if config.accessories.empty?
      states = FanOut.map(some(nil), config.deploy.parallel) { |accessory| AccessoryState.new(accessory) }
      return stdout.puts({ok: true, accessories: states.map { |state| document(state) }}.to_json) if json?
      table(states.map { |state| [state.accessory.name, state.accessory.settings.type, state.accessory.host, running(state), last(state)] })
      states.each { |state| state.changes.each { |change| stdout.puts "  #{state.accessory.name}: `flint accessory boot` would #{change}" } }
    end

    private def running(state : AccessoryState) : String
      return "a file" unless state.accessory.is_a?(ServerAccessory)
      state.container || "not started"
    end

    private def last(state : AccessoryState) : String
      outcome, id, place = (state.last || "").split(' ').values_at(0, 1, -1) if state.last
      return "no backup yet" unless outcome && (found = id.try { |text| BackupId.parse?(text) })
      age = age(found)
      outcome == "ok" ? "saved #{age} ago" : "THE LAST BACKUP FAILED #{age} ago (#{place})"
    end

    private def age(id : BackupId) : String
      span = Time.utc - id.time
      return "#{span.total_days.to_i} days" if span.total_days >= 2
      return "#{span.total_hours.to_i} hours" if span.total_hours >= 2
      "#{Math.max(span.total_minutes.to_i, 0)} minutes"
    end

    private def document(state : AccessoryState)
      accessory = state.accessory
      {name: accessory.name, type: accessory.settings.type, host: accessory.host, image: accessory.image, container: state.container,
       last_backup: state.last, changes: state.changes}
    end

    private def show(accessory : Accessory) : Nil
      state = AccessoryState.new(accessory)
      copies = Backups.new(accessory).list
      if json?
        backups = copies.map { |copy| {id: copy.id.text, bytes: copy.size, on_host: copy.on_host, in_bucket: copy.in_bucket} }
        return stdout.puts({ok: true, accessory: document(state), address: accessory.address, backups: backups}.to_json)
      end
      stdout.puts "#{accessory.name} on #{accessory.host}: #{running(state)}, #{last(state)}"
      accessory.address.try { |address| stdout.puts "  #{address}" }
      table(copies.map { |copy| [copy.id.text, copy.id.snapshot? ? "before a migration" : "", copy.size.try(&.humanize_bytes) || "", [("on the host" if copy.on_host), ("in the bucket" if copy.in_bucket)].compact.join(", ")] })
    end

    # --- boot and remove

    private def boot(accessories : Array(Accessory)) : Nil
      secrets.fetch(accessories.flat_map(&.settings.secrets).uniq!)
      states = FanOut.map(accessories, config.deploy.parallel) { |accessory| AccessoryState.new(accessory) }
      obstacles = states.compact_map(&.obstacle).uniq!
      raise Error.new("Nothing was changed.\n#{obstacles.join('\n')}") unless obstacles.empty?
      changes = states.to_h { |state| {state, state.changes(@force)} }
      open = states.reject { |state| changes[state].empty? }
      unless open.empty?
        open.each { |state| changes[state].each { |change| stderr.puts "#{state.accessory.name} on #{state.accessory.host}: #{change}" } }
        confirm("Make these changes?", @yes)
        open.each(&.apply(@force))
      end
      return stdout.puts({ok: true, accessories: states.map { |state| {name: state.accessory.name, changed: changes[state], address: state.accessory.address} }}.to_json) if json?
      states.each { |state| stdout.puts "#{state.accessory.name} is ready#{state.accessory.address.try { |address| ": #{address}" }}" }
    end

    private def remove(accessory : Accessory) : Nil
      confirm("Take away #{accessory.name} on #{accessory.host}? Its volume #{accessory.volume} and its backups stay.", @yes)
      Schedule.new(accessory).remove
      accessory.script(%(if docker container inspect "$container" >/dev/null 2>&1; then docker stop --time 120 "$container" >/dev/null; docker rm --volumes "$container" >/dev/null; fi)) if accessory.is_a?(ServerAccessory)
      answer({ok: true, name: accessory.name, volume: accessory.volume}, "#{accessory.name} is gone. Its data is still in the volume #{accessory.volume} on #{accessory.host}")
    end

    # --- backups

    private def save(accessories : Array(Accessory)) : Nil
      saved = accessories.map { |accessory| {name: accessory.name, backup: Backups.new(accessory).save.text} }
      return stdout.puts({ok: true, saved: saved}.to_json) if json?
      saved.each { |one| stdout.puts "#{one[:name]}: saved as #{one[:backup]}" }
    end

    private def restore(accessory : Accessory, wanted : String) : Nil
      backups = Backups.new(accessory)
      copy = backups.find(wanted)
      confirm("Replace the data of #{accessory.name} on #{accessory.host} with the backup #{copy.id}, made #{age(copy.id)} ago? The data of now is saved first.", @yes)
      before = backups.restore(copy)
      answer({ok: true, name: accessory.name, restored: copy.id.text, saved_before: before.try(&.text)},
        "#{accessory.name} has the data of #{copy.id}.#{" What was there is saved as #{before}" if before}")
    end

    private def verify(accessory : Accessory, wanted : String) : Nil
      backups = Backups.new(accessory)
      copy = backups.find(wanted)
      found = backups.verify(copy)
      answer({ok: true, name: accessory.name, backup: copy.id.text, found: found}, "#{accessory.name}: the backup #{copy.id} can be restored. It has #{found}")
    end

    private def answer(document, text : String) : Nil
      json? ? stdout.puts(document.to_json) : stdout.puts(text)
    end
  end
end
