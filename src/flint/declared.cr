require "./config/secrets"

module Flint
  # What an Azu app declares that it needs, with `Azu.infrastructure do ... end`. Read from the source: the declaration
  # takes literals only, so nothing has to be compiled. An app without one declares nothing.
  class Declared
    # `kind` is `database`, `redis` or `secret`. `engine` is what a database is, when it says so.
    record Resource, kind : String, name : String, variable : String, engine : String? = nil do
      SCHEMES = {"postgres" => %w[postgres postgresql], "mysql" => %w[mysql], "sqlite" => %w[sqlite3 sqlite], "redis" => %w[redis rediss]}

      # The accessory type that serves it; nil for what Flint does not run.
      def type : String?
        found = kind == "redis" ? "redis" : engine
        found if found.in?("postgres", "redis")
      end

      # The name of an accessory for it: those have letters and digits only.
      def accessory : String
        name.delete('_')[0, 20]
      end

      def fits?(value : String) : Bool
        schemes = SCHEMES[kind == "redis" ? "redis" : engine]?
        schemes.nil? || schemes.includes?(value.partition(':').first.downcase)
      end

      def to_s(io : IO) : Nil
        io << variable << " (" << (kind == "secret" ? kind : "#{engine || kind} #{name}") << ')'
      end
    end

    BLOCK = /\bAzu\.infrastructure(?:\s+do\b(.*?)\bend\b|\s*\{(.*?)\})/m
    VALUE = /(?::(\w+)|"([^"]*)")/
    ENTRY = /\b(database|redis|secret)\b[ (]\s*#{VALUE}((?:\s*,\s*\w+:\s*#{VALUE})*)/m

    # The versions Flint starts when the app says no more than the kind.
    VERSIONS = {"postgres" => "17", "redis" => "7"}

    getter resources : Array(Resource)

    def self.read(dir : String) : Declared
      files = Dir.glob(File.join(dir, "src/**/*.cr")).sort!
      new(files.flat_map { |file| parse(File.read(file)) })
    end

    def self.parse(source : String) : Array(Resource)
      return [] of Resource unless source.includes?("Azu.infrastructure")
      code = source.lines.map(&.sub(/(?:^|\s)#.*/, "")).join('\n')
      code.scan(BLOCK).flat_map { |block| entries(block[1]? || block[2]) }
    end

    private def self.entries(body : String) : Array(Resource)
      body.scan(ENTRY).map do |entry|
        first = entry[2]? || entry[3]
        named = entry[4].scan(/(\w+):\s*#{VALUE}/).to_h { |one| {one[1], one[2]? || one[3]} }
        Resource.new(entry[1], first, named["url"]? || first, named["engine"]?)
      end
    end

    def initialize(@resources : Array(Resource))
    end

    # The databases and stores that Flint can run, one for each variable: two declarations may share a server.
    def servers : Array(Resource)
      resources.select(&.type).uniq!(&.variable)
    end

    # Which accessory of *config* serves which of `servers`: the one of its name, else the first of its type that is left.
    def served_by(config : Config) : Hash(Resource, String)
      left = config.accessories.transform_values(&.type)
      found = {} of Resource => String
      servers.each do |one|
        found[one] = one.accessory if left[one.accessory]? == one.type
        left.delete(one.accessory) if found.has_key?(one)
      end
      servers.each do |one|
        next if found.has_key?(one)
        next unless name = left.key_for?(one.type.to_s)
        found[one] = name
        left.delete(name)
      end
      found
    end

    # *config* with an accessory for each server that it has none for, as `flint dev` runs them.
    def complete(config : Config) : Config
      served = served_by(config)
      extra = servers.reject { |one| served.has_key?(one) }
      return config if extra.empty?
      document = JSON.parse(config.to_json).as_h
      template = Config.parse(YAML.dump({
        service: "x", image: "x", roles: {web: {hosts: ["localhost"]}},
        accessories: extra.to_h { |one| {free_name(one, config), {type: one.type, version: VERSIONS[one.type], host: "localhost", password: {secret: "DEV_PASSWORD"}}} },
      }))
      accessories = document["accessories"].as_h.merge(JSON.parse(template.accessories.to_json).as_h)
      Config.from_json(document.merge({"accessories" => JSON::Any.new(accessories)}).to_json)
    end

    # The name may belong to an accessory of another type.
    private def free_name(one : Resource, config : Config) : String
      config.accessories.has_key?(one.accessory) ? "#{one.accessory[0, 14]}#{one.type}"[0, 20] : one.accessory
    end

    # Refuses a deploy whose containers would lack something the app declares, or have an address of another kind.
    def check(config : Config, secrets : Secrets) : Nil
      missing = resources.reject { |one| config.env.clear.has_key?(one.variable) || config.env.secret.includes?(one.variable) }
      unless missing.empty?
        raise Error.new("The app declares what deploy.yml does not give it: #{missing.join(", ")}. Name #{missing.size == 1 ? "it" : "them"} under env.secret, or under env.clear with a value")
      end
      wrong = resources.reject do |one|
        value = config.env.clear[one.variable]? || (secrets[one.variable].reveal rescue nil)
        value.nil? || one.fits?(value)
      end
      raise Error.new("The address is of another kind than the app declares: #{wrong.join(", ")}") unless wrong.empty?
    end
  end
end
