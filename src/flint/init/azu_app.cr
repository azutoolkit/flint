require "yaml"
require "../declared"

module Flint
  # What `flint init --azu` reads in a project made with `azu new`. It reads files only.
  class AzuApp
    getter dir : String
    # The target of shard.yml that starts the server, and its file.
    getter name : String
    getter main : String

    def initialize(@dir : String)
      shard = YAML.parse(read("shard.yml") || raise Error.new("There is no shard.yml in #{@dir}: `flint init --azu` is for an app made with `azu new`"))
      @shards = shard["dependencies"]?.try(&.as_h?).try(&.keys.map(&.as_s)) || [] of String
      raise Error.new("shard.yml does not depend on azu. `flint init` without --azu describes any app with a Dockerfile") unless depends?("azu")
      targets = shard["targets"]?.try(&.as_h?) || {} of YAML::Any => YAML::Any
      found = targets.compact_map { |target, settings| settings["main"]?.try(&.as_s?).try { |file| {target.as_s, file} } }
      @name, @main = found.find { |(_, file)| read(file).try(&.matches?(START)) } ||
                     raise Error.new("No target of shard.yml has a file that starts the server (`MyApp.start ...`)")
    end

    # What `Azu.infrastructure` says the app needs.
    getter declared : Declared { Declared.read(dir) }

    START = /^\s*[A-Z][\w:]*\.start\b/m

    def read(path : String) : String?
      file = File.join(dir, path)
      File.read(file) if File.file?(file)
    end

    def depends?(shard : String) : Bool
      @shards.includes?(shard)
    end

    def sqlite? : Bool
      depends?("sqlite3")
    end

    def vite? : Bool
      File.file?(File.join(dir, "vite.config.js"))
    end

    # The constant of the schema in src/db/schema.cr, which has the migrations.
    def schema : String?
      read("src/db/schema.cr").try(&.[/^([A-Z][\w:]*)\s*=\s*(?:Azu::CQL\.schema|CQL::Schema\.define)/m, 1]?)
    end

    # The app has jobs of its own to work on.
    def jobs? : Bool
      depends?("joobq") && !Dir.glob(File.join(dir, "src/jobs/**/*.cr")).empty?
    end

    def port : Int32
      read(".env.example").try(&.[/^PORT=(\d+)$/m, 1]?).try(&.to_i) || 4000
    end

    # The secrets a production process asks for: what the code reads with `Azu::Env.secret`, what .env.example leaves
    # blank and the code or a library uses, and the addresses of the services.
    def secrets : Array(String)
      code = Dir.glob(File.join(dir, "src/**/*.cr")).map { |file| File.read(file) }.join('\n')
      names = code.scan(/Env\.secret\(\s*"([A-Z][A-Z0-9_]*)"/).map(&.[1])
      names += (read(".env.example") || "").scan(/^([A-Z][A-Z0-9_]*_(?:SECRET|KEY|TOKEN|PASSWORD))=$/m).map(&.[1])
        .reject { |name| name == "SESSION_SECRET" && !code.includes?(name) }
      names << "DATABASE_URL" if depends?("cql") && !sqlite? && !declares?("database")
      names << "REDIS_URL" if jobs? && !declares?("redis")
      (names + declared.resources.reject { |one| files.has_key?(one.variable) }.map(&.variable)).uniq
    end

    # The addresses of the SQLite databases, which are files in the image's volume.
    getter files : Hash(String, String) do
      declared.resources.any?(&.kind.== "database") ? declared_files : implied_file
    end

    private def declared_files : Hash(String, String)
      found = declared.resources.select(&.engine.== "sqlite").uniq!(&.variable)
      found.to_h { |one| {one.variable, "sqlite3:///data/#{found.size == 1 ? name : one.name}.db"} }
    end

    private def implied_file : Hash(String, String)
      sqlite? ? {"DATABASE_URL" => "sqlite3:///data/#{name}.db"} : {} of String => String
    end

    private def declares?(kind : String) : Bool
      declared.resources.any?(&.kind.== kind)
    end

    # The Crystal release the project is pinned to.
    def crystal : String
      read(".tool-versions").try(&.[/^crystal\s+(\d+\.\d+\.\d+)/m, 1]?) || "1.22.3"
    end
  end
end
