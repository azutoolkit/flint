require "./saga_mirror"
require "./steps/steps"
require "../saga/engine"

module Flint
  # One saga from its plan to its end: the journal here, its copy on the primary host, and the engine.
  class Deployment
    # Hears what happens while the saga runs.
    abstract class Observer
      abstract def begin(plan : Plan, steps : Array(Saga::Step), state : Saga::State) : Nil
      abstract def event(event : Saga::Event) : Nil
      abstract def line(step : String, target : String, text : String) : Nil
      abstract def warn(text : String) : Nil
      # Nothing more comes, however it ended.
      abstract def finish : Nil
    end

    getter plan : Plan
    getter steps : Array(Saga::Step)
    getter journal : Saga::Journal

    def self.start(plan : Plan, context : Context, store : Saga::Store, mirror : SagaMirror) : Deployment
      new(store.create(plan.id, plan.config.service, plan.to_json, plan.created_at), context, store, mirror)
    end

    def initialize(@entry : Saga::Store::Entry, @context : Context, @store : Saga::Store, @mirror : SagaMirror)
      @plan = @context.plan
      @steps = Steps.for(@context)
      @journal = @store.journal(@entry.id)
      @mirrored = true
    end

    def state : Saga::State
      journal.state
    end

    # Runs the saga as far as it goes. The block can act on it first: promote or abort.
    def run(observer : Observer, & : Saga::Engine -> Nil) : Saga::Status
      @mirror.claim(@entry.id, Planner.who)
      begin
        journal.on_event { |event| record(event, observer) }
        engine = engine(observer)
        observer.begin(plan, steps, state)
        done = beat
        yield engine
        engine.run
      ensure
        observer.finish
        done.try(&.close)
        @mirror.leave(@entry.id) rescue nil
      end
    rescue ex : Saga::Journal::Broken
      raise Error.new("#{ex.message}. Nothing is lost: `flint deploy --resume #{@entry.id}` goes on from here")
    end

    def run(observer : Observer) : Saga::Status
      run(observer) { }
    end

    # Stops at the next move, for Ctrl-C.
    def stop(reason : String) : Nil
      journal.stop(reason)
    end

    private def engine(observer : Observer) : Saga::Engine
      clean = ->(text : String) { @context.redact(text) }
      Saga::Engine.new(journal, steps, plan.config.deploy.parallel, clean: clean) do |step, target, text|
        @store.log(@entry.id, step, target, text)
        observer.line(step, target, text)
      end
    end

    # The copy is not needed to finish, so a deploy goes on without it.
    private def record(event : Saga::Event, observer : Observer) : Nil
      observer.event(event)
      @mirror.write(@entry, journal)
      @mirrored = true
    rescue ex : Saga::Unreachable | Transport::Failed
      observer.warn("The copy of the journal on #{plan.config.primary} is behind (#{ex.message}): until it can be written, only this machine can resume") if @mirrored
      @mirrored = false
    end

    # Keeps the claim fresh. Stops when another flint took the saga over, which it may once this one was away too long.
    private def beat : Channel(Nil)
      done = Channel(Nil).new
      spawn do
        loop do
          select
          when done.receive?
            break
          when timeout(SagaMirror::BEAT)
            @mirror.claim(@entry.id, Planner.who)
          end
        rescue Saga::Unreachable | Transport::Failed
          next
        rescue ex : Flint::Error
          stop(ex.message.to_s)
          break
        end
      end
      done
    end
  end
end
