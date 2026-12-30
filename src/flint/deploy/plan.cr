require "digest/sha256"
require "../config/config"
require "../saga/step"

module Flint
  # A deploy or a rollback as it was decided, before anything ran. It is stored with the saga and never changes, so a
  # resume does what was planned even when deploy.yml has changed since. It holds the names of secrets, no values.
  struct Plan
    include JSON::Serializable

    enum Kind
      Deploy
      Rollback
    end

    VERSION = 1

    getter v : Int32 = VERSION
    # Sorts by time: `261229-233512-k3x9`. The release a deploy makes has its id.
    getter id : String
    getter kind : Kind
    # The release that serves once this is done.
    getter release : String
    # The release the web hosts serve while this is planned; nil on a first deploy.
    getter previous : String?
    # The git commit.
    getter version : String
    getter? dirty : Bool
    # Who planned it, as `user@machine`.
    getter by : String
    @[JSON::Field(converter: Time::EpochMillisConverter)]
    getter created_at : Time
    # `linux/amd64`: what the image is built for.
    getter platform : String
    getter config : Config

    def initialize(*, @id : String, @kind : Kind, @release : String, @version : String, @by : String, @platform : String,
                   @config : Config, @previous : String? = nil, @dirty : Bool = false, created_at : Time = Time.utc)
      @created_at = Time.unix_ms(created_at.to_unix_ms)
    end

    ID = /\A\d{6}-\d{6}-[a-z0-9]{4}\z/

    def self.new_id(now : Time = Time.utc) : String
      letters = "abcdefghijkmnpqrstuvwxyz23456789"
      "#{now.to_s("%y%m%d-%H%M%S")}-#{String.build { |text| 4.times { text << letters[Random::Secure.rand(letters.size)] } }}"
    end

    def digest : String
      Digest::SHA256.hexdigest(to_json)
    end

    def image : String
      "#{config.image}:#{release}"
    end
  end
end
