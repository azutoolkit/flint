require "./deployment"

module Flint
  # Shows a deploy as lines of text. On a terminal the last line is alive: the step that runs, for how long, and the
  # last thing it said.
  class Progress < Deployment::Observer
    FRAMES = %w[⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏]

    @steps = {} of String => Saga::Step
    @started = {} of String => Time::Instant
    @width = 0
    @state : Saga::State? = nil
    @running : String? = nil
    @said = ""
    @live = false
    @lock = Mutex.new

    def initialize(@io : IO, @tty : Bool = false, @verbose : Bool = false)
      @color = @tty && !ENV.has_key?("NO_COLOR")
    end

    def self.for(io : IO, verbose : Bool = false) : Progress
      new(io, io.is_a?(IO::FileDescriptor) && io.tty? && ENV["TERM"]? != "dumb", verbose)
    end

    def begin(plan : Plan, steps : Array(Saga::Step), state : Saga::State) : Nil
      steps.each { |step| @steps[step.id] = step }
      @width = steps.max_of(&.id.size)
      @state = state
      verb = plan.kind.rollback? ? "Rolling #{plan.config.service} back to #{plan.release}" : "Deploying #{plan.config.service} #{plan.release}"
      say "#{verb} (commit #{plan.version}#{", with uncommitted changes" if plan.dirty?})"
      return unless @tty
      @live = true
      spawn do
        frame = 0
        while @live
          draw(FRAMES[frame % FRAMES.size])
          frame += 1
          sleep 100.milliseconds
        end
      end
    end

    def event(event : Saga::Event) : Nil
      key = event.step
      case event.kind
      in .started?, .undo_started?
        @started[key] ||= Time.instant
        @running, @said = key, ""
      in .done?         then mark("✓", key, 32) if all?(key, &.done?)
      in .undone?       then mark("↩", key, 33, "undone") if all?(key) { |progress| progress.undone? || progress.pending? }
      in .failed?       then problem(event)
      in .unreachable?  then problem(event)
      in .undo_failed?  then problem(event, "could not be undone: ")
      in .gate_reached? then say "  … #{key}  #{@steps[key].effect}"
      in .gate_passed?  then say "  #{paint("✓", 32)} #{key}  promoted by #{event.detail}"
      in .turned_back?
        @started.clear
        say "Undoing, newest first"
      in .committed?, .closed?
      end
    end

    private def all?(key : String, & : Saga::State::Progress -> Bool) : Bool
      state = @state
      return false unless state
      @steps[key].targets.all? { |target| yield state.progress(key, target) }
    end

    private def mark(sign : String, key : String, color : Int32, word : String = "") : Nil
      spent = @started.delete(key).try { |start| (Time.instant - start).total_seconds } || 0.0
      @running = nil if @running == key
      say "  #{paint(sign, color)} #{key.ljust(@width)}  #{spent.round(1)}s #{word}".rstrip
    end

    private def problem(event : Saga::Event, prefix : String = "") : Nil
      place = event.target == Saga::Step::LOCAL ? "" : " on #{event.target}"
      first, *rest = event.detail.lines
      say "  #{paint("✗", 31)} #{event.step}#{place}: #{prefix}#{first}"
      rest.each { |line| say "      #{line}" }
    end

    def line(step : String, target : String, text : String) : Nil
      @said = text
      say "    #{step}#{" #{target}" unless target == Saga::Step::LOCAL} | #{text}" if @verbose
    end

    def warn(text : String) : Nil
      say "  #{paint("!", 33)} #{text}"
    end

    def finish : Nil
      @live = false
      clear
    end

    private def say(text : String) : Nil
      @lock.synchronize do
        clear
        @io.puts text
        @io.flush
      end
    end

    private def draw(frame : String) : Nil
      return unless key = @running
      spent = @started[key]?.try { |start| (Time.instant - start).total_seconds.to_i } || 0
      columns = (ENV["COLUMNS"]?.try(&.to_i?) || 80) - 1
      text = "  #{frame} #{key.ljust(@width)}  #{spent}s  #{@said.gsub(/\e\[[0-9;]*[A-Za-z]|[[:cntrl:]]/, "")}"
      @lock.synchronize do
        next unless @live
        clear
        @io.print text[0, columns]
        @io.flush
      end
    end

    private def clear : Nil
      @io.print "\r\e[K" if @tty
    end

    private def paint(text : String, color : Int32) : String
      @color ? "\e[#{color}m#{text}\e[0m" : text
    end
  end
end
