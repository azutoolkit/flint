require "azu/dev"
require "./program"

module Flint::Dev
  # The tab Deployments of `/dev-dashboard`.
  class DeploymentsPanel < Azu::Dev::Panel
    alias Entry = HistoryDocument::Entry

    ID = /\A\d{6}-\d{6}-[a-z0-9]{4}\z/

    TELLING = [Status::Good, Status::Idle, Status::Warn, Status::Bad]

    # As `flint preview` takes it.
    NAME = /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/

    COMMANDS = {
      "promote"  => %w[promote],
      "abort"    => %w[abort],
      "resume"   => %w[deploy --resume],
      "rollback" => %w[rollback],
    }

    def initialize(@program : Program = Program.instance)
    end

    # Deploys that wait for a person.
    def count : Int32
      @program.history.recent.count(&.status.==("waiting"))
    rescue Program::Failed
      0
    end

    def content : Nil
      history = @program.history
      parts = {"now" => {"Now", nil}, "deploys" => {"Deploys", history.recent.size}, "previews" => {"Previews", @program.previews.try(&.size)}} of String => {String, Int32?}
      part_tabs panel_id, parts do |part|
        case part
        when "now"     then now(history)
        when "deploys" then releases(history)
        else                previews
        end
      end
    rescue ex : Program::Failed
      empty_state "No deployments to show", ex.message.to_s, "alert"
    end

    def perform(action : String, value : String) : String
      return perform_preview(action, value) if action.starts_with?("preview")
      words = COMMANDS[action]? || return super
      raise Refused.new("#{value.inspect} is not the id of a deploy") unless value.matches?(ID)
      run(words + [value])
    rescue ex : Program::Failed
      raise Refused.new(ex.message)
    end

    # A preview goes up only as it was planned last, so that the person who confirms has seen what will be done.
    private def perform_preview(action : String, value : String) : String
      if action == "preview-list"
        @program.ask_previews
        return "Asking the server"
      end
      raise Refused.new("#{value.inspect} is no name for a preview: use the number of a pull request, or lower-case letters, digits and dashes") unless value.matches?(NAME)
      case action
      when "preview-plan"       then run(["preview", "up", value, "--plan"])
      when "preview-plan-dirty" then run(["preview", "up", value, "--plan", "--dirty"])
      when "preview-down"       then run(["preview", "down", value])
      when "preview-up"
        planned = ready_plan || raise Refused.new("Plan the preview first")
        raise Refused.new("#{value} is not what was planned last") unless planned[2] == value
        run(planned.reject("--plan"))
      else raise Refused.new("There is no action #{action.inspect}")
      end
    end

    private def run(words : Array(String)) : String
      @program.start(words)
      "Started `flint #{words.join(' ')}`"
    end

    private def last_run(preview : Bool) : Program::Run?
      @program.last_run.try { |run| run if (run.words.first == "preview") == preview }
    end

    # The words of the last command when it was a plan that can be carried out.
    private def ready_plan : Array(String)?
      last_run(preview: true).try { |run| run.words if run.exit_code == 0 && run.words.includes?("--plan") }
    end

    private def command(run : Program::Run) : Nil
      state = run.running? ? {Status::Idle, "running"} : run.exit_code == 0 ? {Status::Good, "done"} : {Status::Bad, "failed"}
      card "flint #{run.words.join(' ')}", "terminal" do
        paragraph { badge(*state) }
        said = @program.output
        code_block said, "the output" unless said.empty?
        next_step(run, said) unless run.running?
      end
    end

    # What a person can do after a plan.
    private def next_step(run : Program::Run, said : String) : Nil
      return unless run.words.includes?("--plan")
      name = run.words[2]
      if run.exit_code == 0
        action_button "Deploy the preview #{name}", "preview-up", name, confirm: "Deploy the preview #{name} as planned above?", primary: true
      elsif said.includes?("--dirty") && !run.words.includes?("--dirty")
        action_button "Plan it with the uncommitted changes", "preview-plan-dirty", name
      end
    end

    private def now(history : HistoryDocument) : Nil
      last_run(preview: false).try { |run| command(run) }
      return empty_state("Nothing is deployed yet", "Run `flint deploy` in a terminal.", "send") if history.recent.empty?
      newest(history, history.recent.first)
    end

    private def newest(history : HistoryDocument, entry : Entry) : Nil
      card "#{entry.kind.capitalize} #{entry.id}", "send", meta: "by #{entry.by}" do
        facts do
          fact("State") { badge status(entry), words(entry.status) }
          fact "Commit", entry.version
          fact "Serving", history.serving || "nothing"
          entry.reason.try { |reason| fact "Turned back", reason }
        end
        decisions(entry)
        steps(entry)
        lines = entry.lines || [] of String
        code_block lines.join('\n'), "the output" unless lines.empty?
      end
    end

    private def previews : Nil
      card "Deploy a preview", "send", meta: "this commit, at an address of its own" do
        paragraph "It gets a database of its own. The plan is shown first, and nothing changes before you confirm it."
        action_field "Pull request number, or a name", "Show the plan", "preview-plan", placeholder: "12", pattern: "[a-z0-9]([a-z0-9-]*[a-z0-9])?"
      end
      last_run(preview: true).try { |run| command(run) }
      card "Previews on the server", "list", meta: @program.asking? ? "asking the server" : nil do
        action_button @program.previews ? "Ask again" : "Ask the server", "preview-list" unless @program.asking?
        @program.previews_error.try { |error| paragraph error, class: "azd-sql-error" }
        @program.previews.try { |found| found.empty? ? paragraph("There are no previews.") : preview_table(found) }
      end
    end

    private def preview_table(found : Array(Program::Preview)) : Nil
      data_table "Previews", ["Name", "Address", "Commit", "State", "Until", ""] do
        found.each do |one|
          tr data_filter: "#{one.name} #{one.url} #{one.version}" do
            td one.name, class: "azd-mono"
            td { one.url.matches?(/\Ahttps?:/) ? a(one.url, href: one.url, target: "_blank", rel: "noopener noreferrer") : text(one.url) }
            td one.version, class: "azd-mono"
            td { one.running ? badge(Status::Good, "running") : badge(Status::Bad, "not running") }
            td one.expires_at.to_local.to_s("%Y-%m-%d %H:%M")
            td { action_button "Take it away", "preview-down", one.name, confirm: "Take the preview #{one.name} away, with its database and all of its data?" }
          end
        end
      end
    end

    private def decisions(entry : Entry) : Nil
      id = entry.id
      if entry.status == "waiting"
        div class: "azd-toolbar" do
          action_button "Promote", "promote", id, confirm: "Send everyone to #{entry.release}?", primary: true
          action_button "Abort", "abort", id, confirm: "Undo #{id}? #{entry.previous || "Nothing"} serves afterwards."
        end
      elsif !entry.settled? && !@program.last_run.try(&.running?)
        action_button "Go on", "resume", id, confirm: "Go on with #{id}? If flint still works on it elsewhere, this one stops at once."
      end
    end

    private def steps(entry : Entry) : Nil
      # Between two steps nothing is started, and still it goes on
      workflow "deploy", "Steps of #{entry.id}", entry.steps.map { |step| flow_step(step, entry.gate) }, moving: !entry.settled?
    end

    # The host that is behind, or in trouble, says how far the step is.
    private def flow_step(step : HistoryDocument::Step, gate : String?) : FlowStep
      return FlowStep.new(step.id, step.effect, Status::Warn, "waits for you") if step.id == gate
      telling = step.targets.max_by? { |target| TELLING.index(progress(target.progress)) || 0 }.try(&.progress) || "pending"
      notes = step.targets.map do |target|
        {progress(target.progress), "#{target.host}: #{words(target.progress)}#{target.error.try { |error| " (#{error})" }}"}
      end
      running = step.targets.any?(&.progress.in?("started", "undoing"))
      FlowStep.new(step.id, step.effect, progress(telling), words(telling), notes, running: running)
    end

    private def releases(history : HistoryDocument) : Nil
      return empty_state("No deploys yet", "Each deploy and rollback is listed here.", "clock") if history.recent.empty?
      card "Deploys", "clock", meta: "newest first" do
        data_table "Deploys", ["Id", "Kind", "Release", "Commit", "By", "At", "State", ""] do
          history.recent.each do |entry|
            tr data_filter: "#{entry.id} #{entry.kind} #{entry.release} #{entry.version} #{entry.by} #{entry.status}" do
              td entry.id, class: "azd-mono"
              td entry.kind
              td entry.release, class: "azd-mono"
              td entry.version, class: "azd-mono"
              td entry.by
              td Time.unix_ms(entry.at).to_local.to_s("%Y-%m-%d %H:%M")
              td { badge status(entry), words(entry.status) }
              td { roll_back(history, entry) }
            end
          end
        end
      end
    end

    # A release that once went live and does not serve now. Whether its containers are still there flint finds out.
    private def roll_back(history : HistoryDocument, entry : Entry) : Nil
      return unless entry.kind == "deploy" && entry.committed && entry.release != history.serving
      action_button "Serve it again", "rollback", entry.release,
        confirm: "Send everyone to #{entry.release}? The database stays as it is."
    end

    private def words(name : String) : String
      name.tr("_", " ")
    end

    private def status(entry : Entry) : Status
      case entry.status
      when "completed"         then Status::Good
      when "undone", "undoing" then Status::Bad
      when "waiting"           then Status::Warn
      else                          Status::Idle
      end
    end

    private def progress(name : String) : Status
      case name
      when "done"                                 then Status::Good
      when "undone", "undoing"                    then Status::Warn
      when "failed", "unreachable", "undo_failed" then Status::Bad
      else                                             Status::Idle
      end
    end
  end
end
