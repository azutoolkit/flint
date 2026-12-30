require "./plan"

module Flint
  # What Flint calls things on a host. Everything it makes carries labels, and it touches nothing without them.
  module Names
    ROOT    = "/var/lib/flint"
    NETWORK = "flint-net"
    CADDY   = "flint-caddy"

    LABEL_SERVICE = "flint.service"
    LABEL_ROLE    = "flint.role"
    LABEL_RELEASE = "flint.release"
    LABEL_VERSION = "flint.version"

    # `<service>/<name>`. Not LABEL_SERVICE: a deploy stops and removes what carries that.
    LABEL_ACCESSORY = "flint.accessory"
    # What an accessory's container was made with, as a digest.
    LABEL_SETTINGS = "flint.settings"

    # The role label of the container that runs the migrations.
    MIGRATE = "migrate"

    def self.container(service : String, role : String, release : String) : String
      "#{service}-#{role}-#{release}"
    end

    # A service's own directory on every host.
    def self.home(service : String) : String
      "#{ROOT}/services/#{service}"
    end

    # The file that holds the address Caddy sends a service's traffic to. See `Caddy`.
    def self.upstream(service : String, canary : Bool = false) : String
      "#{ROOT}/caddy/run/upstreams/#{service}#{".canary" if canary}"
    end
  end
end
