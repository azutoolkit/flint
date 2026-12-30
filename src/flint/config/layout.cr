require "./shape"

module Flint
  struct Config
    HOSTNAME = /\A(?=.{1,253}\z)[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\z/
    ENV_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/

    # The whole of deploy.yml.
    LAYOUT = begin
      env_name = Text.new("", ENV_NAME, "an environment variable name")
      command = List.new(Text.new, "The program and its arguments, one list item each; no shell is involved", min: 1)

      registry = Record.new("Where the image goes between the build and the hosts")
        .field("mode", Choice.new(%w[remote direct], "remote: push to a registry and pull on the hosts; direct: no registry, the image goes over SSH"), default: "remote")
        .field("server", Text.new("The registry's address; Docker Hub when left out", /\A[A-Za-z0-9.-]+(?::\d{1,5})?\z/, "a registry address such as ghcr.io"))
        .field("username", Text.new("Who logs in; leave it out for a registry without a login"))
        .field("password", Record.new("The secret that holds the password").field("secret", env_name, required: true))

      ssh = Record.new("How the hosts are reached. Jump hosts and keys can also stay in ~/.ssh/config")
        .field("user", Text.new("", /\A[A-Za-z_][A-Za-z0-9_.-]{0,31}\z/, "a user name"), default: "root")
        .field("port", Whole.new(1_i64..65_535_i64))
        .field("identity", Text.new("The private key file"))
        .field("config", Text.new("An ssh_config file to use in place of ~/.ssh/config"))

      role = Record.new("Containers that run the image with one command")
        .field("hosts", List.new(Text.new("", HOSTNAME, "a host name or an IPv4 address"), "", min: 1, unique: true), required: true)
        .field("port", Whole.new(1_i64..65_535_i64, "The port the app listens on, inside the container"))
        .field("command", command)

      tls = Record.new("Certificates")
        .field("mode", Choice.new(%w[auto edge off], "auto: Let's Encrypt, for one web host; edge: one server has the certificate and spreads the traffic over the web hosts; off: plain HTTP, behind a proxy that has TLS"), default: "auto")
        .field("node", Text.new("edge: the server that visitors reach. It can be one of the web hosts", HOSTNAME, "a host name or an IPv4 address"))
        .field("addresses", Table.new(HOSTNAME, "a host of the proxied role", Text.new("", HOSTNAME, "a host name or an IPv4 address"), "edge: where the node reaches a web host, when that is not its name under `roles`"), default: "{}")

      proxy = Record.new("The public side of the app")
        .field("role", Text.new("The role that gets the traffic"), default: "web")
        .field("host", Text.new("The public host name", HOSTNAME, "a host name"), required: true)
        .field("canary_host", Text.new("Where a release waiting at the canary gate is reached; canary.<host> when left out", HOSTNAME, "a host name"))
        .field("health", Text.new("A path that answers 200 once the app can take traffic", /\A\/[!-~]*\z/, "a path that starts with /"), default: "/health")
        .field("tls", tls, default: "{}")

      migrate = Record.new("Runs once, in the new image, before the new release gets traffic")
        .field("command", command, required: true)
        .field("role", Text.new("The role whose first host runs it; the proxied role when left out"))
        .field("snapshot", Text.new("The accessory to save right before the migration"))
        .field("on_failure", Choice.new(%w[keep restore], "What a deploy that fails does with the database. restore: put the snapshot back, which loses what the old release wrote since"), default: "keep")

      deploy = Record.new("How a release replaces the one before")
        .field("canary_gate", Flag.new("Wait for `flint promote` before the new release gets traffic"), default: "false")
        .field("health_timeout", Duration.new(1_i64..3600_i64, "How long a new release has to become healthy"), default: "60s")
        .field("settle_time", Duration.new(1_i64..3600_i64, "How long a new container without public traffic has to stay up before the old one stops"), default: "15s")
        .field("drain_timeout", Duration.new(1_i64..3600_i64, "How long the old release has to finish its work after SIGTERM"), default: "30s")
        .field("retain_releases", Whole.new(1_i64..50_i64, "How many releases stay on the hosts to roll back to"), default: "3")
        .field("parallel", Whole.new(1_i64..100_i64, "How many hosts are worked on at once"), default: "10")

      builder = Record.new("How the image is built")
        .field("context", Text.new, default: ".")
        .field("dockerfile", Text.new, default: "Dockerfile")
        .field("platform", Choice.new(%w[linux/amd64 linux/arm64], "The hosts' architecture when left out"))
        .field("host", Text.new("A server that builds, over SSH, in place of this machine", HOSTNAME, "a host name or an IPv4 address"))
        .field("args", Table.new(ENV_NAME, "a build argument name", Text.new, "Build arguments. They stay in the image: no secrets"), default: "{}")

      env = Record.new("The containers' environment")
        .field("clear", Table.new(ENV_NAME, "an environment variable name", Text.new, "Values anyone may read"), default: "{}")
        .field("secret", List.new(env_name, "Names only: the values come from the environment or from `secrets`", unique: true), default: "[]")

      secrets = Record.new("Where secret values are read. A variable of the shell that runs flint wins over both")
        .field("file", Text.new("A file of NAME=value lines, kept out of git"), default: ".flint/secrets.env")
        .field("command", List.new(Text.new, "A program that prints NAME=value lines, such as `op inject` or `doppler secrets download`"), default: "[]")

      secret = Record.new("").field("secret", env_name, required: true)
      backup = Record.new("When the data is saved, and where to besides the host")
        .field("at", Text.new("Every day at this time, in UTC; by hand only when left out", /\A(?:[01]\d|2[0-3]):[0-5]\d\z/, "a time such as 03:00"))
        .field("keep", Whole.new(1_i64..365_i64, "How many backups stay on the host"), default: "7")
        .field("to", Text.new("A bucket that gets a copy of each backup", /\As3:\/\/[a-z0-9][a-z0-9.-]{1,61}[a-z0-9](?:\/[A-Za-z0-9._-]+)*\z/, "an address such as s3://bucket/path"))
        .field("endpoint", Text.new("The S3 service, when it is not Amazon's", /\Ahttps?:\/\/[A-Za-z0-9.-]+(?::\d{1,5})?\z/, "an address such as https://account.r2.cloudflarestorage.com"))
        .field("region", Text.new("", /\A[a-z0-9-]{1,40}\z/, "a region"), default: "us-east-1")
        .field("access_key", secret)
        .field("secret_key", secret)
      accessory = Record.new("A database or a store that the app needs. It is started by `flint accessory boot`, and no deploy touches it")
        .field("type", Choice.new(%w[postgres redis sqlite], "sqlite: a file in a volume of the app; it has backups and no container"), required: true)
        .field("host", Text.new("The server it runs on", HOSTNAME, "a host name or an IPv4 address"), required: true)
        .field("version", Text.new("The version of the official image, such as 17", /\A\d+(?:\.\d+){0,2}\z/, "a version number"))
        .field("image", Text.new("Another image with the same database, with its tag, in place of `version`", /\A[a-z0-9][A-Za-z0-9._:\/-]*:[A-Za-z0-9_.-]+\z/, "an image with a tag such as pgvector/pgvector:pg17"))
        .field("volume", Text.new("The Docker volume with the data; <service>-<name> when left out", /\A[A-Za-z0-9][A-Za-z0-9_.-]+\z/, "a volume name"))
        .field("file", Text.new("sqlite: the database file, inside the volume", /\A(?!.*\.\.)[A-Za-z0-9_][A-Za-z0-9_.\/-]*\z/, "a path inside the volume such as shop.db"))
        .field("database", Text.new("postgres: the name of the database and of its user; the service's name when left out", /\A[a-z_][a-z0-9_]{0,50}\z/, "a name of lower-case letters, digits and underscores"))
        .field("password", secret)
        .field("publish", Text.new("Also listen on this address of the host, for containers on other hosts. It should be a private one", /\A\d{1,3}(?:\.\d{1,3}){3}:\d{1,5}\z/, "an address and a port such as 10.0.0.1:5432"))
        .field("args", List.new(Text.new, "More arguments for the server, such as [-c, shared_buffers=1GB]"), default: "[]")
        .field("backup", backup, default: "{}")

      preview = Record.new("Where `flint preview up` puts the app of a pull request, with databases and secrets of its own")
        .field("host", Text.new("The server the previews run on, best not one that serves the app", HOSTNAME, "a host name or an IPv4 address"), required: true)
        .field("domain", Text.new("A preview is at <name>.<domain>: point *.<domain> at the host", HOSTNAME, "a host name"), required: true)
        .field("ttl", Duration.new(3600_i64..7_776_000_i64, "How long after its last `up` a preview is taken away by itself"), default: "7d")
        .field("tls", tls, default: "{}")
        .field("env", Table.new(ENV_NAME, "an environment variable name", Text.new, "Values that differ from env. A name of env.secret can be here too"), default: "{}")
        .field("secrets", Record.new("Where a preview's secret values are read, never where the app's are")
          .field("file", Text.new("A file of NAME=value lines, kept out of git"), default: ".flint/preview.env")
          .field("command", List.new(Text.new, "A program that prints NAME=value lines"), default: "[]"), default: "{}")
        .field("addresses", Table.new(ENV_NAME, "an environment variable name", Text.new, "Which variable gets the address of which accessory. What an Azu app declares needs no line"), default: "{}")

      Record.new("Flint's deploy.yml")
        .field("service", Text.new("The app's name on the hosts", /\A[a-z](?:[a-z0-9-]{0,38}[a-z0-9])?\z/, "a name of lower-case letters, digits and dashes"), required: true)
        .field("image", Text.new("The image's name, without a tag", /\A[a-z0-9]+(?:[._-][a-z0-9]+)*(?::\d{1,5})?(?:\/[a-z0-9]+(?:(?:[._]|__|-+)[a-z0-9]+)*)*\z/, "an image name without a tag"), required: true)
        .field("registry", registry, default: "{}")
        .field("ssh", ssh, default: "{}")
        .field("roles", Table.new(/\A[a-z][a-z0-9]{0,19}\z/, "a role name of lower-case letters and digits", role, "What runs where", min: 1), required: true)
        .field("proxy", proxy)
        .field("env", env, default: "{}")
        .field("volumes", List.new(Text.new("", /\A(?:[A-Za-z0-9][A-Za-z0-9_.-]+|\/[^:]*):\/[^:]+(?::ro)?\z/, "a volume such as shop-data:/data"), "What outlives a release: `name:/path` or `/on/the/host:/path`. Every host has its own", unique: true), default: "[]")
        .field("secrets", secrets, default: "{}")
        .field("migrate", migrate)
        .field("deploy", deploy, default: "{}")
        .field("builder", builder, default: "{}")
        .field("accessories", Table.new(/\A[a-z][a-z0-9]{0,19}\z/, "a name of lower-case letters and digits", accessory, "Databases and stores next to the app"), default: "{}")
        .field("preview", preview)
    end

    def self.json_schema : JSON::Any
      schema = LAYOUT.json_schema.as_h
      JSON::Any.new({"$schema" => JSON::Any.new("https://json-schema.org/draft/2020-12/schema"), "title" => JSON::Any.new("deploy.yml")}.merge(schema))
    end
  end
end
