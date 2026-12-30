require "./deploy/plan"

module Flint
  # Plans that wait for a person, in `.flint/plans`. Somebody who may not deploy, such as an agent, proposes one; a
  # person approves exactly that one; then it can be deployed once.
  class Proposals
    PLACE = ".flint/plans"
    # An approval is a decision about now.
    VALID = 1.hour
    KEPT  = 20

    struct Approval
      include JSON::Serializable
      # Of the plan as the person saw it.
      getter digest : String
      getter by : String
      @[JSON::Field(converter: Time::EpochMillisConverter)]
      getter at : Time

      def initialize(@digest : String, @by : String, @at : Time = Time.utc)
      end
    end

    def initialize(dir : String)
      @dir = File.join(dir, PLACE)
    end

    def add(plan : Plan) : Nil
      Dir.mkdir_p(@dir, 0o700)
      write(plan.id, "json", plan.to_json)
      ids.skip(KEPT).each { |old| %w[json approved used].each { |kind| File.delete?(path(old, kind)) } }
    end

    # The newest first.
    private def ids : Array(String)
      Dir.glob(File.join(@dir, "*.json")).map { |file| File.basename(file, ".json") }.select(&.matches?(Plan::ID)).sort!.reverse!
    end

    # Those nobody has decided on.
    def waiting : Array(String)
      ids.reject { |id| File.exists?(path(id, "approved")) || File.exists?(path(id, "used")) }
    end

    def find(id : String) : Plan
      raise UsageError.new("#{id.inspect} is not the id of a plan") unless id.matches?(Plan::ID)
      raise Error.new("There is no plan #{id} here. `flint deploy --propose` makes one") unless File.exists?(path(id, "json"))
      Plan.from_json(File.read(path(id, "json")))
    end

    def approve(plan : Plan, by : String) : Nil
      raise Error.new("#{plan.id} was deployed already") if File.exists?(path(plan.id, "used"))
      write(plan.id, "approved", Approval.new(plan.digest, by).to_json)
    end

    # The plan, when a person approved it as it is and lately.
    def approved(id : String) : Plan
      plan = find(id)
      raise Error.new("#{id} was deployed already. Propose a new one") if File.exists?(path(id, "used"))
      raise Error.new("Nobody has approved #{id} yet: a person runs `flint approve #{id}`") unless File.exists?(path(id, "approved"))
      approval = Approval.from_json(File.read(path(id, "approved")))
      raise Error.new("#{id} is not what was approved any more. Propose a new one") unless approval.digest == plan.digest
      raise Error.new("The approval of #{id} is older than an hour: a person runs `flint approve #{id}` again") if Time.utc - approval.at > VALID
      plan
    end

    # Uses the approval up. Of two that try at once, one succeeds.
    def use(plan : Plan) : Nil
      File.rename(path(plan.id, "approved"), path(plan.id, "used"))
    rescue File::Error
      raise Error.new("#{plan.id} was deployed already. Propose a new one")
    end

    private def path(id : String, kind : String) : String
      File.join(@dir, "#{id}.#{kind}")
    end

    private def write(id : String, kind : String, text : String) : Nil
      File.write("#{path(id, kind)}.new", text, perm: 0o600)
      File.rename("#{path(id, kind)}.new", path(id, kind))
    end
  end
end
