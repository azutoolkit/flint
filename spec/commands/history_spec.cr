require "../spec_helper"

private alias Kind = Flint::Saga::Event::Kind

private def plan(id : String, gate = false) : Flint::Plan
  yaml = MINIMAL + "\n" + "deploy: { canary_gate: #{gate} }"
  Flint::Plan.new(id: id, kind: Flint::Plan::Kind::Deploy, release: id, version: "4f2c1aa", by: "ada@laptop", platform: "linux/amd64", config: Flint::Config.parse(yaml))
end

# Two deploys: one that is live, and a newer one that a full disk stopped.
private def checkout(&)
  with_dir do |dir|
    file = File.join(dir, "deploy.yml")
    File.write(file, MINIMAL)
    store = Flint::Saga::Store.new(File.join(dir, ".flint/state.db"))
    old = plan("261229-120000-aaaa")
    store.create(old.id, "shop", old.to_json, Time.utc(2026, 12, 29))
    store.journal(old.id).tap do |journal|
      journal.append(Kind::Done, "swap", "10.0.0.1")
      journal.append(Kind::Committed)
      journal.append(Kind::Closed, detail: "completed")
    end
    store.log(old.id, "build", "local", "an old line")
    fresh = plan("261230-120000-bbbb", gate: true)
    store.create(fresh.id, "shop", fresh.to_json, Time.utc(2026, 12, 30))
    store.journal(fresh.id).tap do |journal|
      journal.append(Kind::Done, "lock", "10.0.0.1")
      journal.append(Kind::Failed, "pull", "10.0.0.1", "no space left")
      journal.append(Kind::TurnedBack, detail: "pull on 10.0.0.1: no space left")
    end
    store.log(fresh.id, "pull", "10.0.0.1", "a line")
    store.close
    yield file
  end
end

private def history(file : String, limit = 20) : JSON::Any
  JSON.parse(run_flint("history", "--config", file, "--json", "--limit", limit.to_s)[1])
end

describe "flint history" do
  it "says what each deploy came to, newest first, and which release serves" do
    checkout do |file|
      document = history(file)
      document["service"].should eq "shop"
      document["serving"].should eq "261229-120000-aaaa"
      document["recent"].as_a.map(&.["status"].as_s).should eq %w[undoing completed]
      document["recent"][0]["reason"].should eq "pull on 10.0.0.1: no space left"
      document["recent"][0]["lines"].should eq ["pull 10.0.0.1 | a line"]
      document["recent"][1]["lines"]?.should be_nil
      history(file, limit: 1)["recent"].size.should eq 1
    end
  end

  it "has every step of the plan, also the ones that did not come up" do
    checkout do |file|
      steps = history(file)["recent"][0]["steps"].as_a.to_h { |step| {step["id"].as_s, step["targets"][0]} }
      steps["lock"]["progress"].should eq "done"
      steps["pull"]["progress"].should eq "failed"
      steps["pull"]["error"].should eq "no space left"
      steps["swap"]["progress"].should eq "pending"
      steps["gate"]["progress"].should eq "pending"
    end
  end

  it "shows one deploy in words" do
    checkout do |file|
      _, output, _ = run_flint("history", "261230-120000-bbbb", "--config", file)
      output.should contain "Deploy 261230-120000-bbbb by ada@laptop: undoing"
      output.should match /pull\s+10\.0\.0\.1\s+failed\s+no space left/
      output.should contain "pull 10.0.0.1 | a line"
      run_flint("history", "261230-120000-zzzz", "--config", file)[0].should eq 1
      run_flint("history", "--limit", "0", "--config", file)[0].should eq 2
    end
  end

  it "makes no database where nothing was deployed" do
    with_dir do |dir|
      file = File.join(dir, "deploy.yml")
      File.write(file, MINIMAL)
      history(file)["recent"].as_a.should be_empty
      File.exists?(File.join(dir, ".flint/state.db")).should be_false
    end
  end
end
