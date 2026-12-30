require "base64"
require "digest/sha256"
require "../config/secrets"
require "../deploy/context"
require "../ssh/transport"
require "./backup_id"

module Flint
  # A database or store of deploy.yml, on its host. No deploy touches it: it is started, saved and restored by
  # `flint accessory`.
  #
  # The parts of its scripts are shell functions, so that `flint accessory backup` and the host's own timer run the same
  # text. All of them find these variables: `container`, `dir` (the backups), `image`, `volume`, `file`.
  abstract class Accessory
    # Where the server keeps its data in the container, whatever the image's own idea is.
    DATA = "/data"

    getter name : String
    getter settings : Config::Accessory
    getter config : Config
    getter transport : Transport
    getter secrets : Secrets

    def self.for(name : String, config : Config, transport : Transport, secrets : Secrets) : Accessory
      settings = config.accessories[name]
      case settings.type
      when "postgres" then Postgres.new(name, settings, config, transport, secrets)
      when "redis"    then Redis.new(name, settings, config, transport, secrets)
      else                 SQLite.new(name, settings, config, transport, secrets)
      end
    end

    def initialize(@name : String, @settings : Config::Accessory, @config : Config, @transport : Transport, @secrets : Secrets)
    end

    abstract def image : String
    # The end of a backup's file name.
    abstract def suffix : String
    # `dump`: writes the data to stdout.
    abstract def dump : String
    # `restore FILE`: replaces the data in one step, or leaves it alone.
    abstract def restore : String
    # `verify FILE`: restores into something that is thrown away, and prints what is in it.
    abstract def verify : String

    # How the app connects, with the secret's name where its value goes.
    abstract def address : String?

    # Whether there is nothing to save yet.
    def blank? : Bool
      false
    end

    def host : String
      settings.host
    end

    # What the app connects to.
    def container : String
      "#{config.service}-#{name}"
    end

    def volume : String
      settings.volume || container
    end

    def label : String
      "#{Names::LABEL_ACCESSORY}=#{config.service}/#{name}"
    end

    # Outside the service's own directory: what is in there outlives everything.
    def dir : String
      "#{Names::ROOT}/backups/#{config.service}/#{name}"
    end

    # The words every script begins with.
    def words : Array(String)
      [container, dir, image, volume, settings.file || ""]
    end

    VARIABLES = "container=$1; dir=$2; image=$3; volume=$4; file=$5; shift 5\n"

    # Runs one of the scripts. `values` go over stdin into the script's environment, by name.
    def script(source : String, args : Array(String) = [] of String, values : Hash(String, Secret) = {} of String => Secret,
               timeout : Time::Span = 6.hours, log : (String -> Nil)? = nil) : String
      input = values.map { |variable, secret| "#{variable} #{Base64.strict_encode(secret.reveal)}\n" }.join
      transport.run!(host, Command.script(Context::PRELUDE + VARIABLES + source, words + args, input, timeout), log)
    rescue ex : Transport::Failed
      raise Error.new("#{name} on #{host}: #{secrets.redact(ex.message.to_s, settings.secrets)}")
    end

    # The values of secrets, by the name of the variable that takes each.
    def values(wanted : Hash(String, Config::SecretName?)) : Hash(String, Secret)
      wanted = wanted.compact
      secrets.fetch(wanted.values.map(&.secret).uniq!)
      wanted.transform_values { |name| secrets[name.secret] }
    end
  end
end
