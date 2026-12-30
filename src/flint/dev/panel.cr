require "azu/dev"
require "./program"

module Flint::Dev
  # The tab Deployments of `/dev-dashboard`.
  class DeploymentsPanel < Azu::Dev::Panel
    alias Entry = HistoryDocument::Entry

    ID = /\A\d{6}-\d{6}-[a-z0-9]{4}\z/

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
      last_command
      return empty_state("Nothing is deployed yet", "Run `flint deploy` in a terminal.", "send") if history.recent.empty?
      newest(history, history.recent.first)
      releases(history)
    rescue ex : Program::Failed
      empty_state "No deployments to show", ex.message.to_s, "alert"
    end

    def perform(action : String, value : String) : String
      words = COMMANDS[action]? || return super
      raise Refused.new("#{value.inspect} is not the id of a deploy") unless value.matches?(ID)
      @program.start(words + [value])
      "Started `flint #{words.join(' ')} #{value}`"
    rescue ex : Program::Failed
      raise Refused.new(ex.message)
    end

    private def last_command : Nil
      return unless run = @program.last_run
      state = run.running? ? {Status::Idle, "running"} : run.exit_code == 0 ? {Status::Good, "done"} : {Status::Bad, "failed"}
      card "flint #{run.words.join(' ')}", "terminal" do
        paragraph { badge(*state) }
        said = @program.output
        code_block said, "the output" unless said.empty?
      end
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

    private def decisions(entry : Entry) : Nil
      id = entry.id
      if entry.status == "waiting"
        action_button "Promote", "promote", id, confirm: "Send everyone to #{entry.release}?"
        action_button "Abort", "abort", id, confirm: "Undo #{id}? #{entry.previous || "Nothing"} serves afterwards."
      elsif !entry.settled? && !@program.last_run.try(&.running?)
        action_button "Go on", "resume", id, confirm: "Go on with #{id}? If flint still works on it elsewhere, this one stops at once."
      end
    end

    private def steps(entry : Entry) : Nil
      data_table "Steps of #{entry.id}", ["Step", "What it does", "Where"] do
        entry.steps.each_with_index(1) do |step, number|
          tr do
            td "#{number}. #{step.id}", class: "azd-mono"
            td step.effect, class: "azd-wrap"
            td class: "azd-wrap" do
              step.targets.each do |target|
                badge progress(target.progress), "#{target.host}: #{words(target.progress)}"
                target.error.try { |error| paragraph error }
              end
            end
          end
        end
      end
    end

    private def releases(history : HistoryDocument) : Nil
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
