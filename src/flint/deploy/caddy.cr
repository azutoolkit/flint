require "./names"
require "../ssh/transport"

module Flint
  # The proxy in front of the web containers: one Caddy per host, shared by every service on it.
  #
  # Its configuration changes only when a route does. A release is swapped without touching it: Caddy looks the upstream
  # up in a file for each request, and the file is replaced with a rename. A configuration change makes Caddy reload,
  # which cuts WebSockets and closes a connection whose request it reads in that instant (Go's `net/http` does so in a server
  # that shuts down); the rename does neither.
  class Caddy
    # The admin API has no login, so it listens on a socket only the deploying user can open.
    SOCKET = "#{Names::ROOT}/caddy/run/admin.sock"
    IMAGE  = "caddy:2.11-alpine"

    PRIVATE = %w[10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 127.0.0.0/8 fd00::/8 ::1/128]

    # What Caddy starts with the first time; afterwards it resumes the configuration it had.
    def self.boot_config : String
      {
        admin: {listen: "unix//run/flint/admin.sock|0600"},
        apps:  {http: {
          grace_period: "10s",
          servers:      {
            https: {listen: [":443"], routes: [] of String},
            # Behind a load balancer that ends TLS, the app has to know the visitor's scheme and address.
            http: {listen: [":80"], routes: [] of String, trusted_proxies: {source: "static", ranges: PRIVATE}},
          },
        }},
      }.to_json
    end

    def self.server(config : Config) : String
      config.proxy.try(&.tls.auto?) ? "https" : "http"
    end

    def self.route_id(service : String, canary : Bool = false) : String
      "flint-#{service}#{"-canary" if canary}"
    end

    # How long a WebSocket stays when Caddy reloads, which a new route of any service on the host makes it do. It is long,
    # as the app closes its own when its release goes; Caddy's part is only to forget what is left.
    STREAMS = "24h"

    def self.route(config : Config, proxy : Config::Proxy, canary : Bool = false) : JSON::Any
      file = File.basename(Names.upstream(config.service, canary))
      JSON.parse({
        "@id":    route_id(config.service, canary),
        match:    [{host: [canary ? proxy.canary_host : proxy.host]}],
        terminal: true,
        handle:   [{
          handler:            "reverse_proxy",
          stream_close_delay: STREAMS,
          upstreams:          [{dial: "{file./run/flint/upstreams/#{file}}"}],
        }],
      }.to_json)
    end

    # The route on the server in front of several web hosts: each has the same service behind its own port 80. The one it
    # is on itself is reached directly, so that plain HTTP there still leads to HTTPS.
    def self.edge_route(config : Config, proxy : Config::Proxy, canary : Bool = false) : JSON::Any
      route = route(config, proxy, canary).as_h
      handle = route["handle"][0].as_h
      own = config.web_hosts.includes?(config.edge) ? handle["upstreams"].as_a : [] of JSON::Any
      others = edge_addresses(config, proxy).map { |address| {dial: address} }
      balance = {
        upstreams:      own + JSON.parse(others.to_json).as_a,
        load_balancing: {selection_policy: {policy: "least_conn"}, try_duration: "5s"},
        # A host that does not answer, or whose app is gone, is left out for a while.
        health_checks: {passive: {fail_duration: "10s", max_fails: 3, unhealthy_status: [502]}},
      }
      route["handle"] = JSON.parse([handle.merge(JSON.parse(balance.to_json).as_h)].to_json)
      JSON::Any.new(route)
    end

    # Where the edge reaches the web hosts besides itself.
    def self.edge_addresses(config : Config, proxy : Config::Proxy) : Array(String)
      (config.web_hosts - [config.edge]).map { |host| "#{proxy.tls.addresses[host]? || host}:80" }
    end

    # Caddy did not answer: it opens its admin socket anew with every change, and another service's deploy just made one.
    class Unanswered < Error
    end

    # Caddy opens its socket anew with every change of any service, so several deploys at once cut each other's
    # answers. The pauses grow and differ, about 20 seconds in all.
    ATTEMPTS = 10

    # Prints the status code on the first line, then the body. 000 is a connection that was cut or not yet possible.
    REQUEST = <<-'SH'
      body=$(mktemp); trap 'rm -f "$body"' EXIT
      cut() { case $? in 7|52|55|56) ;; *) exit 1 ;; esac; }
      if [ "$2" = GET ] || [ "$2" = DELETE ]; then
        code=$(curl -sS --max-time 30 --unix-socket "$1" -X "$2" -o "$body" -w '%{http_code}' "http://localhost$3") || cut
      else
        code=$(curl -sS --max-time 30 --unix-socket "$1" -X "$2" -o "$body" -w '%{http_code}' \
          -H 'Content-Type: application/json' -H 'Expect:' --data-binary @- "http://localhost$3") || cut
      fi
      echo "$code"; cat "$body"
      SH

    def initialize(@transport : Transport, @pause : Time::Span = 500.milliseconds)
    end

    private def request(host : String, method : String, path : String, body : String? = nil) : {Int32, String}
      answer = @transport.run!(host, Command.script(REQUEST, [SOCKET, method, path], body))
      code, _, text = answer.partition('\n')
      raise Unanswered.new("Caddy on #{host} does not answer. Run `flint setup`") if code == "000"
      {code.to_i, text}
    end

    private def change(host : String, method : String, path : String, body : String? = nil) : Nil
      code, text = request(host, method, path, body)
      raise Error.new("Caddy on #{host} refused the route: #{text.strip}") unless code == 200
    end

    # The route as Caddy has it and the server it is on, or nil.
    def find(host : String, service : String, canary : Bool = false) : {String, JSON::Any}?
      patiently { look(host, service, canary) }
    end

    private def look(host : String, service : String, canary : Bool) : {String, JSON::Any}?
      code, text = request(host, "GET", "/config/apps/http/servers")
      raise Error.new("Caddy on #{host} does not answer (#{code}). Run `flint setup`") unless code == 200
      id = Caddy.route_id(service, canary)
      JSON.parse(text).as_h.each do |server, settings|
        settings["routes"]?.try(&.as_a?).try(&.each { |route| return {server, route} if route["@id"]? == id })
      end
      nil
    end

    # Makes the route on `server` what `route` says; nil removes it. Nothing is sent when it is so already.
    # An answer that was cut leaves open whether the change was made, so it starts over by looking.
    def set(host : String, service : String, canary : Bool, server : String, route : JSON::Any?) : Nil
      patiently { apply(host, service, canary, server, route) }
    end

    private def patiently(& : -> T) : T forall T
      attempt = 1
      loop do
        return yield
      rescue error : Unanswered
        raise error if attempt == ATTEMPTS
        sleep @pause * attempt * rand(0.5..1.5)
        attempt += 1
      end
    end

    private def apply(host : String, service : String, canary : Bool, server : String, route : JSON::Any?) : Nil
      found = look(host, service, canary)
      return if found.try(&.last) == route && (route.nil? || found.try(&.first) == server)
      id = "/id/#{Caddy.route_id(service, canary)}"
      if found && route && found.first == server
        return change(host, "PATCH", id, route.to_json)
      end
      change(host, "DELETE", id) if found
      change(host, "POST", "/config/apps/http/servers/#{server}/routes", route.to_json) if route
    end
  end
end
