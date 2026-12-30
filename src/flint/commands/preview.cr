require "./deploy"
require "../preview_host"

module Flint::Commands
  class PreviewCommand < SagaCommand
    ACTIONS = %w[up down list]

    @plan_only = false
    @dirty = false

    def name : String
      "preview"
    end

    def summary : String
      "Put a pull request on a server of its own address, and take it away again"
    end

    def arguments : String
      "#{ACTIONS.join('|')} [NAME]"
    end

    def arity : Range(Int32, Int32)
      1..2
    end

    def notes : String
      <<-TEXT
        up NAME      Deploy this commit as the preview NAME, with a database of its own that stays until `down`
        down NAME    Take it away with all of its data. Fine when there is none
        list         The previews that are there, and until when
        NAME is the number of a pull request, or a word. A preview goes by itself when `preview.ttl` has passed since `up`.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("--plan", "up: show what would be done, and change nothing") { @plan_only = true }
      parser.on("--dirty", "up: go on although there are changes that are not committed") { @dirty = true }
    end

    def work : Nil
      action, wanted = positional[0], positional[1]?
      raise UsageError.new("There is no `flint preview #{action}`: use #{ACTIONS.join(", ")}") unless ACTIONS.includes?(action)
      raise UsageError.new("--plan and --dirty are for `flint preview up`") if (@plan_only || @dirty) && action != "up"
      if action == "list"
        raise UsageError.new("`flint preview list` takes no name") if wanted
        return list
      end
      name = Preview.name(wanted || raise UsageError.new("Name the preview: `flint preview #{action} 12` for the pull request 12"))
      action == "up" ? up(name) : down(name)
    end

    # --- up

    private def up(name : String) : Nil
      Workdir.check_git(dir)
      Workdir.check_image(dir, config.builder)
      declared = Declared.read(dir)
      preview = Preview.new(config, name, declared)
      raise Error.new("preview.host is not ready. Run `flint setup`") unless ready?(preview)
      secrets = preview.secrets(transport, dir)
      declared.check(preview.config, secrets)
      end_the_last(preview, secrets) unless @plan_only
      planner = Planner.new(preview.config, transport)
      plan = planner.deploy(Git.read(dir), secrets, @dirty)
      planner.notes.each { |note| stderr.puts "note: #{note}" }
      context = Context.new(plan, transport, secrets, dir)
      return show(preview, plan, context) if @plan_only
      host = PreviewHost.new(transport, config)
      host.prepare
      host.note(preview, plan.version)
      start(preview, secrets)
      carry_out(Deployment.start(plan, context, store, mirror(preview)), "flint preview up #{name}")
    end

    private def ready?(preview : Preview) : Bool
      HostFacts.ask(transport, preview.settings.host, preview.service).missing(proxied: true).empty?
    end

    private def mirror(preview : Preview) : SagaMirror
      SagaMirror.new(transport, preview.settings.host, preview.service)
    end

    # A CI job that was cancelled leaves a deploy half done. A preview has nobody to ask what should become of it: it is
    # undone, and this `up` starts over. One that runs now stops this one.
    private def end_the_last(preview : Preview, secrets : Secrets) : Nil
      held = HostFacts.ask(transport, preview.settings.host, preview.service).lock.try(&.split(' ').first)
      return if held.nil? || !held.matches?(Plan::ID)
      copy = mirror(preview).read(held) || raise Error.new("#{preview.service} is locked by #{held}, and nothing is known about that. `flint preview down #{preview.name}` starts from nothing")
      store.import(copy.id, copy.service, copy.plan, copy.created_at, copy.events)
      entry = store.find?(held) || raise Error.new("There is no deploy #{held}")
      stderr.puts "note: the deploy #{held} was cut off: it is brought to an end first"
      old = Deployment.new(entry, Context.new(Plan.from_json(entry.plan), transport, secrets, dir), store, mirror(preview))
      status = old.run(Progress.for(stderr, @verbose)) { |engine| engine.abort("cut off; `flint preview up` starts over") unless old.state.committed? }
      return if status.undone? || status.completed?
      raise Error.new("#{held} could not be brought to an end. `flint preview down #{preview.name}` starts from nothing")
    end

    private def start(preview : Preview, secrets : Secrets) : Nil
      preview.config.accessories.each_key do |name|
        state = AccessoryState.new(Accessory.for(name, preview.config, transport, secrets))
        state.obstacle.try { |problem| raise Error.new(problem) }
        stderr.puts "#{state.accessory.container}: started" if state.start
      end
    end

    private def show(preview : Preview, plan : Plan, context : Context) : Nil
      view = PlanView.new(plan, Steps.for(context))
      return view.print(stdout, true) if json?
      servers = preview.config.accessories.compact_map { |name, accessory| "#{preview.service}-#{name} (#{accessory.type})" unless accessory.type == "sqlite" }
      stdout.puts "#{preview.url}, on #{preview.settings.host}#{", with #{servers.join(", ")}" unless servers.empty?}\n\n"
      view.print(stdout, false)
    end

    # --- down and list

    private def down(name : String) : Nil
      service = Preview.service(config, name)
      gone = PreviewHost.new(transport, config).down(service)
      clean(service) if gone
      return stdout.puts({ok: true, preview: name, removed: gone}.to_json) if json?
      stdout.puts gone ? "The preview #{name} is gone, with its data" : "There is no preview #{name}"
    end

    # The images it left where they are built. A machine without Docker has none.
    private def clean(service : String) : Nil
      env = config.builder.host.try { |host| transport.docker(host) }
      list = Exec.run(["docker", "image", "ls", config.image, "--filter", "label=#{Names::LABEL_SERVICE}=#{service}", "--format", "{{.Repository}}:{{.Tag}}"], env: env)
      return unless list.success?
      list.stdout.each_line { |image| Exec.run(["docker", "image", "rm", image], env: env) }
    rescue File::NotFoundError | Error
    end

    private def list : Nil
      found = PreviewHost.new(transport, config).list
      if json?
        return stdout.puts({ok: true, previews: found.map { |one| {name: one.name, url: one.url, version: one.version, running: one.running > 0, expires_at: one.expires_at.to_rfc3339} }}.to_json)
      end
      return stdout.puts("There are no previews") if found.empty?
      table(found.map { |one| [one.name, one.url, one.version, one.running > 0 ? "running" : "NOT RUNNING", "until #{one.expires_at.to_s("%F %H:%M")} UTC"] })
    end
  end
end
