require "../../src/flint"

# Hosts as a set of facts, and steps that change them, for the engine's specs. Every effect is counted, so a spec can
# tell a step that was repeated from one that was not.
class World
  getter facts = Set(String).new
  getter runs = Hash(String, Int32).new(0)
  getter undone = [] of String
  property fail_at : String? = nil
  property fail_undo_at : String? = nil
  getter unreachable = Set(String).new

  def fact(step : String, target : String) : String
    "#{step}@#{target}"
  end
end

class FakeStep < Flint::Saga::Step
  def initialize(@world : World, id : String, targets : Array(String), @undoable = true, @tidying = false,
                 @turn_back = false, @last = false, @detects = true)
    super(id, targets)
  end

  def run(target : String, log : Log) : Nil
    Fiber.yield
    key = @world.fact(id, target)
    raise Flint::Saga::Unreachable.new("no route to #{target}") if @world.unreachable.includes?(key)
    @world.runs[key] += 1
    @world.facts << key # part of a failing step happens too
    raise Flint::Error.new("broken") if @world.fail_at == key
    log.call("did #{key}")
  end

  def done?(target : String) : Bool
    @detects && @world.facts.includes?(@world.fact(id, target))
  end

  def undo(target : String, log : Log) : Nil
    key = @world.fact(id, target)
    raise Flint::Error.new("stuck") if @world.fail_undo_at == key
    @world.undone << key if @world.facts.delete(key)
  end

  def effect : String
    "does #{id}"
  end

  def undo_effect : String?
    "undoes #{id}" if @undoable
  end

  def tidying? : Bool
    @tidying
  end

  def turn_back_when_unreachable? : Bool
    @turn_back
  end

  def undone_last? : Bool
    @last
  end
end

HOSTS = %w[a b]

# The shape of a deploy.
def deploy_steps(world : World, gate = false, detects = true) : Array(Flint::Saga::Step)
  steps = [] of Flint::Saga::Step
  steps << FakeStep.new(world, "lock", HOSTS, last: true, detects: detects)
  steps << FakeStep.new(world, "build", ["local"], undoable: false, detects: detects)
  steps << FakeStep.new(world, "boot", HOSTS, detects: detects)
  steps << FakeStep.new(world, "migrate", ["a"], undoable: false, detects: detects)
  steps << Flint::Saga::Gate.new("gate", "waits") if gate
  steps << FakeStep.new(world, "swap", HOSTS, turn_back: true, detects: detects)
  steps << FakeStep.new(world, "drain", HOSTS, undoable: false, tidying: true, detects: detects)
  steps << FakeStep.new(world, "unlock", HOSTS, undoable: false, tidying: true, detects: detects)
  steps
end

NO_PAUSE = ->(_attempt : Int32) { }

def engine(journal : Flint::Saga::Journal, steps : Array(Flint::Saga::Step)) : Flint::Saga::Engine
  Flint::Saga::Engine.new(journal, steps, 10, NO_PAUSE) { |_, _, _| }
end
