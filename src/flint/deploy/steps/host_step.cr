require "../context"
require "../../saga/step"

module Flint
  # A step that works on hosts through the context.
  abstract class HostStep < Saga::Step
    def initialize(@context : Context, id : String, targets : Array(String))
      super(id, targets)
    end

    private getter context : Context
    delegate plan, config, service, home, caddy, to: @context

    private def script(host : String, source : String, args : Array(String) = [] of String, input : String? = nil,
                       timeout : Time::Span = 1.minute, log : Log? = nil) : String
      context.script(host, source, args, input, timeout, log)
    end

    private def proxy : Config::Proxy
      config.proxy || raise Error.new("there is no proxy in the configuration")
    end

    private def container(role : String, release : String = plan.release) : String
      Names.container(service, role, release)
    end
  end
end
