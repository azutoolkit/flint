module Flint
  # What a program answered.
  record Result, status : Int32, stdout : String, stderr : String do
    def success? : Bool
      status == 0
    end

    # The part of the output that says what went wrong.
    def problem : String
      text = stderr.presence || stdout
      text.strip.lines.last(8).join('\n').presence || "exit code #{status}"
    end
  end

  # Runs programs on this machine, without a shell.
  module Exec
    class TimedOut < Exception
    end

    # Hands over what is written to it line by line, and keeps the text.
    private class Lines < IO
      getter text = IO::Memory.new
      @line = IO::Memory.new

      def initialize(@log : (String -> Nil)?)
      end

      def read(slice : Bytes) : Int32
        raise IO::Error.new("write-only")
      end

      def write(slice : Bytes) : Nil
        @text.write(slice)
        return unless @log
        slice.each do |byte|
          byte.in?(10_u8, 13_u8) ? flush_line : @line.write_byte(byte)
        end
      end

      def flush_line : Nil
        line = @line.to_s.scrub.rstrip
        @line.clear
        @log.try(&.call(line)) unless line.empty?
      end
    end

    # `log` hears stdout and stderr as they come. Raises `File::NotFoundError` for a program that is not installed and
    # `TimedOut` after `timeout`, once the program is dead.
    def self.run(argv : Array(String), input : String? = nil, log : (String -> Nil)? = nil,
                 timeout : Time::Span = 2.minutes, env : Process::Env = nil) : Result
      output, error = Lines.new(log), Lines.new(log)
      process = Process.new(argv.first, argv.skip(1), env: env,
        input: input ? Process::Redirect::Pipe : Process::Redirect::Close, output: output, error: error)
      ended = Channel(Process::Status).new(1)
      spawn { ended.send(process.wait) }
      feed(process, input) if input
      status = select
      when done = ended.receive
        done
      when timeout(timeout)
        process.signal(Signal::KILL) rescue nil
        ended.receive
        raise TimedOut.new("#{argv.first} did not finish in #{timeout.total_seconds.to_i}s")
      end
      output.flush_line
      error.flush_line
      Result.new(status.exit_code? || 128 + (status.exit_signal?.try(&.value) || 0), output.text.to_s, error.text.to_s)
    end

    private def self.feed(process : Process, input : String) : Nil
      spawn do
        process.input.print(input)
        process.input.close
      rescue IO::Error
        # The program did not want all of it.
      end
    end
  end
end
