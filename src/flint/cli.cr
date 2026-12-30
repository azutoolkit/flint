require "../flint"
require "./commands/*"

module Flint
  # Finds the command and runs it.
  class CLI
    getter commands : Array(Commands::Base)

    def initialize(@stdout : IO = STDOUT, @stderr : IO = STDERR)
      @commands = {{ Commands::Base.all_subclasses.reject(&.abstract?) }}.map { |type| type.new.as(Commands::Base) }.sort_by!(&.name)
      commands.each { |command| command.stdout, command.stderr = @stdout, @stderr }
    end

    def run(args : Array(String)) : Int32
      name = args.first?
      return help if name.nil? || name.in?("help", "--help", "-h")
      return list if name == "commands"
      name = "version" if name.in?("--version", "-v")
      if command = commands.find { |known| known.name == name }
        return command.call(args.skip(1))
      end
      near = Levenshtein.find(name, commands.map(&.name), 2)
      @stderr.puts "error: There is no command #{name}#{" (did you mean #{near}?)" if near}. Run `flint help` for the list"
      2
    end

    private def help : Int32
      @stdout.puts "Flint #{VERSION}: deploys containers to your own servers over SSH.\n\nUsage: flint <command> [options]\n\nCommands:"
      width = commands.max_of(&.name.size)
      commands.each { |command| @stdout.puts "  #{command.name.ljust(width)}  #{command.summary}" }
      @stdout.puts "\nRun `flint <command> --help` for its options."
      0
    end

    # The CLI as data, for scripts and agents.
    private def list : Int32
      described = commands.map do |command|
        {name: command.name, summary: command.summary, arguments: command.arguments, options: command.declared_options}
      end
      @stdout.puts({v: 1, version: VERSION, commands: described}.to_json)
      0
    end
  end
end
