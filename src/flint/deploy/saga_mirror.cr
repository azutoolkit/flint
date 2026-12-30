require "./context"
require "../saga/store"

module Flint
  # The copies of a service's sagas on its primary host. With them another machine, or a CI job that starts from
  # nothing, can resume a deploy, let one past its gate, or roll back to a release somebody else made.
  class SagaMirror
    # A saga as it is kept there: one line of JSON.
    struct Copy
      include JSON::Serializable
      getter v : Int32 = 1
      getter id : String
      getter service : String
      getter plan : String
      @[JSON::Field(converter: Time::EpochMillisConverter)]
      getter created_at : Time
      getter events : Array(Saga::Event)

      def initialize(entry : Saga::Store::Entry, @events : Array(Saga::Event))
        @id, @service, @plan, @created_at = entry.id, entry.service, entry.plan, entry.created_at
      end

      def state : Saga::State
        Saga::State.new(events)
      end
    end

    # A flint that did not report for this long is taken for dead.
    STALE = 30.seconds
    BEAT  = 10.seconds

    WRITE = <<-'SH'
      mkdir -p "$1"
      cat > "$1/$2.json.new"
      mv -f "$1/$2.json.new" "$1/$2.json"
      SH

    READ = %(if [ -e "$1/$2.json" ]; then cat "$1/$2.json"; fi)

    LIST = %(ls "$1" 2>/dev/null | grep '\\.json$' | sort -r | head -n "$2" | while read -r file; do cat "$1/$file"; echo; done)

    # Says "I am running this saga", and leaves with 9 when another flint said so just now.
    CLAIM = <<-'SH'
      mkdir -p "$1"
      now=$(date +%s); file=$1/$2.running
      if [ -e "$file" ]; then
        read -r at token who < "$file" || true
        if [ "$token" != "$3" ] && [ $((now - at)) -lt "$5" ]; then echo "$who"; exit 9; fi
      fi
      put "$file" "$now $3 $4
      "
      SH

    LEAVE = %(if read -r at token who < "$1/$2.running" && [ "$token" = "$3" ]; then rm -f "$1/$2.running"; fi)

    def initialize(@transport : Transport, @host : String, @service : String)
      @token = Random::Secure.hex(8)
      @written = 0
      @lock = Mutex.new
    end

    private def dir : String
      "#{Names.home(@service)}/sagas"
    end

    private def script(source : String, args : Array(String), input : String? = nil) : String
      @transport.run!(@host, Command.script(Context::PRELUDE + source, [dir] + args, input, 30.seconds))
    end

    # Copies the journal as it is now, unless a copy made meanwhile has everything already.
    def write(entry : Saga::Store::Entry, journal : Saga::Journal) : Nil
      number = journal.events.size
      @lock.synchronize do
        return if @written >= number
        events = journal.events.dup
        script(WRITE, [entry.id], Copy.new(entry, events).to_json)
        @written = events.size
      end
    end

    def read(id : String) : Copy?
      raise UsageError.new("#{id} is not the id of a release") unless id.matches?(Plan::ID)
      script(READ, [id]).presence.try { |text| Copy.from_json(text) }
    end

    # The newest first.
    def list(limit : Int32 = 20) : Array(Copy)
      script(LIST, [limit.to_s]).lines.reject(&.blank?).map { |line| Copy.from_json(line) }
    end

    # Raises when another flint is working on the saga.
    def claim(id : String, who : String) : Nil
      script(CLAIM, [id, @token, who, STALE.total_seconds.to_i.to_s])
    rescue ex : Transport::Failed
      raise ex unless ex.result.status == 9
      raise Error.new("#{ex.result.stdout.strip} is running #{id} right now")
    end

    def leave(id : String) : Nil
      script(LEAVE, [id, @token])
    end
  end
end
