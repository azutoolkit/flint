require "../spec_helper"
require "azu"
require "../../src/flint/dev"

private WAITING = "261230-120000-bbbb"
private LIVE    = "261229-120000-aaaa"
private OLD     = "261228-120000-cccc"

private def entry(id : String, status : String, committed = true, steps = [] of Flint::HistoryDocument::Step, lines : Array(String)? = nil)
  Flint::HistoryDocument::Entry.new(id: id, kind: "deploy", release: id, previous: nil, version: "4f2c1aa", by: "ada@laptop", status: status,
    reason: nil, gate: nil, committed: committed, at: 1_767_261_600_000_i64, steps: steps, lines: lines)
end

private def document(status = "waiting") : String
  failed = Flint::HistoryDocument::Target.new("web2", "failed", "<b>no space left</b>")
  steps = [Flint::HistoryDocument::Step.new("pull", "get the image", [Flint::HistoryDocument::Target.new("web1", "done", nil), failed])]
  Flint::HistoryDocument.new("shop", [entry(WAITING, status, committed: false, steps: steps, lines: ["pull web2 | full"]), entry(LIVE, "completed"), entry(OLD, "completed")]).to_json
end

# A `flint` that answers `history` from a file and writes down every other call, with its environment.
private def program(history : String = document, &)
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), MINIMAL)
    File.write(File.join(dir, "history.json"), history)
    fake = File.join(dir, "flint")
    File.write(fake, <<-SH, perm: 0o755)
      #!/bin/sh
      echo "$@" >> calls
      if [ "$1" = history ]; then cat history.json; exit; fi
      env > environment
      case "$*" in
        "preview list --json") echo '{"ok":true,"previews":[{"name":"pr-12","url":"https://pr-12.example.com","version":"4f2c1aa","running":true,"expires_at":"2027-01-06T12:00:00Z"}]}'; exit;;
        *dirty*|"preview up 7"*) exit 0;;
        *--plan) echo "Commit them, or pass --dirty"; exit 1;;
      esac
      echo "went $1"
      sleep 0.2
      exit 3
      SH
    yield Flint::Dev::Program.new(dir, fake), dir
  end
end

private def calls(dir : String) : Array(String)
  File.read_lines(File.join(dir, "calls"))
end

