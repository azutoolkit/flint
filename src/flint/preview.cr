require "./accessories/state"
require "./declared"

module Flint
  # The app of a pull request, as a service of its own. It is made from deploy.yml and shares nothing with the app: its
  # containers, volumes, databases and secrets are other ones.
  class Preview
    # A name is also the first part of a host name.
    NAME = /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/

    # Another database of the app would be found by one of these.
    STORES = /\A(?:postgres(?:ql)?|mysql|mariadb|rediss?|mongodb(?:\+srv)?|amqps?):\/\//

    # `12` is the pull request 12.
    def self.name(text : String) : String
      name = text.matches?(/\A\d+\z/) ? "pr-#{text}" : text
      raise UsageError.new("#{text.inspect} is no name for a preview: use the number of a pull request, or lower-case letters, digits and dashes") unless name.matches?(NAME)
      name
    end

    def self.service(app : Config, name : String) : String
      service = "#{app.service}-#{name}"
      raise UsageError.new("#{service} is longer than the 40 characters a service may have") if service.size > 40
      service
    end

    getter app : Config
    getter settings : Config::Preview
    getter name : String
    getter service : String
    # Which accessory's address goes in which variable.
    getter addresses : Hash(String, String)
    # What a deploy of the preview follows.
    getter config : Config { derive }

    def initialize(@app : Config, @name : String, declared : Declared = Declared.new([] of Declared::Resource))
      @settings = app.preview || raise Error.new("deploy.yml has no `preview`: say where previews run, with a host and a domain")
      @service = Preview.service(app, name)
      @addresses = declared.served_by(app).to_h { |one, accessory| {one.variable, accessory} }.merge(settings.addresses)
    end

    # --- the configuration

    private def derive : Config
      changes = {
        service: service, roles: roles, proxy: proxy, env: environment, secrets: settings.secrets, accessories: accessories,
        volumes: app.volumes.map { |volume| volume.starts_with?('/') ? volume : volume.sub(/\A[^:]+/) { |name| volume(name) } },
      }
      document = JSON.parse(app.to_json).as_h.merge(JSON.parse(changes.to_json).as_h)
      document.delete("preview")
      document["deploy"] = changed(document["deploy"], {canary_gate: false, retain_releases: 1})
      document["migrate"]?.try { |migrate| document["migrate"] = changed(migrate, {snapshot: nil, on_failure: "keep"}) }
      Config.from_json(document.to_json)
    end

    private def changed(settings : JSON::Any, changes) : JSON::Any
      JSON::Any.new(settings.as_h.merge(JSON.parse(changes.to_json).as_h))
    end

    private def roles
      app.roles.transform_values { |role| {hosts: [settings.host], port: role.port, command: role.command} }
    end

    private def proxy
      proxy = app.proxy || raise Error.new("deploy.yml has no proxy, so nobody could see a preview")
      {role: proxy.role, host: host_name, health: proxy.health, tls: settings.tls}
    end

    def host_name : String
      "#{name}.#{settings.domain}"
    end

    def url : String
      "#{settings.tls.auto? ? "https" : "http"}://#{host_name}"
    end

    # What preview.env says wins over env, also over a secret there; an address wins over both.
    private def environment
      clear = app.env.clear.merge(settings.env).reject(addresses.keys)
      {clear: clear, secret: (app.env.secret + addresses.keys).uniq.reject { |variable| clear.has_key?(variable) }}
    end

    private def volume(name : String) : String
      "#{service}-#{name.lchop("#{app.service}-")}"
    end

    # The accessories that something in the preview uses. They have no backups, and no address outside the host.
    private def accessories
      app.accessories.select { |name, accessory| accessory.type == "sqlite" || addresses.has_value?(name) }.to_h do |name, accessory|
        sqlite = accessory.type == "sqlite"
        volume = accessory.volume.try { |own| volume(own) } if sqlite
        password = {secret: Preview.password(name)} unless sqlite
        {name, {type: accessory.type, host: settings.host, version: accessory.version, image: accessory.image, volume: volume, file: accessory.file,
                database: accessory.database, password: password, args: accessory.args, backup: {keep: 1, region: "us-east-1"}}}
      end
    end

    # The name of the secret that holds the password Flint makes for an accessory.
    def self.password(accessory : String) : String
      "FLINT_PREVIEW_#{accessory.upcase}"
    end

    # --- the secrets

    # The passwords are in the containers of the databases and nowhere else: one that runs is asked, a new one gets a
    # new password. The registry is the app's, and so is its login.
    def secrets(transport : Transport, dir : String) : Secrets
      own = Secrets.new(app.secrets, dir: dir)
      given = {} of String => String
      app.registry.password.try { |password| given[password.secret] = own[password.secret].reveal }
      servers(transport, Secrets.new(settings.secrets, dir: dir)).each do |server|
        password = found(server) || Random::Secure.hex(24)
        given[Preview.password(server.name)] = password
        addresses.each { |variable, name| given[variable] = server.url(password, "#{server.container}:#{server.port}") if name == server.name }
      end
      Secrets.new(settings.secrets, dir: dir, given: given).tap { |secrets| check(secrets, own) }
    end

    private def servers(transport : Transport, secrets : Secrets) : Array(ServerAccessory)
      config.accessories.keys.compact_map { |name| Accessory.for(name, config, transport, secrets).as?(ServerAccessory) }
    end

    # $1 the variable with the password. A volume without its container has a password that nobody knows any more.
    PASSWORD = <<-'SH'
      if docker container inspect "$container" >/dev/null 2>&1; then
        docker container inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$container" | sed -n "s/^$1=//p"
      elif docker volume inspect "$volume" >/dev/null 2>&1; then
        echo "the container is gone and its volume $volume is there. Take the preview down first" >&2; exit 1
      fi
      SH

    private def found(server : ServerAccessory) : String?
      server.script(PASSWORD, [server.secret_environment.first_key], timeout: 1.minute).strip.presence
    end

    # Refuses what would lead a preview to the app's own data. It says the variable, never the value.
    private def check(secrets : Secrets, own : Secrets) : Nil
      app_file = own.from_file
      containers = app.accessories.compact_map { |name, accessory| "#{app.service}-#{name}" unless accessory.type == "sqlite" }
      values = config.env.clear.to_a + (config.env.secret - addresses.keys).zip(secrets.fetch(config.env.secret - addresses.keys)).map { |name, secret| {name, secret.reveal} }
      values.each do |variable, value|
        if container = containers.find { |name| value.matches?(/(?<![A-Za-z0-9-])#{name}(?![A-Za-z0-9-])/) }
          raise Error.new("#{variable} leads to #{container}, which is the app's. Give the preview its own with `preview.addresses: { #{variable}: #{container.lchop("#{app.service}-")} }`")
        end
        next unless value.matches?(STORES) && app_file[variable]? == value
        raise Error.new("#{variable} in #{settings.secrets.file} is the app's own, from #{app.secrets.file}. A preview must not change the app's data")
      end
    end
  end
end
