require "./base"

module Flint::Commands
  class ShowConfig < Base
    @schema = false

    def name : String
      "config"
    end

    def summary : String
      "Check deploy.yml and show it with every default filled in"
    end

    protected def options(parser : OptionParser) : Nil
      config_option(parser)
      parser.on("--schema", "Print the JSON Schema of deploy.yml, for an editor's completion") { @schema = true }
    end

    def execute : Nil
      return stdout.puts(Config.json_schema.to_pretty_json) if @schema
      found = config
      json? ? stdout.puts(found.to_json) : stdout.puts(YAML.dump(JSON.parse(found.to_json)))
    end

    def notes : String
      "Secrets are shown by name only."
    end
  end

  class Version < Base
    def name : String
      "version"
    end

    def summary : String
      "Show Flint's version"
    end

    def execute : Nil
      json? ? stdout.puts({version: VERSION}.to_json) : stdout.puts("flint #{VERSION}")
    end
  end
end
