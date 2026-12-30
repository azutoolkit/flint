require "./config"
require "./env_file"

module Flint
  # A value that does not show itself: not in a string, not in `inspect`, not in JSON.
  struct Secret
    getter name : String

    def initialize(@name : String, @value : String)
    end

    # The value itself. Every call is a place where it can leak.
    def reveal : String
      @value
    end

    def to_s(io : IO) : Nil
      io << "[secret " << @name << "]"
    end

    def inspect(io : IO) : Nil
      to_s(io)
    end

    def to_json(json : JSON::Builder) : Nil
      json.string(to_s)
    end
  end

  # The values behind the names in deploy.yml. The variables of the shell win over `secrets.command`, and that over
  # `secrets.file`.
  class Secrets
    class Missing < Flint::Error
      getter names : Array(String)

      def initialize(@names : Array(String), looked_in : String)
        super("No value for the secret#{"s" if names.size > 1} #{names.join(", ")}. Looked in #{looked_in}")
      end
    end

    @values : Hash(String, String)?

    # `given` are values Flint made itself; they win over all the others.
    def initialize(@source : Config::SecretSource, @env : Hash(String, String) = ENV.to_h, @dir : String = ".",
                   @given : Hash(String, String) = {} of String => String)
    end

    def [](name : String) : Secret
      fetch([name]).first
    end

    # The secrets by these names, in order; `Missing` names every one without a value at once.
    def fetch(names : Array(String)) : Array(Secret)
      missing = names.reject { |name| value(name) }
      raise Missing.new(missing, looked_in) unless missing.empty?
      names.map { |name| Secret.new(name, value(name) || "") }
    end

    # Hides the values of these secrets in a text: an app may print its own settings. Short ones are left alone: hiding
    # "1" would garble every line.
    def redact(text : String, names : Array(String)) : String
      found = names.compact_map { |name| self[name] rescue nil }.select { |secret| secret.reveal.size >= 6 }
      found.sort_by! { |secret| -secret.reveal.size }.reduce(text) { |clean, secret| clean.gsub(secret.reveal, secret.to_s) }
    end

    private def value(name : String) : String?
      @given[name]? || @env[name]?.presence || values[name]?.presence
    end

    private def values : Hash(String, String)
      @values ||= from_file.merge(from_command)
    end

    private def path : String
      File.expand_path(@source.file, @dir)
    end

    # What the file alone says.
    def from_file : Hash(String, String)
      return {} of String => String unless File.file?(path)
      EnvFile.parse(File.read(path), @source.file)
    end

    private def from_command : Hash(String, String)
      return {} of String => String if @source.command.empty?
      output = IO::Memory.new
      status = Process.run(@source.command.first, @source.command.skip(1), output: output, error: STDERR, chdir: @dir)
      raise Error.new("The secrets command #{@source.command.first} failed (exit code #{status.exit_code? || "none"})") unless status.success?
      EnvFile.parse(output.to_s, "the output of #{@source.command.first}")
    rescue File::Error
      raise Error.new("The secrets command #{@source.command.first} cannot be started: is it installed?")
    end

    private def looked_in : String
      places = ["the environment"]
      places << "the output of #{@source.command.first}" unless @source.command.empty?
      places << (File.file?(path) ? @source.file : "#{@source.file} (there is no such file)")
      places.join(", ")
    end
  end
end
