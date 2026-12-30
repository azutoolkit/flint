require "./host_facts"
require "./caddy"
require "./context"

module Flint
  # Makes a Linux host ready: Docker, Flint's directory, the network the containers share, and the proxy. What is there
  # already is left alone, so it can run on every host as often as one likes.
  class HostSetup
    # One thing to do, and in words what it changes.
    record Change, what : String, script : String, args : Array(String) = [] of String, input : String? = nil

    ROOT_SHELL = <<-'SH'
      as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo -n "$@"; fi; }

      SH

    # What only setup has to know: `key value` lines, like `HostFacts::ASK`.
    ASK = <<-'SH'
      if as_root true 2>/dev/null; then echo "admin yes"; fi
      if command -v docker >/dev/null; then echo "installed yes"; fi
      if [ -r /etc/os-release ]; then . /etc/os-release; echo "system $ID ${ID_LIKE:-}"; echo "name ${PRETTY_NAME:-$ID}"; fi
      echo "login $(id -un)"
      if command -v ss >/dev/null; then ss -Hltn 'sport = :80 or sport = :443' | while read -r _ _ _ address _; do echo "taken $address"; done; fi
      SH

    DEBIAN = <<-'SH'
      export DEBIAN_FRONTEND=noninteractive
      as_root apt-get update -q
      as_root env DEBIAN_FRONTEND=noninteractive apt-get install -yq docker.io curl ca-certificates
      # Debian 13 has the client in a package of its own.
      command -v docker >/dev/null || as_root env DEBIAN_FRONTEND=noninteractive apt-get install -yq docker-cli
      as_root systemctl enable --now docker
      SH

    FEDORA = <<-'SH'
      as_root dnf install -y moby-engine curl
      as_root systemctl enable --now docker
      SH

    # Their own packages have Podman in Docker's place, so this takes Docker's repository.
    RHEL = <<-'SH'
      as_root dnf install -y curl
      curl -fsSL https://download.docker.com/linux/centos/docker-ce.repo | as_root tee /etc/yum.repos.d/docker-ce.repo >/dev/null
      as_root dnf install -y docker-ce docker-ce-cli containerd.io
      as_root systemctl enable --now docker
      SH

    CURL = <<-'SH'
      if command -v apt-get >/dev/null; then as_root apt-get update -q; as_root apt-get install -yq curl
      elif command -v dnf >/dev/null; then as_root dnf install -y curl
      elif command -v apk >/dev/null; then as_root apk add curl
      else echo "install curl by hand" >&2; exit 1; fi
      SH

    GROUP = %(as_root usermod -aG docker "$1")

    DIRECTORY = %(as_root install -d -m 0750 -o "$(id -u)" -g "$(id -g)" "$1")

    NETWORK = %(docker network inspect "$1" >/dev/null 2>&1 || docker network create "$1" >/dev/null)

    # The proxy runs as the ssh user, so that user, and nobody else, can open its admin socket.
    #
    # When Caddy reloads it opens its ports anew. With `tcp_migrate_req` (Linux 5.14) the kernel hands over the connections
    # that wait at the old ones; without it they are reset.
    PROXY = <<-'SH'
      dir=$1; image=$2
      mkdir -p "$dir/run/upstreams" "$dir/data" "$dir/config"
      chmod 0750 "$dir/run"
      cat > "$dir/boot.json"
      docker image inspect "$image" >/dev/null 2>&1 || docker pull --quiet "$image"
      if docker container inspect flint-caddy >/dev/null 2>&1; then docker rm --force flint-caddy >/dev/null; fi
      set --
      [ ! -e /proc/sys/net/ipv4/tcp_migrate_req ] || set -- --sysctl net.ipv4.tcp_migrate_req=1
      docker run --detach --name flint-caddy --network flint-net --restart unless-stopped --user "$(id -u):$(id -g)" \
        --publish 80:80 --publish 443:443 --publish 443:443/udp --label flint.proxy=1 \
        --log-driver local --log-opt max-size=10m --log-opt max-file=5 \
        --volume "$dir/run:/run/flint" --volume "$dir/data:/data" --volume "$dir/config:/config" --volume "$dir/boot.json:/etc/flint/boot.json:ro" "$@" \
        "$image" caddy run --config /etc/flint/boot.json --resume >/dev/null
      tries=0
      until curl -fsS -o /dev/null --unix-socket "$dir/run/admin.sock" http://localhost/config/ 2>/dev/null; do
        tries=$((tries + 1))
        [ "$tries" -lt 30 ] || { echo "the proxy does not start:" >&2; docker logs --tail 20 flint-caddy >&2 2>&1; exit 1; }
        sleep 0.5
      done
      SH

    getter host : String
    getter facts : HostFacts
    @more : Hash(String, String)
    @taken = [] of String

    def initialize(@transport : Transport, @host : String, service : String, @proxied : Bool, @upgrade_proxy : Bool = false)
      @facts = HostFacts.ask(@transport, @host, service)
      @more = {} of String => String
      @transport.run!(@host, Command.script(ROOT_SHELL + ASK)).each_line do |line|
        key, _, value = line.partition(' ')
        key == "taken" ? (@taken << value.strip) : (@more[key] = value.strip)
      end
    end

    # What has to be done, in order.
    getter changes : Array(Change) { find_changes }

    private def find_changes : Array(Change)
      found = [] of Change
      if !@more.has_key?("installed")
        found << Change.new("install Docker (#{@more["name"]?})", ROOT_SHELL + installer.to_s)
      elsif !facts.curl?
        found << Change.new("install curl", ROOT_SHELL + CURL)
      end
      if facts.docker.nil? && @more["login"]? != "root"
        found << Change.new("let #{@more["login"]?} use Docker (the group docker, which is as good as root)", ROOT_SHELL + GROUP, [@more["login"]])
      end
      found << Change.new("make #{Names::ROOT}", ROOT_SHELL + DIRECTORY, [Names::ROOT]) unless facts.root?
      found << Change.new("make the network #{Names::NETWORK}", NETWORK, [Names::NETWORK]) unless facts.network?
      if @proxied && (facts.caddy != "running" || (@upgrade_proxy && facts.caddy_image != Caddy::IMAGE))
        found << Change.new(facts.caddy ? "replace the proxy with #{Caddy::IMAGE} (a few seconds without traffic)" : "start the proxy #{Caddy::IMAGE} on ports 80 and 443",
          PROXY, ["#{Names::ROOT}/caddy", Caddy::IMAGE], Caddy.boot_config)
      end
      found
    end

    private def installer : String?
      # The family's children name it: Rocky says "rocky rhel centos fedora".
      case @more["system"]?
      when /\b(?:centos|rhel)\b/   then RHEL
      when /\bfedora\b/            then FEDORA
      when /\b(?:debian|ubuntu)\b/ then DEBIAN
      end
    end

    # What a person has to settle first; empty when the changes can be made.
    def obstacles : Array(String)
      found = [] of String
      begin
        facts.platform
      rescue ex : Error
        found << ex.message.to_s
      end
      if changes.any?(&.script.includes?("as_root ")) && !@more.has_key?("admin")
        found << "#{host}: #{@more["login"]?} is not root and has no sudo without a password"
      end
      if !@more.has_key?("installed") && installer.nil?
        found << "#{host}: install Docker by hand, Flint does not know how on #{@more["name"]? || "this system"}"
      end
      if @proxied && facts.caddy.nil? && !@taken.empty?
        found << "#{host}: something else listens on #{@taken.uniq.join(", ")}, and the proxy needs ports 80 and 443"
      end
      found
    end

    def note : String?
      return if !@proxied || @upgrade_proxy || facts.caddy != "running" || facts.caddy_image == Caddy::IMAGE
      "#{host}: the proxy is #{facts.caddy_image}, and this flint comes with #{Caddy::IMAGE}. `flint setup --upgrade-proxy` replaces it, with a few seconds without traffic"
    end

    def apply(&log : String -> Nil) : Nil
      changes.each do |change|
        log.call(change.what)
        @transport.run!(host, Command.script(change.script, change.args, change.input, 15.minutes), log)
        # A new group counts from the next login on.
        @transport.disconnect(host)
      end
    rescue ex : Transport::Failed
      raise Error.new("#{host}: #{ex.message}")
    end
  end
end
