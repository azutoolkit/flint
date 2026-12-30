module Flint
  # A failure whose message is meant for the person running Flint. Never put a secret's value in one.
  class Error < Exception
    def initialize(message : String, cause : Exception? = nil)
      super(message, cause)
    end
  end

  # The command line was wrong and nothing was changed (exit code 2).
  class UsageError < Error
  end
end
