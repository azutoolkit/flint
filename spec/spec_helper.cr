require "spec"
require "file_utils"
require "../src/flint/cli"

CQL.configure do |config|
  config.logger = Log.for("flint.state")
  config.log_level = Log::Severity::Warn
end

def with_dir(&)
  dir = File.tempname("flint-spec")
  Dir.mkdir_p(dir)
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

MINIMAL = <<-YAML
  service: shop
  image: ghcr.io/acme/shop
  roles:
    web:
      hosts: [10.0.0.1]
      port: 4000
  proxy:
    host: shop.example.com
  YAML

def run_flint(*args : String) : {Int32, String, String}
  output, err = IO::Memory.new, IO::Memory.new
  code = Flint::CLI.new(output, err).run(args.to_a)
  {code, output.to_s, err.to_s}
end
