module Flint
  # A command for a host. Its words reach the program as they are: `to_shell` quotes each one, and a script gets its
  # values as arguments, never pasted into its text.
  struct Command
    getter argv : Array(String)
    # What the program reads on stdin. Secrets go this way: arguments show in the host's process list.
    getter input : String?
    getter timeout : Time::Span
    # In place of `input`: an image of this machine's Docker, packed.
    getter image : Image?

    # `env` says which Docker has it.
    record Image, name : String, env : Hash(String, String?)

    def initialize(@argv : Array(String), @input : String? = nil, @timeout : Time::Span = 1.minute, @image : Image? = nil)
    end

    # A shell script of Flint's own, with its values as $1, $2, ...
    def self.script(source : String, args : Array(String) = [] of String, input : String? = nil,
                    timeout : Time::Span = 1.minute) : Command
      new(["sh", "-euc", source, "flint"] + args, input, timeout)
    end

    def to_shell : String
      Process.quote_posix(argv)
    end
  end
end
