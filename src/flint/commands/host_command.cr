require "./base"
require "../deploy/planner"
require "../deploy/progress"
require "../config/workdir"
require "../preview"

module Flint::Commands
  # A command that talks to the hosts of deploy.yml.
  abstract class HostCommand < Base
    # Replaced in specs.
    property connect : Proc(Config, Transport) = ->(config : Config) { SSHTransport.new(config.ssh).as(Transport) }
    @config : Config?
    @preview : String?
    @transport : Transport?
    @store : Saga::Store?

    protected def options(parser : OptionParser) : Nil
      config_option(parser)
    end

    # Work with `config`, `transport` and `store` in here; they are closed afterwards.
    abstract def work : Nil

    def execute : Nil
      work
    ensure
      @transport.try(&.close)
      @store.try(&.close)
      @config = @transport = @store = nil
    end

    protected def config : Config
      @config ||= load
    end

    private def load : Config
      app = Config.load(@config_path)
      Workdir.ignore(dir)
      @preview.try { |name| Preview.new(app, Preview.name(name)).config } || app
    end

    # For a command that also works on a preview.
    protected def preview_option(parser : OptionParser) : Nil
      parser.on("--preview NAME", "The preview of this name, or of the pull request with this number") { |name| @preview = name }
    end

    # The app's directory: where deploy.yml is.
    protected def dir : String
      File.dirname(File.expand_path(@config_path))
    end

    protected def transport : Transport
      @transport ||= connect.call(config)
    end

    protected def store : Saga::Store
      @store ||= Saga::Store.new(File.join(dir, Saga::Store::PATH)).tap { Workdir.ignore(dir) }
    end

    protected def secrets(config : Config = self.config) : Secrets
      Secrets.new(config.secrets, dir: dir)
    end

    protected def context(plan : Plan) : Context
      Context.new(plan, transport, secrets(plan.config), dir)
    end

    protected def mirror : SagaMirror
      SagaMirror.new(transport, config.primary, config.service)
    end

    protected def table(rows : Array(Array(String)), io : IO = stdout) : Nil
      return if rows.empty?
      widths = rows.transpose.map(&.max_of(&.size))
      rows.each { |row| io.puts "  #{row.zip(widths).map { |cell, width| cell.ljust(width) }.join("  ")}".rstrip }
    end
  end

  # A command that runs a saga, or goes on with one.
  abstract class SagaCommand < HostCommand
    @verbose = false

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("-v", "--verbose", "Show everything the steps print") { @verbose = true }
    end

    protected def open(plan : Plan) : Deployment
      Deployment.start(plan, context(plan), store, mirror)
    end

    # The saga by its id, or the one that holds the lock; brought up to date from its copy on the primary host.
    protected def reopen(id : String?) : Deployment
      id ||= holder || raise Error.new("No deploy of #{config.service} is open")
      if copy = mirror.read(id)
        store.import(copy.id, copy.service, copy.plan, copy.created_at, copy.events)
      end
      entry = store.find?(id)
      raise Error.new("There is no deploy #{id} of #{config.service}") unless entry && entry.service == config.service
      Deployment.new(entry, context(Plan.from_json(entry.plan)), store, mirror)
    end

    private def holder : String?
      HostFacts.ask(transport, config.primary, config.service).lock.try(&.split(' ').first)
    end

    # Runs the saga, shows it, and turns how it ended into the command's answer.
    # `again` is the command that goes on with it, when that is not `flint deploy --resume`.
    protected def carry_out(deployment : Deployment, again : String? = nil, & : Saga::Engine -> Nil) : Nil
      stop_on_signals(deployment)
      status = deployment.run(Progress.for(stderr, @verbose)) { |engine| yield engine }
      answer = Outcome.new(name, deployment, status, again)
      raise Unsuccessful.new(answer) unless answer.ok?
      json? ? stdout.puts(answer.to_json) : stdout.puts(answer.text)
    end

    protected def carry_out(deployment : Deployment, again : String? = nil) : Nil
      carry_out(deployment, again) { }
    end

    protected def failure(error : Flint::Error)
      return error.outcome if error.is_a?(Unsuccessful)
      super
    end

    private def stop_on_signals(deployment : Deployment) : Nil
      asked = false
      {Signal::INT, Signal::TERM, Signal::HUP}.each do |signal|
        signal.trap do
          exit 130 if asked
          asked = true
          deployment.stop("Stopped by a signal")
        end
      end
    end
  end

  class Unsuccessful < Flint::Error
    getter outcome : Outcome

    def initialize(@outcome : Outcome)
      super(@outcome.text)
    end
  end

  # How a saga ended, for people and for `--json`.
  struct Outcome
    include JSON::Serializable

    record Problem, step : String, target : String, message : String do
      include JSON::Serializable
    end

    getter? ok : Bool
    getter command : String
    getter id : String
    getter kind : Plan::Kind
    getter service : String
    getter release : String
    getter previous : String?
    getter version : String
    getter status : Saga::Status
    getter reason : String?
    getter problems : Array(Problem)
    getter url : String?
    getter canary_url : String?
    @[JSON::Field(ignore: true)]
    @again : String?

    def initialize(@command : String, deployment : Deployment, @status : Saga::Status, @again : String? = nil)
      plan, state = deployment.plan, deployment.state
      @ok = status.completed? || status.waiting? || status.unfinished?
      @id, @kind, @service, @release = plan.id, plan.kind, plan.config.service, plan.release
      @previous, @version, @reason = plan.previous, plan.version, state.reason
      @problems = state.errors.map { |(step, target), message| Problem.new(step, target, message) }
      if proxy = plan.config.proxy
        scheme = proxy.tls.https? ? "https" : "http"
        @url = "#{scheme}://#{proxy.host}"
        @canary_url = "#{scheme}://#{proxy.canary_host}" if status.waiting?
      end
    end

    # Failing was what the person asked for.
    def as_wanted : Outcome
      copy = self
      copy.ok = true
      copy
    end

    protected setter ok

    def text : String
      now = previous.try { |release| "#{release} still serves" } || "Nothing was running before, and nothing is now"
      resume = @again || "flint deploy --resume #{id}"
      case status
      in .completed?       then "#{release} is live#{" at #{url}" if url}"
      in .waiting?         then "#{release} waits at the canary gate, at #{canary_url}.\n`flint promote #{id}` sends everyone to it; `flint abort #{id}` takes it away"
      in .unfinished?      then "#{release} is live#{" at #{url}" if url}, but tidying up did not finish: #{summary}.\n`#{resume}` tries again"
      in .interrupted?     then "Stopped: #{summary}. #{now}.\n`#{resume}` goes on#{"; `flint abort #{id}` undoes what was done" unless @again}"
      in .undone?          then "Undone. #{now}.\nThe reason: #{reason}"
      in .undo_incomplete? then "The deploy failed and could not be undone everywhere: #{summary}.\nThe reason it failed: #{reason}\n#{service} stays locked. Look at these hosts, then `#{resume}` undoes the rest"
      in .running?         then "#{id} is running"
      end
    end

    private def summary : String
      problems.map { |problem| "#{problem.step} on #{problem.target}: #{problem.message}" }.join("; ")
    end
  end
end
