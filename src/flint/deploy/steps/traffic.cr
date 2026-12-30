require "./host_step"

module Flint
  # Makes sure Caddy knows the service's host name. Most deploys change nothing here, and then Caddy is not touched.
  class SetRoute < HostStep
    SAVE = %([ -e "$1" ] || put "$1" "$2")

    def initialize(context : Context, id : String, targets : Array(String), @canary : Bool = false)
      super(context, id, targets)
    end

    def run(target : String, log : Log) : Nil
      found = caddy.find(target, service, @canary)
      script(target, SAVE, [before, found.to_json])
      caddy.set(target, service, @canary, server, route)
    end

    protected def server : String
      Caddy.server(config)
    end

    protected def route : JSON::Any
      Caddy.route(config, proxy, @canary)
    end

    def undo(target : String, log : Log) : Nil
      text = script(target, %(if [ -e "$1" ]; then cat "$1"; fi), [before])
      return if text.empty?
      saved = Tuple(String, JSON::Any)?.from_json(text)
      caddy.set(target, service, @canary, saved.try(&.first) || "http", saved.try(&.last))
    end

    private def before : String
      "#{home}/before/#{plan.id}/route#{"-canary" if @canary}"
    end

    private def host_name : String
      @canary ? proxy.canary_host : proxy.host
    end

    def effect : String
      "route #{host_name} to #{service}, if it is not yet"
    end

    def undo_effect : String?
      "put the previous route of #{host_name} back"
    end
  end

  # The server in front of several web hosts sends to all of them. It comes after the swap, when each of them answers;
  # with most deploys nothing changes here.
  class SetEdge < SetRoute
    # From where Caddy will ask. $1 the host name, $2 the health path, then the addresses.
    REACH = <<-'SH'
      name=$1; path=$2; shift 2
      for at in "$@"; do
        tries=0
        until problem=$(docker exec flint-caddy wget -q -T 5 -O /dev/null --header "Host: $name" --header "X-Forwarded-Proto: https" "http://$at$path" 2>&1); do
          tries=$((tries + 1)); [ "$tries" -lt 5 ] || { echo "$at does not answer from here: $problem. Is port 80 open for this server, and the address right? proxy.tls.addresses names another" >&2; exit 1; }
          sleep 1
        done
      done
      SH

    def run(target : String, log : Log) : Nil
      script(target, REACH, [host_name, proxy.health] + Caddy.edge_addresses(config, proxy))
      super
    end

    protected def server : String
      "https"
    end

    protected def route : JSON::Any
      Caddy.edge_route(config, proxy, @canary)
    end

    def effect : String
      "spread the traffic of #{host_name} over #{config.web_hosts.join(", ")}, if it is not yet"
    end
  end

  # Points Caddy at the release: replaces the upstream file. The next request goes to the new container; what is open
  # stays with the old one.
  class Swap < HostStep
    # What the file said is kept before the first change only, so a second run does not save its own work.
    SWAP = <<-'SH'
      file=$1; before=$2; to=$3
      if [ ! -e "$before" ]; then put "$before" "$(cat "$file" 2>/dev/null || true)"; fi
      put "$file" "$to"
      SH

    RESTORE = <<-'SH'
      if [ ! -e "$2" ]; then exit 0; fi
      if [ -s "$2" ]; then put "$1" "$(cat "$2")"; else rm -f "$1"; fi
      SH

    def initialize(context : Context, id : String, targets : Array(String), @port : Int32, @canary : Bool = false)
      super(context, id, targets)
    end

    def run(target : String, log : Log) : Nil
      script(target, SWAP, [file, before, "#{container(proxy.role)}:#{@port}"])
    end

    def undo(target : String, log : Log) : Nil
      script(target, RESTORE, [file, before])
    end

    private def file : String
      Names.upstream(service, @canary)
    end

    private def before : String
      "#{home}/before/#{plan.id}/upstream#{"-canary" if @canary}"
    end

    # Hosts that serve different releases must not be left like that.
    def turn_back_when_unreachable? : Bool
      !@canary
    end

    private def host_name : String
      @canary ? proxy.canary_host : proxy.host
    end

    def effect : String
      "send the traffic of #{host_name} to #{container(proxy.role)}"
    end

    def undo_effect : String?
      previous = plan.previous
      return "stop serving #{host_name}" if @canary || previous.nil?
      "send the traffic back to #{container(proxy.role, previous)}"
    end
  end
end