describe Flint::Dev do
  it "shows the newest deploy with its steps, the history, and what a person can do" do
    program do |flint, _|
      panel = Flint::Dev::DeploymentsPanel.new(flint)
      html = panel.render
      panel.count.should eq 1
      html.should contain "web2: failed"
      html.should contain "<li class='azd-flow-step' data-state='failed'" # though web1 is done
      html.should contain "&lt;b&gt;no space left&lt;/b&gt;"
      html.should contain "pull web2 | full"
      html.should match /data-run='promote' data-value='#{WAITING}'/
      html.should match /data-run='abort' data-value='#{WAITING}'/
      html.should match /data-run='rollback' data-value='#{OLD}'/
      html.should_not match /data-run='rollback' data-value='#{LIVE}'/
      html.should_not contain "data-run='resume'"
    end
    program(document("undoing")) { |flint, _| Flint::Dev::DeploymentsPanel.new(flint).render.should match /data-run='resume' data-value='#{WAITING}'/ }
  end

  it "follows a deploy that goes on, and says which step waits for a person" do
    target = ->(progress : String) { [Flint::HistoryDocument::Target.new("web1", progress, nil)] }
    steps = [Flint::HistoryDocument::Step.new("pull", "", target.call("done")), Flint::HistoryDocument::Step.new("gate", "", target.call("started")), Flint::HistoryDocument::Step.new("switch", "", target.call("pending"))]
    states = ->(status : String, gate : String?) do
      deploy = Flint::HistoryDocument::Entry.new(id: LIVE, kind: "deploy", release: LIVE, previous: nil, version: "4f2c1aa", by: "ada", status: status,
        reason: nil, gate: gate, committed: false, at: 1_767_261_600_000_i64, steps: steps, lines: nil)
      html = ""
      program(Flint::HistoryDocument.new("shop", [deploy]).to_json) { |flint, _| html = Flint::Dev::DeploymentsPanel.new(flint).render }
      {html.scan(/azd-flow-step' data-state='(\w+)'/).map(&.[1]), html[/data-moving='(\w+)'/, 1], html.includes?("waits for you")}
    end
    states.call("open", nil).should eq({["done", "running", "pending"], "true", false})
    states.call("waiting", "gate").should eq({["done", "warn", "pending"], "false", true})
  end

  it "runs flint for a button, one at a time, and shows how it went" do
    program do |flint, dir|
      panel = Flint::Dev::DeploymentsPanel.new(flint)
      panel.perform("resume", WAITING).should contain "flint deploy --resume #{WAITING}"
      expect_raises(Azu::Dev::Panel::Refused, "still runs") { panel.perform("rollback", OLD) }
      panel.render.should contain "running"
      until flint.last_run.try(&.exit_code)
        sleep 20.milliseconds
      end
      panel.render.should contain "went deploy"
      panel.render.should contain "failed"
      calls(dir).should contain "deploy --resume #{WAITING}"
    end
  end

  it "takes nothing but the id of a deploy" do
    program do |flint, dir|
      panel = Flint::Dev::DeploymentsPanel.new(flint)
      ["--yes", "", "#{OLD}\n", "../x"].each { |value| expect_raises(Azu::Dev::Panel::Refused) { panel.perform("rollback", value) } }
      expect_raises(Azu::Dev::Panel::Refused) { panel.perform("setup", OLD) }
      File.exists?(File.join(dir, "calls")).should be_false
    end
  end

  it "deploys a preview only as it was planned, and lists those on the server" do
    program do |flint, dir|
      panel = Flint::Dev::DeploymentsPanel.new(flint)
      wait = -> { while flint.last_run.try(&.running?) || flint.asking?
        sleep 20.milliseconds
      end }
      expect_raises(Azu::Dev::Panel::Refused, "Plan the preview first") { panel.perform("preview-up", "12") }
      panel.perform("preview-plan", "12")
      wait.call
      expect_raises(Azu::Dev::Panel::Refused, "Plan the preview first") { panel.perform("preview-up", "12") } # the plan failed
      panel.render.should match /data-run='preview-plan-dirty' data-value='12'/
      panel.perform("preview-plan-dirty", "12")
      wait.call
      panel.render.should match /data-run='preview-up' data-value='12' data-confirm=/
      expect_raises(Azu::Dev::Panel::Refused, "not what was planned") { panel.perform("preview-up", "13") }
      calls(dir).should_not contain "preview list --json"
      panel.perform("preview-up", "12").should contain "flint preview up 12 --dirty"
      wait.call
      expect_raises(Azu::Dev::Panel::Refused, "Plan the preview first") { panel.perform("preview-up", "12") }
      html = panel.render
      html.should contain "href='https://pr-12.example.com'"
      html.should match /data-run='preview-down' data-value='pr-12' data-confirm='Take the preview pr-12 away/
      calls(dir).reject("history --json").should eq ["preview up 12 --plan", "preview up 12 --plan --dirty", "preview up 12 --dirty", "preview list --json"]
    end
  end

  it "takes no option for the name of a preview, and starts nothing while the page is drawn" do
    program do |flint, dir|
      panel = Flint::Dev::DeploymentsPanel.new(flint)
      ["--yes", "", "a b", "A", "x\n", "-"].each { |value| expect_raises(Azu::Dev::Panel::Refused, "no name") { panel.perform("preview-down", value) } }
      panel.render
      calls(dir).should eq ["history --json"]
    end
  end

  # The app loaded `.env`, and flint takes a secret from its environment first.
  it "does not hand the app's own settings to flint" do
    ENV["DATABASE_URL"] = "sqlite3://./development.db"
    program do |flint, dir|
      flint.start(["promote", WAITING])
      until flint.last_run.try(&.exit_code)
        sleep 20.milliseconds
      end
      environment = File.read(File.join(dir, "environment"))
      environment.should contain "PATH="
      environment.should_not contain "DATABASE_URL"
    end
  ensure
    ENV.delete("DATABASE_URL")
  end

  it "asks flint again only when something changed" do
    program do |flint, dir|
      3.times { flint.history }
      calls(dir).size.should eq 1
      Dir.mkdir_p(File.join(dir, ".flint"))
      File.write(File.join(dir, ".flint/state.db-wal"), "x")
      flint.history
      calls(dir).size.should eq 2
    end
  end

  it "says what is missing" do
    with_dir do |dir|
      Flint::Dev::DeploymentsPanel.new(Flint::Dev::Program.new(dir, "flint")).render.should contain "There is no deploy.yml"
      File.write(File.join(dir, "deploy.yml"), MINIMAL)
      Flint::Dev::DeploymentsPanel.new(Flint::Dev::Program.new(dir, "/no/such/flint")).render.should contain "is not installed"
    end
    program(%({"v":2})) { |flint, _| Flint::Dev::DeploymentsPanel.new(flint).render.should contain "older than" }
    program("") { |flint, dir| File.write(File.join(dir, "flint"), "#!/bin/sh\necho '{\"ok\":false,\"error\":\"deploy.yml: no\"}'; exit 1\n"); Flint::Dev::DeploymentsPanel.new(flint).render.should contain "deploy.yml: no" }
  end

  it "sends the deploys to azu dev, and connects again when it comes back" do
    program do |flint, dir|
      path = File.join(dir, "t.sock")
      Flint::Dev::Telemetry.send(nil, path, flint).should be_nil
      server = UNIXServer.new(path)
      socket = Flint::Dev::Telemetry.send(nil, path, flint)
      line = JSON.parse(server.accept.gets.to_s)
      line["stream"].should eq "deploy"
      line["deploy"]["recent"][0]["id"].should eq WAITING
      socket.should_not be_nil
    ensure
      server.try(&.close)
    end
  end
end
