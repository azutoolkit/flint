require "./base"
require "../mcp"

module Flint::Commands
  class MCP < Base
    def name : String
      "mcp"
    end

    def summary : String
      "Offer Flint to an AI agent as MCP tools, on stdin and stdout"
    end

    def notes : String
      <<-TEXT
        For example: claude mcp add flint -- flint mcp
        The agent can look, and propose a deploy. It can deploy only a plan that a person approved with `flint approve`.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      config_option(parser)
    end

    def execute : Nil
      raise UsageError.new("`flint mcp` talks to a program, and --json is about one answer: leave it out") if json?
      config # A deploy.yml with an error is said now, not with the first call.
      MCPServer.new(File.expand_path(@config_path), output: stdout).run
    end
  end
end
