require "json"
require "option_parser"
require "../error"
require "../config/config"

module Flint
  module Commands
    record Option, names : Array(String), value : String?, description : String do
      include JSON::Serializable

      def self.from(flags : Array(String), description : String) : Option
        value = flags.compact_map { |flag| flag.split(/[ =]/, 2)[1]? }.first?
        new(flags.map(&.split(/[ =]/, 2).first), value, description)
      end
    end

    # An OptionParser that remembers what was declared on it, for `flint commands --json`.
    class DeclaredOptions < OptionParser
      getter declared = [] of Option

      def on(flag : String, description : String, &block : String ->)
        @declared << Option.from([flag], description)
        super(flag, description, &block)
      end

      def on(short_flag : String, long_flag : String, description : String, &block : String ->)
        @declared << Option.from([short_flag, long_flag], description)
        super(short_flag, long_flag, description, &block)
      end
    end

    # One command. The contract is the Azu CLI's: options are declared once; stdout carries the command's data and
    # with `--json` exactly one JSON document; progress and questions go to stderr; the exit code is 0 for done, 1 for
    # "it ran and failed" and 2 for a call that was wrong and changed nothing.
    abstract class Base
      property stdout : IO = STDOUT
      property stderr : IO = STDERR
      # Answers a question on the terminal; nil when nobody is there to answer. Replaced in specs.
      property ask : Proc(String, String?) = ->Base.ask_terminal(String)
      getter? json = false
      getter positional = [] of String
      @config_path = Config::FILE

      def self.ask_terminal(question : String) : String?
        return unless STDIN.tty?
        STDERR.print "#{question} [y/N]: "
        STDIN.gets
      end

      abstract def name : String
      abstract def summary : String
      # Does the work. A failure is raised as `Flint::Error`.
      abstract def execute : Nil

      # The command's own options.
      protected def options(parser : OptionParser) : Nil
      end

      # What follows the command's name in its usage line, and how many arguments there may be.
      def arguments : String
        ""
      end

      def arity : Range(Int32, Int32)
        0..0
      end

      def notes : String
        ""
      end

      def declared_options : Array(Option)
        build_parser.declared
      end

      # Runs the command with its arguments and answers the exit code.
      def call(args : Array(String)) : Int32
        @help = false
        parser = build_parser
        begin
          parser.parse(args.dup)
        rescue ex : OptionParser::Exception | ArgumentError
          raise UsageError.new("#{ex.message}. Run `flint #{name} --help` for the options")
        end
        if @help
          stdout.puts parser
          stdout.puts "\n#{notes.strip}" unless notes.blank?
          return 0
        end
        unless arity.includes?(positional.size)
          raise UsageError.new("Usage: flint #{name} #{arguments}".rstrip)
        end
        execute
        0
      rescue ex : Flint::Error
        report(ex)
        ex.is_a?(UsageError) ? 2 : 1
      end

      @help = false

      private def build_parser : DeclaredOptions
        parser = DeclaredOptions.new
        parser.banner = "Usage: flint #{name} #{arguments} [options]".squeeze(' ') + "\n\n#{summary}\n\nOptions:"
        options(parser)
        parser.on("--json", "Print one JSON document on stdout instead of text") { @json = true }
        parser.on("-h", "--help", "Show this help") { @help = true }
        parser.unknown_args { |before, after| @positional = before + after }
        parser
      end

      # Declares `--config`, for the commands that read deploy.yml.
      protected def config_option(parser : OptionParser) : Nil
        parser.on("-c FILE", "--config FILE", "The configuration (default: #{Config::FILE})") { |path| @config_path = path }
      end

      protected def config : Config
        Config.load(@config_path)
      end

      private def report(error : Flint::Error) : Nil
        if json?
          stdout.puts failure(error).to_json
        else
          stderr.puts "error: #{error.message}"
        end
      end

      # What `--json` prints for a failure.
      protected def failure(error : Flint::Error)
        {ok: false, command: name, error: error.message}
      end

      # Goes on when the person says yes or passed the flag; without a terminal the flag is required.
      protected def confirm(question : String, assumed : Bool) : Nil
        return if assumed
        answer = ask.call(question)
        raise UsageError.new("#{question} Nobody is at a terminal to confirm it: pass --yes when it is intended") unless answer
        raise Error.new("Cancelled: nothing was changed") unless answer.strip.downcase.in?("y", "yes")
      end
    end
  end
end
