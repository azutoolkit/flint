require "../spec_helper"
require "../support/world"

describe Flint::Saga::Store do
  it "keeps a saga that another process can go on with" do
    with_dir do |dir|
      path = File.join(dir, "state", "state.db")
      store = Flint::Saga::Store.new(path)
      store.create("d1", "shop", %({"v":1}))
      world = World.new
      engine(store.journal("d1"), deploy_steps(world, gate: true)).run.waiting?.should be_true
      store.log("d1", "boot", "a", "pulled")
      store.close

      again = Flint::Saga::Store.new(path)
      again.find?("d1").try(&.plan).should eq %({"v":1})
      again.lines("d1").map(&.text).should eq ["pulled"]
      machine = engine(again.journal("d1"), deploy_steps(world, gate: true))
      machine.promote("ada")
      machine.run.completed?.should be_true
      world.runs.values.uniq!.should eq [1]
      again.events("d1").map(&.number).should eq (1..again.events("d1").size).to_a
      again.close
    end
  end

  it "stops the second of two processes that write one journal" do
    with_dir do |dir|
      store = Flint::Saga::Store.new(File.join(dir, "state.db"))
      store.create("d1", "shop", "{}")
      first, second = store.journal("d1"), store.journal("d1")
      first.append(Flint::Saga::Event::Kind::Committed)
      expect_raises(Flint::Saga::Journal::Broken) { second.append(Flint::Saga::Event::Kind::Committed) }
      store.close
    end
  end

  it "takes over the events it does not have from a copy" do
    with_dir do |dir|
      here = Flint::Saga::Store.new(File.join(dir, "here.db"))
      there = Flint::Saga::Store.new(File.join(dir, "there.db"))
      here.create("d1", "shop", "{}")
      engine(here.journal("d1"), deploy_steps(World.new)).run
      copy = here.events("d1")
      there.import("d1", "shop", "{}", Time.utc, copy.first(5))
      there.import("d1", "shop", "{}", Time.utc, copy)
      there.events("d1").should eq copy
      there.recent("shop").map(&.id).should eq ["d1"]
      [here, there].each(&.close)
    end
  end
end
