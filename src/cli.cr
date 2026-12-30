require "./flint/cli"

# stdout carries a command's data, so nothing logs to it. CQL logs its statements by default.
Log.setup(:warn, Log::IOBackend.new(STDERR))
CQL.configure do |config|
  config.logger = Log.for("flint.state")
  config.log_level = Log::Severity::Warn
end

exit Flint::CLI.new.run(ARGV)
