require "./names"
require "../ssh/transport"

module Flint
  # What a host looks like before anything is done to it. Asking changes nothing.
  struct HostFacts
    include JSON::Serializable

    record Container, role : String, release : String, version : String, state : String, name : String do
      include JSON::Serializable
    end

    # Each line is `key value`. A key can come more than once.
    ASK = <<-'SH'
      echo "arch $(uname -m)"
      echo "user $(id -u):$(id -g)"
      if command -v curl >/dev/null; then echo "curl yes"; fi
      [ -d "$1" ] && [ -w "$1" ] && echo "root yes"
      echo "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || true)"
      if docker network inspect flint-net >/dev/null 2>&1; then echo "network yes"; fi
      echo "caddy $(docker container inspect --format '{{.State.Status}} {{.Config.Image}}' flint-caddy 2>/dev/null || true)"
      echo "lock $(readlink "$2/lock" || true)"
      echo "live $(cat "$3" 2>/dev/null || true)"
      docker ps --all --filter "label=flint.service=$4" --format 'container {{.Label "flint.role"}} {{.Label "flint.release"}} {{.Label "flint.version"}} {{.State}} {{.Names}}' 2>/dev/null || true
      SH

    getter host : String
    getter arch : String
    # `uid:gid` of the ssh user: Caddy runs as this user.
    getter user : String
    getter? curl : Bool
    getter? root : Bool
    getter docker : String?
    getter? network : Bool
    getter caddy : String?
    getter caddy_image : String?
    # `<saga> <who>`
    getter lock : String?
    # The release Caddy sends the service's traffic to.
    getter live : String?
    getter containers : Array(Container)

    def self.ask(transport : Transport, host : String, service : String) : HostFacts
      command = Command.script(ASK, [Names::ROOT, Names.home(service), Names.upstream(service), service])
      new(host, transport.run!(host, command))
    end

    def initialize(@host : String, answer : String)
      values = Hash(String, String).new("")
      @containers = [] of Container
      answer.each_line do |line|
        key, _, value = line.partition(' ')
        next values[key] = value.strip unless key == "container"
        role, release, version, state, name = value.split(' ', 5)
        @containers << Container.new(role, release, version, state, name)
      end
      @arch, @user = values["arch"], values["user"]
      @curl, @root, @network = values.has_key?("curl"), values.has_key?("root"), values.has_key?("network")
      @docker, @lock = values["docker"].presence, values["lock"].presence
      caddy, _, image = values["caddy"].partition(' ')
      @caddy, @caddy_image = caddy.presence, image.presence
      @live = values["live"][/(\d{6}-\d{6}-[a-z0-9]{4}):\d+\z/, 1]?
    end

    ARCHITECTURES = {"x86_64" => "linux/amd64", "aarch64" => "linux/arm64", "arm64" => "linux/arm64"}

    def platform : String
      ARCHITECTURES[arch]? || raise Error.new("#{host} is a #{arch} machine: Flint deploys to x86-64 and ARM64")
    end

    # What `flint setup` has to do before a deploy can work, in words; empty when the host is ready.
    def missing(proxied : Bool) : Array(String)
      found = [] of String
      found << "Docker, usable by the ssh user" unless docker
      found << "curl" unless curl?
      found << "the directory #{Names::ROOT}" unless root?
      found << "the network #{Names::NETWORK}" unless network? || docker.nil?
      found << "the proxy #{Names::CADDY}" if proxied && caddy != "running"
      found
    end

    # The release that serves here: what Caddy sends traffic to, or the newest that runs when there is no proxy.
    def release : String?
      live || containers.select { |container| container.state == "running" && container.role != Names::MIGRATE }.max_of?(&.release)
    end

    def release?(release : String, role : String) : Bool
      containers.any? { |container| container.release == release && container.role == role }
    end
  end
end
