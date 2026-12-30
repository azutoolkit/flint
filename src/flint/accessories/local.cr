require "socket"
require "./state"
require "../ssh/exec"
require "../declared"

module Flint
  # Runs the scripts of a host on this machine.
  class LocalTransport < Transport
    def run(host : String, command : Command, log : (String -> Nil)? = nil) : Result
      Exec.run(command.argv, command.input, log, command.timeout)
    rescue ex : Exec::TimedOut
      raise Error.new(ex.message.to_s)
    end

    def follow(host : String, command : Command, &_block : String -> Nil) : Nil
      raise NotImplementedError.new("follow")
    end

    def attach(host : String, command : Command, tty : Bool) : Int32
      raise NotImplementedError.new("attach")
    end

    def docker(host : String) : Hash(String, String?)
      {} of String => String?
    end
  end

  # The accessories of deploy.yml for the app under development: the same images and settings, on this machine only, with
  # data of their own and a password that is no secret.
  class LocalAccessories
    PASSWORD = "development"
    ADDRESS  = "127.0.0.1"

    # `variable` is what the app reads.
    record Running, name : String, variable : String, url : String, started : Bool do
      include JSON::Serializable
    end

    ASK = <<-'SH'
      docker version --format '{{.Server.Version}}' >/dev/null || exit 1
      docker network inspect flint-net >/dev/null 2>&1 || docker network create flint-net >/dev/null
      docker container inspect --format '{{.State.Status}} {{index .Config.Labels "flint.settings"}} {{range .HostConfig.PortBindings}}{{(index . 0).HostPort}}{{end}}' "$container" 2>/dev/null || true
      SH

    STOP = <<-'SH'
      if [ "$(docker container inspect --format '{{.State.Running}}' "$container" 2>/dev/null)" = true ]; then
        docker stop --time 60 "$container" >/dev/null; echo stopped
      fi
      SH

    @config : Config
    # The variables the app declares, by accessory.
    @declared : Hash(String, String)

    def initialize(config : Config, @transport : Transport = LocalTransport.new, declared : Declared = Declared.new([] of Declared::Resource))
      @taken = [] of Int32
      @config = declared.complete(config)
      @declared = declared.served_by(@config).to_h { |resource, name| {name, resource.variable} }
    end

    # Those that run as a server. A SQLite file is the app's own business.
    def names : Array(String)
      @config.accessories.reject { |_, accessory| accessory.type == "sqlite" }.keys
    end

    def start : Array(Running)
      names.map do |name|
        first = accessory(name, nil)
        state, settings, port = first.script(ASK, timeout: 1.minute).strip.split(' ').concat(["", "", ""]).first(3)
        port = port.to_i? if state == "running" || port.to_i?.try { |number| free?(number) }
        accessory = accessory(name, port.as?(Int32) || free(first.port))
        started = state != "running" || settings != accessory.digest
        accessory.boot if started
        Running.new(name, variable(name), url(accessory), started)
      end
    end

    # Answers the names of those that ran.
    def stop : Array(String)
      names.select { |name| accessory(name, nil).script(STOP, timeout: 2.minutes).includes?("stopped") }
    end

    # `shop-dev` in place of `shop`: the containers and the volumes are others than those of a server on this machine.
    private def accessory(name : String, port : Int32?) : ServerAccessory
      document = JSON.parse(@config.to_json).as_h
      service = document["service"].as_s
      document["service"] = JSON::Any.new("#{service}-dev")
      settings = document["accessories"][name].as_h
      settings["database"] = JSON::Any.new(settings["database"]?.try(&.as_s?) || service.tr("-", "_")) if settings["type"] == "postgres"
      settings["volume"] = JSON::Any.new(nil)
      settings["publish"] = JSON::Any.new(port.try { |number| "#{ADDRESS}:#{number}" })
      document["accessories"] = JSON::Any.new({name => JSON::Any.new(settings)})
      config = Config.from_json(document.to_json)
      passwords = config.accessories[name].secrets.to_h { |secret| {secret, PASSWORD} }
      Accessory.for(name, config, @transport, Secrets.new(config.secrets, passwords)).as(ServerAccessory)
    end

    # What the app declares. Otherwise `DATABASE_URL` and `REDIS_URL`, as an Azu app reads them; `<NAME>_...` for the
    # second of a kind.
    private def variable(name : String) : String
      @declared[name]? || begin
        type = @config.accessories[name].type
        variable = type == "postgres" ? "DATABASE_URL" : "REDIS_URL"
        first = names.find { |one| @config.accessories[one].type == type && !@declared.has_key?(one) } == name
        first && !@declared.values.includes?(variable) ? variable : "#{name.upcase}_#{variable}"
      end
    end

    private def url(accessory : ServerAccessory) : String
      password = accessory.settings.password ? PASSWORD : nil
      accessory.url(password, accessory.settings.publish.to_s)
    end

    private def free(wanted : Int32) : Int32
      port = (wanted..wanted + 200).find { |number| free?(number) } || raise Error.new("No free port near #{wanted}")
      @taken << port
      port
    end

    private def free?(port : Int32) : Bool
      return false if @taken.includes?(port)
      TCPServer.new(ADDRESS, port).close
      true
    rescue Socket::Error
      false
    end
  end
end
