require "ecr"
require "random/secure"
require "./base"
require "../config/workdir"
require "../init/azu_app"
require "../accessories/local"

module Flint::Commands
  class Init < Base
    @azu = false
    @direct = false
    @server = "203.0.113.10"
    @domain = "app.example.com"
    @image : String?
    @app : AzuApp?
    @config : Config?
    @written = [] of String
    @changed = [] of String
    @todo = [] of String

    # The keys an app signs its own cookies and tokens with: any random value will do. Others belong to a service.
    OWN_KEYS = %w[CSRF_SECRET SESSION_SECRET INERTIA_SECRET MCP_SECRET]

    def name : String
      "init"
    end

    def summary : String
      "Write a deploy.yml, and for an Azu app what its image needs"
    end

    def notes : String
      <<-TEXT
        With --azu, for an app made with `azu new`, it also writes a Dockerfile and a .dockerignore when there are none,
        and src/release_tasks.cr: with it the image runs the migrations (`./app db:migrate`) and the jobs (`./app worker`).
        What the app declares with `Azu.infrastructure` becomes accessories and secrets, with passwords made up here.
        One line in the app's main file requires it. A file that exists is kept; a deploy.yml that exists stops it.
        TEXT
    end

    protected def options(parser : OptionParser) : Nil
      parser.on("--azu", "Prepare an app made with `azu new`") { @azu = true }
      parser.on("--server HOST", "The server to deploy to") { |host| @server = host }
      parser.on("--domain NAME", "The app's public host name") { |host| @domain = host }
      parser.on("--image NAME", "The image's name, with its registry (default: from the GitHub remote)") { |image| @image = image }
      parser.on("--direct", "Use no registry: the image goes to the server over SSH") { @direct = true }
      config_option(parser)
    end

    def execute : Nil
      raise UsageError.new("--direct uses no registry: leave out --image") if @direct && @image
      raise UsageError.new("#{@config_path} is there already. Delete it first to start over") if File.exists?(@config_path)
      @app = AzuApp.new(dir) if @azu
      file = render
      # Checked before the first file is written: a bad --server or --image changes nothing.
      @config = Config.parse(file, @config_path)
      write(File.basename(@config_path), file)
      @app.try { |app| prepare(app) }
      ignore_in_images
      keep_secrets
      advise
      report
    end

    private def dir : String
      File.dirname(File.expand_path(@config_path))
    end

    private def app : AzuApp?
      @app
    end

    private def path(name : String) : String
      File.join(dir, name)
    end

    # Writes a file that is not there yet.
    private def write(name : String, text : String, permissions : Int32 = 0o644) : Nil
      return if File.exists?(path(name))
      Dir.mkdir_p(File.dirname(path(name)))
      File.write(path(name), text, permissions)
      @written << name
    end

    # --- what the templates ask for

    private def service : String
      name = (app.try(&.name) || File.basename(dir)).downcase.gsub(/[^a-z0-9]+/, '-').strip('-')[0, 40].rstrip('-')
      name.matches?(/\A[a-z]/) ? name : "app-#{name}".rstrip('-')
    end

    private def image : String
      @image ||= @direct ? service : begin
        origin = Exec.run(["git", "-C", dir, "remote", "get-url", "origin"]).stdout.strip rescue ""
        found = origin.match(/github\.com[:\/]([^\/]+)\/([^\/]+?)(?:\.git)?\z/)
        found ? "ghcr.io/#{found[1]}/#{found[2]}".downcase : "ghcr.io/acme/#{service}"
      end
    end

    # A registry with a host name, which asks for a login; nil for one on localhost and for Docker Hub.
    private def registry : String?
      server = image.partition('/').first
      server if image.includes?('/') && server.includes?('.')
    end

    private def username : String
      image.split('/')[1]
    end

    private def port : Int32
      app.try(&.port) || 4000
    end

    private def secrets : Array(String)
      app.try(&.secrets) || [] of String
    end

    private def servers : Array(Declared::Resource)
      app.try(&.declared.servers) || [] of Declared::Resource
    end

    # The name of the secret with the password of an accessory.
    private def password(server : Declared::Resource) : String
      "#{server.accessory.upcase}_PASSWORD"
    end

    private def render : String
      ECR.render("#{__DIR__}/../init/templates/deploy.yml.ecr")
    end

    # --- the Azu app

    private def prepare(app : AzuApp) : Nil
      write("Dockerfile", ECR.render("#{__DIR__}/../init/templates/dockerfile.ecr"))
      write(".dockerignore", {{ read_file("#{__DIR__}/../init/templates/dockerignore") }})
      return unless app.schema || app.jobs?
      write("src/release_tasks.cr", ECR.render("#{__DIR__}/../init/templates/release_tasks.cr.ecr"))
      # The compiler wants the directory, also before the first migration.
      write("src/db/migrations/.gitkeep", "") if app.schema && Dir.glob(path("src/db/migrations/*.cr")).empty?
      require_tasks(app)
    end

    # The main file requires the app first; the tasks go right after that.
    private def require_tasks(app : AzuApp) : Nil
      lines = File.read_lines(path(app.main), chomp: false)
      return if lines.any?(&.includes?("release_tasks"))
      start = lines.index(&.matches?(AzuApp::START)) || 0
      last = lines[0, start].rindex(&.starts_with?("require "))
      if File.dirname(app.main) != "src" || last.nil?
        @todo << "Require src/release_tasks.cr in #{app.main}, after the app and before the server starts"
        return
      end
      lines.insert(last + 1, "# `db:migrate` and the like, for the deployed image: they end the process before the server starts.\nrequire \"./release_tasks\"\n")
      File.write(path(app.main), lines.join)
      @changed << app.main
    end

    # --- secrets

    private def ignore_in_images : Nil
      file = path(".dockerignore")
      lines = File.file?(file) ? File.read_lines(file) : [] of String
      return if lines.any? { |line| Workdir.ignored_by?(line) }
      return write(".dockerignore", ".flint\n") if lines.empty?
      File.write(file, ".flint\n#{File.read(file)}")
      @changed << ".dockerignore"
    end

    private def keep_secrets : Nil
      Dir.mkdir_p(path(Workdir::NAME))
      Workdir.ignore(dir)
      names = secrets
      names += ["REGISTRY_TOKEN"] if registry
      made_up = OWN_KEYS.to_h { |name| {name, Random::Secure.hex(32)} }.merge(addresses)
      names += addresses.keys
      values = names.uniq.map { |name| "#{name}=#{made_up[name]?}\n" }
      write(".flint/secrets.env", "# Read by flint on this machine. Git and the image never see it; keep a copy somewhere safe.\n#{values.join}", 0o600)
      blank = names - made_up.keys
      @todo << "Fill in #{blank.join(", ")} in .flint/secrets.env" unless blank.empty?
    end

    # The passwords of the accessories, and the addresses that have them.
    private getter addresses : Hash(String, String) do
      servers.each_with_object({} of String => String) do |server, found|
        next unless config = @config
        secret = Random::Secure.hex(24)
        found[password(server)] = secret
        accessory = Accessory.for(server.accessory, config, LocalTransport.new, Secrets.new(config.secrets, {} of String => String)).as(ServerAccessory)
        found[server.variable] = accessory.url(secret, "#{accessory.container}:#{accessory.port}")
      end
    end

    private def advise : Nil
      unknown = [] of String
      unknown << "the server (#{@server})" if @server == "203.0.113.10"
      unknown << "the domain (#{@domain})" if @domain == "app.example.com"
      unknown << "the image (#{image})" if image.starts_with?("ghcr.io/acme/")
      @todo.unshift("Put your own values into #{@config_path}: #{unknown.join(", ")}") unless unknown.empty?
      @todo << "Commit, then run `flint setup`#{", `flint accessory boot`" unless servers.empty?} and `flint deploy`"
    end

    private def report : Nil
      return stdout.puts({ok: true, written: @written, changed: @changed, todo: @todo}.to_json) if json?
      @written.each { |file| stdout.puts "wrote    #{file}" }
      @changed.each { |file| stdout.puts "changed  #{file}" }
      stdout.puts "\nNext"
      @todo.each_with_index(1) { |step, number| stdout.puts "  #{number}. #{step}" }
    end
  end
end
