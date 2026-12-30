require "digest/sha256"
require "./layout"

module Flint
  # deploy.yml, read and checked. It holds the names of secrets, never a value, so it can be printed and stored.
  struct Config
    include JSON::Serializable

    class Invalid < Flint::Error
      getter problems : Array(Problem)

      def initialize(@problems : Array(Problem), origin : String)
        super(problems.map { |problem| "#{origin}, #{problem}" }.join('\n'))
      end
    end

    struct SecretName
      include JSON::Serializable
      getter secret : String
    end

    struct Registry
      include JSON::Serializable
      getter mode : String
      getter server : String?
      getter username : String?
      getter password : SecretName?

      def direct? : Bool
        mode == "direct"
      end
    end

    struct SSH
      include JSON::Serializable
      getter user : String
      getter port : Int32?
      getter identity : String?
      getter config : String?
    end

    struct Role
      include JSON::Serializable
      getter hosts : Array(String)
      getter port : Int32?
      getter command : Array(String)?
    end

    struct TLS
      include JSON::Serializable
      getter mode : String
      getter node : String?
      getter addresses = {} of String => String

      def auto? : Bool
        mode == "auto"
      end

      def edge? : Bool
        mode == "edge"
      end

      # Whether visitors come with HTTPS to a server of Flint's.
      def https? : Bool
        auto? || edge?
      end
    end

    struct Proxy
      include JSON::Serializable
      getter role : String
      getter host : String
      @canary_host : String?
      getter health : String
      getter tls : TLS

      def canary_host : String
        @canary_host || "canary.#{host}"
      end
    end

    struct Environment
      include JSON::Serializable
      getter clear : Hash(String, String)
      getter secret : Array(String)
    end

    struct SecretSource
      include JSON::Serializable
      getter file : String
      getter command : Array(String)
    end

    struct Migrate
      include JSON::Serializable
      getter command : Array(String)
      getter role : String?
      getter snapshot : String?
      getter on_failure : String = "keep"

      def restore? : Bool
        on_failure == "restore"
      end
    end

    struct Rollout
      include JSON::Serializable
      getter? canary_gate : Bool
      getter health_timeout : Int64
      getter settle_time : Int64
      getter drain_timeout : Int64
      getter retain_releases : Int32
      getter parallel : Int32
    end

    struct Builder
      include JSON::Serializable
      getter context : String
      getter dockerfile : String
      getter platform : String?
      getter host : String?
      getter args : Hash(String, String)
    end

    struct Backup
      include JSON::Serializable
      getter at : String?
      getter keep : Int32
      getter to : String?
      getter endpoint : String?
      getter region : String
      getter access_key : SecretName?
      getter secret_key : SecretName?
    end

    struct Accessory
      include JSON::Serializable
      getter type : String
      getter host : String
      getter version : String?
      getter image : String?
      getter volume : String?
      getter file : String?
      getter database : String?
      getter password : SecretName?
      getter publish : String?
      getter args : Array(String)
      getter backup : Backup

      def secrets : Array(String)
        [password, backup.access_key, backup.secret_key].compact.map(&.secret)
      end
    end

    struct Preview
      include JSON::Serializable
      getter host : String
      getter domain : String
      # Seconds.
      getter ttl : Int64
      getter tls : TLS
      getter env : Hash(String, String)
      getter secrets : SecretSource
      getter addresses : Hash(String, String)
    end

    getter service : String
    getter image : String
    getter registry : Registry
    getter ssh : SSH
    protected setter ssh, deploy
    getter roles : Hash(String, Role)
    getter proxy : Proxy?
    getter env : Environment
    getter volumes : Array(String) = [] of String
    getter secrets : SecretSource
    getter migrate : Migrate?
    getter deploy : Rollout
    getter builder : Builder
    getter accessories = {} of String => Accessory
    getter preview : Preview?

    FILE = "deploy.yml"

    def self.load(path : String = FILE) : Config
      raise Error.new("There is no #{path} here. Run flint in the app's directory, or name the file with --config") unless File.file?(path)
      parse(File.read(path), path)
    end

    def self.parse(source : String, origin : String = FILE) : Config
      problems = [] of Problem
      root = document(source, origin)
      values = LAYOUT.read(root, "", problems)
      raise Invalid.new(problems.sort_by(&.line), origin) unless problems.empty? && values
      config = from_json(values.to_json)
      config.conflicts.each { |path, message| problems << Problem.new(path, line_of(root, path), message) }
      raise Invalid.new(problems, origin) unless problems.empty?
      config
    end

    private def self.document(source : String, origin : String) : YAML::Nodes::Node
      YAML::Nodes.parse(source).nodes.first? || raise Invalid.new([Problem.new("", 1, "the file is empty")], origin)
    rescue ex : YAML::ParseException
      raise Invalid.new([Problem.new("", ex.line_number.to_i, "not valid YAML: #{ex.message}")], origin)
    end

    # The line of the deepest key of `path` that the file has.
    private def self.line_of(node : YAML::Nodes::Node, path : String) : Int32
      line = node.start_line.to_i
      path.split('.').each do |key|
        break unless node.is_a?(YAML::Nodes::Mapping)
        pair = node.nodes.each_slice(2).find { |(name, _)| name.as?(YAML::Nodes::Scalar).try(&.value) == key } || break
        line = pair[0].start_line.to_i
        node = pair[1]
      end
      line
    end

    # Secrets pass through the environment of the shell that starts the container.
    RESERVED_ENV = /\A(?:PATH|HOME|SHELL|IFS|ENV|BASH_ENV|PS4|LD_.*|DOCKER_.*)\z/

    # What the single values cannot show: settings that do not fit together, by path.
    protected def conflicts : Array({String, String})
      found = [] of {String, String}
      proxy_conflicts(found)
      accessories.each { |name, accessory| accessory_conflicts("accessories.#{name}", accessory, found) }
      if (role = migrate.try(&.role)) && !roles.has_key?(role)
        found << {"migrate.role", "there is no role #{role}"}
      end
      migrate.try { |migrate| snapshot_conflicts(migrate, found) }
      preview.try { |preview| preview_conflicts(preview, found) }
      if roles.has_key?("migrate")
        found << {"roles.migrate", "the name migrate is Flint's own"}
      end
      {"env" => env.secret + env.clear.keys, "preview" => preview.try { |one| one.env.keys + one.addresses.keys } || [] of String}.each do |path, names|
        names.each { |name| found << {path, "#{name} would change how docker itself runs on the host"} if name.matches?(RESERVED_ENV) }
      end
      env.secret.each do |name|
        found << {"env.secret", "#{name} is also in env.clear"} if env.clear.has_key?(name)
      end
      if registry.username.nil? != registry.password.nil?
        found << {"registry", "username and password go together"}
      end
      if registry.direct? && (registry.server || registry.username || registry.password)
        found << {"registry", "mode direct uses no registry: leave out server, username and password"}
      end
      found
    end

    private def proxy_conflicts(found : Array({String, String})) : Nil
      return unless proxy = @proxy
      unless role = roles[proxy.role]?
        found << {"proxy.role", "there is no role #{proxy.role}"}
        return
      end
      found << {"roles.#{proxy.role}", "the proxied role needs a port"} unless role.port
      if role.hosts.size > 1 && proxy.tls.auto?
        found << {"proxy.tls", "#{role.hosts.size} web hosts cannot each get the certificate of #{proxy.host}: use one host, mode edge, or mode off behind a load balancer that has TLS"}
      end
      edge_conflicts(proxy.tls, role, found)
      found << {"proxy.canary_host", "it is the same as host"} if proxy.canary_host == proxy.host
    end

    private def edge_conflicts(tls : TLS, role : Role, found : Array({String, String})) : Nil
      return found << {"proxy.tls", "node and addresses are for mode edge"} if !tls.edge? && (tls.node || !tls.addresses.empty?)
      return unless tls.edge?
      found << {"proxy.tls", "mode edge needs a node: the server that visitors reach"} unless tls.node
      tls.addresses.each_key do |host|
        found << {"proxy.tls.addresses.#{host}", "#{host} is no host of the proxied role"} unless role.hosts.includes?(host)
      end
    end

    private def snapshot_conflicts(migrate : Migrate, found : Array({String, String})) : Nil
      if (name = migrate.snapshot) && !accessories.has_key?(name)
        found << {"migrate.snapshot", "there is no accessory #{name}"}
      end
      return unless migrate.restore?
      found << {"migrate.on_failure", "restore needs a snapshot: name the accessory"} unless migrate.snapshot
      if deploy.canary_gate?
        found << {"migrate.on_failure", "restore does not go with deploy.canary_gate: the old release writes for as long as the gate waits, and all of that would be lost"}
      end
    end

    private def preview_conflicts(preview : Preview, found : Array({String, String})) : Nil
      found << {"preview", "there is no proxy, so nobody could see a preview"} unless proxy
      found << {"preview.tls", "a preview has one server: use mode auto or off"} if preview.tls.edge? || preview.tls.node
      preview.addresses.each do |variable, name|
        type = accessories[name]?.try(&.type)
        found << {"preview.addresses.#{variable}", "there is no accessory #{name}"} unless type
        found << {"preview.addresses.#{variable}", "#{name} is a file and has no address"} if type == "sqlite"
      end
      volumes.each do |volume|
        next if !volume.starts_with?('/') || volume.ends_with?(":ro")
        found << {"preview", "a preview would write to #{volume.partition(':').first} of its host, which could be the app's: use a volume with a name, or `:ro`"}
      end
    end

    # What each type needs, and what would do nothing with it.
    NEEDED  = {"postgres" => %w[password], "redis" => [] of String, "sqlite" => %w[volume file]}
    UNKNOWN = {"postgres" => %w[file], "redis" => %w[file database], "sqlite" => %w[version image database password publish]}

    private def accessory_conflicts(path : String, accessory : Accessory, found : Array({String, String})) : Nil
      given = JSON.parse(accessory.to_json).as_h
      type = accessory.type
      NEEDED[type].each { |key| found << {path, "#{type} needs #{key}"} unless given[key]? }
      UNKNOWN[type].each { |key| found << {"#{path}.#{key}", "#{type} has no #{key}"} if given[key]? }
      type == "sqlite" ? file_conflicts(path, accessory, found) : image_conflicts(path, accessory, found)
      backup_conflicts("#{path}.backup", accessory.backup, found)
    end

    private def file_conflicts(path : String, accessory : Accessory, found : Array({String, String})) : Nil
      volume = accessory.volume || return
      return if volumes.any?(&.starts_with?("#{volume}:"))
      found << {"#{path}.volume", "the service has no volume #{volume}"}
    end

    private def image_conflicts(path : String, accessory : Accessory, found : Array({String, String})) : Nil
      return if accessory.version.nil? != accessory.image.nil?
      found << {path, "give a version or an image, one of them"}
    end

    private def backup_conflicts(path : String, backup : Backup, found : Array({String, String})) : Nil
      if backup.to
        found << {path, "a bucket needs access_key and secret_key"} unless backup.access_key && backup.secret_key
      elsif backup.endpoint || backup.access_key || backup.secret_key
        found << {path, "endpoint and keys do nothing without `to`"}
      end
    end

    # Every secret that the file names.
    def secret_names : Array(String)
      (env.secret + [registry.password.try(&.secret)].compact + accessories.values.flat_map(&.secrets)).uniq
    end

    # Every machine that `flint setup` makes ready.
    def machines : Array(String)
      (all_hosts + [builder.host, preview.try(&.host)].compact + accessories.values.map(&.host)).uniq
    end

    # Every host, in one order, so two deploys that lock several hosts cannot wait for each other.
    def hosts : Array(String)
      roles.values.flat_map(&.hosts).uniq!.sort!
    end

    # The hosts, and the server in front of them.
    def all_hosts : Array(String)
      (hosts + [edge].compact).uniq!.sort!
    end

    # The server that has the certificate for several web hosts.
    def edge : String?
      proxy.try { |proxy| proxy.tls.node if proxy.tls.edge? }
    end

    # The hosts that get public traffic.
    def web_hosts : Array(String)
      proxy.try { |proxy| roles[proxy.role].hosts } || [] of String
    end

    # Whether the host needs the proxy.
    def proxied?(host : String) : Bool
      web_hosts.includes?(host) || edge == host || preview.try(&.host) == host
    end

    # The host that keeps the copy of every saga's journal.
    def primary : String
      web_hosts.first? || roles.first_value.hosts.first
    end

    # This configuration, with the connection and the timing of another.
    def with_rollout_of(other : Config) : Config
      copy = self
      copy.ssh, copy.deploy = other.ssh, other.deploy
      copy
    end

    # The host the migrations run on.
    def migrate_host : String
      migrate.try(&.role).try { |role| roles[role].hosts.first } || primary
    end

    def digest : String
      Digest::SHA256.hexdigest(to_json)
    end
  end
end
