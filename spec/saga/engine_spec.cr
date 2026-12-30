require "../spec_helper"
require "../support/world"

private alias Status = Flint::Saga::Status
private alias Journal = Flint::Saga::Journal

private def memory(events = [] of Flint::Saga::Event) : Journal
  Journal.new(events) { }
end

# Runs a deploy that dies around its `at`-th journal write, `before` or after the event is stored, again and again
# from what was stored until it ends. Answers the status and how often it died.
private def run_with_crash(world : World, at : Int32, before : Bool, gate = false, detects = true) : {Status, Bool}
  stored = [] of Flint::Saga::Event
  died = false
  loop do
    journal = Journal.new(stored.dup) do |event|
      if !died && event.number == at
        died = true
        stored << event unless before
        raise Journal::Broken.new("power cut")
      end
      raise Journal::Broken.new("dead") if died && event.number <= at && stored.size >= event.number
      stored << event
    end
    begin
      machine = engine(journal, deploy_steps(world, gate, detects))
      status = machine.run
      if status.waiting?
        machine.promote("ada")
        status = machine.run
      end
      return {status, died}
    rescue Journal::Broken
      # The process is gone; the next turn of the loop is `--resume`.
    end
  end
end

describe Flint::Saga::Engine do
  it "does every step once on every target and closes" do
    world = World.new
    journal = memory
    engine(journal, deploy_steps(world)).run.should eq Status::Completed
    world.runs.values.uniq!.should eq [1]
    world.facts.size.should eq 12
    journal.state.committed?.should be_true
    engine(memory(journal.events), deploy_steps(world)).run.should eq Status::Completed
    world.runs.values.uniq!.should eq [1]
  end

  describe "after a crash at any journal write" do
    {true, false}.each do |gate|
      it "ends where an uninterrupted deploy ends#{", through a gate" if gate}, repeating nothing that can be seen" do
        reference = World.new
        whole = memory
        machine = engine(whole, deploy_steps(reference, gate))
        if machine.run.waiting?
          machine.promote("ada")
          machine.run
        end
        whole.events.size.should be > 25
        (1..whole.events.size).each do |at|
          {true, false}.each do |before|
            world = World.new
            status, died = run_with_crash(world, at, before, gate)
            died.should be_true
            status.should eq Status::Completed
            world.facts.should eq reference.facts
            world.runs.values.uniq!.should eq [1]
          end
        end
      end
    end

    it "repeats at most the steps in doubt when a step cannot tell whether it happened" do
      (1..29).each do |at|
        world = World.new
        status, _ = run_with_crash(world, at, true, detects: false)
        status.should eq Status::Completed
        world.runs.values.max.should be <= 2
        world.runs.values.count(2).should be <= 2
      end
    end
  end

  describe "when a step fails" do
    failing = %w[lock@a lock@b build@local boot@a boot@b migrate@a swap@a swap@b]
    failing.each do |key|
      it "undoes everything before the commit when #{key} fails, newest first" do
        world = World.new
        world.fail_at = key
        journal = memory
        engine(journal, deploy_steps(world)).run.should eq Status::Undone
        world.facts.reject { |fact| fact.starts_with?("build") || fact.starts_with?("migrate") }.should be_empty
        world.undone.should contain key unless key.starts_with?("build") || key.starts_with?("migrate")
        order = world.undone.map(&.split('@').first).uniq!
        order.should eq %w[swap boot lock].select { |step| order.includes?(step) }
        journal.state.reason.to_s.should contain "broken"
      end
    end

    it "undoes it all the same when it also crashes at any write on the way" do
      whole = memory
      reference = World.new
      reference.fail_at = "swap@b"
      engine(whole, deploy_steps(reference)).run.should eq Status::Undone
      (1..whole.events.size).each do |at|
        {true, false}.each do |before|
          world = World.new
          world.fail_at = "swap@b"
          status, _ = run_with_crash(world, at, before)
          # A crash right after the failing effect leaves it in place, and the resume finds it done.
          status.should be_a(Status)
          status.closed?.should be_true
          world.facts.any?(&.starts_with?("lock")).should eq status.completed?
        end
      end
    end

    it "does not undo what serves when undoing the swap fails, and keeps the lock" do
      world = World.new
      world.fail_at = "swap@a"
      world.fail_undo_at = "swap@b"
      journal = memory
      steps = deploy_steps(world)
      engine(journal, steps).run.should eq Status::UndoIncomplete
      world.facts.should contain "boot@b"
      world.facts.should contain "lock@a"
      world.facts.should contain "lock@b"
      world.facts.should_not contain "boot@a"

      world.fail_undo_at = nil
      engine(memory(journal.events), steps).run.should eq Status::Undone
      world.facts.select(&.matches?(/swap|boot|lock/)).should be_empty
    end

    it "never undoes after the commit" do
      world = World.new
      world.fail_at = "drain@a"
      journal = memory
      engine(journal, deploy_steps(world)).run.should eq Status::Unfinished
      world.undone.should be_empty
      expect_raises(Flint::Error, "already live") { engine(journal, deploy_steps(world)).abort("no") }
      world.fail_at = nil
      world.facts.delete("drain@a")
      engine(journal, deploy_steps(world)).run.should eq Status::Completed
      world.runs["swap@a"].should eq 1
    end

    it "treats a bug in a step as a failure" do
      steps = deploy_steps(World.new)
      steps.insert(3, BuggyStep.new("buggy", ["a"]))
      journal = memory
      engine(journal, steps).run.should eq Status::Undone
      journal.state.reason.to_s.should contain "IndexError"
    end
  end

  describe "when a host cannot be reached" do
    it "stops before the swap and goes on from that host" do
      world = World.new
      world.unreachable << "boot@b"
      journal = memory
      engine(journal, deploy_steps(world)).run.should eq Status::Interrupted
      world.undone.should be_empty
      world.unreachable.clear
      engine(memory(journal.events), deploy_steps(world)).run.should eq Status::Completed
      world.runs.values.uniq!.should eq [1]
    end

    it "turns back during the swap, so both hosts serve the old release" do
      world = World.new
      world.unreachable << "swap@b"
      engine(memory, deploy_steps(world)).run.should eq Status::Undone
      world.undone.first.should eq "swap@a"
      world.facts.any?(&.starts_with?("swap")).should be_false
    end

    it "tries again before it gives up" do
      world = World.new
      world.unreachable << "boot@b"
      tries = 0
      pause = ->(_attempt : Int32) { tries += 1; world.unreachable.clear; nil }
      Flint::Saga::Engine.new(memory, deploy_steps(world), 10, pause) { |_, _, _| }.run.should eq Status::Completed
      tries.should eq 1
    end
  end

  describe "at a gate" do
    it "waits, and goes on or back when told" do
      world = World.new
      journal = memory
      engine(journal, deploy_steps(world, gate: true)).run.should eq Status::Waiting
      world.facts.any?(&.starts_with?("swap")).should be_false
      engine(memory(journal.events), deploy_steps(world, gate: true)).run.should eq Status::Waiting

      back = memory(journal.events.dup)
      machine = engine(back, deploy_steps(world, gate: true))
      machine.abort("looks wrong")
      machine.run.should eq Status::Undone
      back.state.reason.should eq "looks wrong"
      expect_raises(Flint::Error, "not waiting") { machine.promote("ada") }
    end
  end
end

class BuggyStep < Flint::Saga::Step
  def run(target : String, log : Log) : Nil
    raise IndexError.new
  end

  def effect : String
    ""
  end
end
