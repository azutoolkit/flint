require "../history_document"

module Flint::Dev
  # The `flint` program in the app's directory.
  class Program
    class Failed < Exception
    end

    # One command that a button started.
    class Run
      getter words : Array(String)
      # nil while it runs.
      property exit_code : Int32? = nil

      def initialize(@words : Array(String))
      end

      def running? : Bool
        exit_code.nil?
      end
    end

    # What flint gets of the app's environment. The app loads `.env`, and to flint a variable is the value of a secret:
    # the development database would become the one that is deployed. Secrets come from deploy.yml's `secrets` instead.
    PASSED = /\A(PATH|HOME|USER|LOGNAME|SHELL|LANG|LC_\w+|TZ|TMPDIR|XDG_\w+|SSH_AUTH_SOCK|DOCKER_\w+|SSL_CERT_\w+|(https?|no|all)_proxy)\z/i

    # The lines of output shown at most: a plan is shown whole.
    TAIL = 200

    # One preview as `flint preview list --json` has it.
    record Preview, name : String, url : String, version : String, running : Bool, expires_at : Time do
      include JSON::Serializable
    end

    private record PreviewList, previews : Array(Preview) do
      include JSON::Serializable
    end

    class_property instance : Program { new }

    getter last_run : Run? = nil
    @document : HistoryDocument? = nil
    @json = ""
    @seen : String? = nil
    @reading = Mutex.new

    # What the server said last; nil until it was asked. Asking takes a connection to it, so a page never does.
    getter previews : Array(Preview)? = nil
    # Why it could not be asked.
    getter previews_error : String? = nil
    getter? asking = false

    def initialize(@dir : String = Dir.current, @name : String = ENV["FLINT"]?.presence || "flint")
    end

    # What `flint history` says. It is asked again only when its database changed.
    def history : HistoryDocument
      @reading.synchronize do
        seen = stamp
        if (document = @document) && @seen == seen
          return document
        end
        raise Failed.new("There is no deploy.yml in #{@dir}: `flint init --azu` writes one") unless File.exists?(File.join(@dir, "deploy.yml"))
        @json = ask("history", "--json")
        @seen = seen
        @document = HistoryDocument.from_json(@json)
      end
    rescue JSON::ParseException
      raise Failed.new("This flint is older than the `flint/dev` of the app: install a newer one")
    end

    # The same as JSON.
    def history_json : String
      history
      @json
    end

    # Starts a command that changes something, one at a time. How it goes shows in `history` and `output`.
    def start(words : Array(String)) : Nil
      raise Failed.new("`flint #{last_run.try(&.words.join(' '))}` still runs") if last_run.try(&.running?)
      Dir.mkdir_p(File.dirname(log_path), 0o700)
      process = File.open(log_path, "w", perm: 0o600) do |log|
        # Not a pipe: writing to one fails once the app is gone.
        Process.new(@name, words, env: environment, clear_env: true, output: log, error: log, chdir: @dir)
      end
      @last_run = run = Run.new(words)
      spawn do
        run.exit_code = process.wait.exit_code? || -1
        ask_previews if words.first == "preview" && !words.includes?("--plan")
      end
    rescue File::Error
      raise Failed.new(missing)
    end

    # Asks for the previews in a fiber of its own.
    def ask_previews : Nil
      return if @asking
      @asking = true
      spawn do
        @previews = PreviewList.from_json(ask("preview", "list", "--json")).previews
        @previews_error = nil
      rescue ex : Failed | JSON::ParseException
        @previews_error = ex.message
      ensure
        @asking = false
      end
    end

    # The end of what the last command said.
    def output : String
      File.exists?(log_path) ? File.read_lines(log_path).last(TAIL).join('\n') : ""
    end

    private def ask(*words : String) : String
      output, error = IO::Memory.new, IO::Memory.new
      status = Process.run(@name, words.to_a, env: environment, clear_env: true, output: output, error: error, chdir: @dir)
      return output.to_s if status.success?
      said = JSON.parse(output.to_s)["error"].as_s rescue error.to_s.strip
      raise Failed.new(said.presence || "`flint #{words.join(' ')}` failed")
    rescue File::Error
      raise Failed.new(missing)
    end

    private def environment : Process::Env
      ENV.to_h.select { |name, _| name.matches?(PASSED) }
    end

    private def missing : String
      "The program `#{@name}` is not installed, or not on the PATH. The variable FLINT can name it"
    end

    private def log_path : String
      File.join(@dir, ".flint", "dashboard.log")
    end

    # SQLite writes to the second file first.
    private def stamp : String
      %w[deploy.yml .flint/state.db .flint/state.db-wal].join(' ') do |name|
        info = File.info?(File.join(@dir, name))
        info ? "#{info.modification_time.to_unix_ns}/#{info.size}" : "-"
      end
    end
  end
end
