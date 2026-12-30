require "../spec_helper"

# A project as `azu new` writes it, as far as `flint init --azu` reads it.
private def project(extra : Hash(String, String) = {} of String => String, &)
  with_dir do |dir|
    files = {
      "shard.yml"        => "name: blog\ntargets:\n  tasks:\n    main: src/tasks.cr\n  blog:\n    main: src/server.cr\ndependencies:\n  azu: { github: azutoolkit/azu }\n  cql: { github: azutoolkit/cql }\n  sqlite3: { github: crystal-lang/crystal-sqlite3 }\n",
      "src/tasks.cr"     => "Topia.cli(ARGV)\n",
      "src/server.cr"    => "require \"./blog\"\n\n# Start your server\nBlog.start Blog.handlers\n",
      "src/blog.cr"      => "Azu::Env.secret(\"CSRF_SECRET\")\n",
      "src/db/schema.cr" => "# The schema\nBlogDB = Azu::CQL.schema :blog_db do\nend\n",
      ".env.example"     => "PORT=4100\nCSRF_SECRET=\nSESSION_SECRET=\nMAIL_API_KEY=\n",
      ".dockerignore"    => "lib\n",
      ".tool-versions"   => "crystal 1.22.4\n",
    }.merge(extra)
    files.each do |name, text|
      Dir.mkdir_p(File.dirname(File.join(dir, name)))
      File.write(File.join(dir, name), text)
    end
    yield dir
  end
end

private def init(dir : String, *args : String) : {Int32, String, String}
  run_flint("init", "--config", File.join(dir, "deploy.yml"), *args)
end

private def text(dir : String, name : String) : String
  File.read(File.join(dir, name))
end

describe "flint init" do
  it "writes a deploy.yml that is valid, for any app" do
    with_dir do |dir|
      code, output, _ = init(dir, "--json", "--server", "web1", "--domain", "shop.test", "--image", "ghcr.io/ada/shop")
      code.should eq 0
      config = Flint::Config.load(File.join(dir, "deploy.yml"))
      config.hosts.should eq %w[web1]
      config.proxy.try(&.host).should eq "shop.test"
      config.registry.username.should eq "ada"
      config.env.secret.should be_empty
      JSON.parse(output)["written"].as_a.map(&.as_s).should eq %w[deploy.yml .dockerignore .flint/secrets.env]
      text(dir, ".flint/.gitignore").should eq "*\n"
    end
  end

  it "needs no registry with --direct" do
    with_dir do |dir|
      init(dir, "--direct", "--image", "ghcr.io/ada/shop")[0].should eq 2
      code, output, _ = init(dir, "--direct", "--json", "--server", "web1", "--domain", "shop.test")
      code.should eq 0
      config = Flint::Config.load(File.join(dir, "deploy.yml"))
      {config.registry.direct?, config.image}.should eq({true, config.service})
      {output, text(dir, ".flint/secrets.env")}.join.should_not contain "REGISTRY_TOKEN"
    end
  end

  it "changes nothing when deploy.yml exists or a value is wrong" do
    project do |dir|
      init(dir, "--azu", "--server", "not a host")[0].should eq 1
      File.exists?(File.join(dir, "deploy.yml")).should be_false
      File.exists?(File.join(dir, "src/release_tasks.cr")).should be_false
      File.write(File.join(dir, "deploy.yml"), "mine")
      init(dir, "--json")[0].should eq 2
      text(dir, "deploy.yml").should eq "mine"
    end
  end

  it "prepares an Azu app: the image can migrate, and data outlives a release" do
    project do |dir|
      init(dir, "--azu")[0].should eq 0
      config = Flint::Config.load(File.join(dir, "deploy.yml"))
      config.migrate.try(&.command).should eq %w[./blog db:migrate]
      config.volumes.should eq %w[blog-data:/data]
      config.env.clear["DATABASE_URL"].should eq "sqlite3:///data/blog.db"
      config.env.secret.should eq %w[CSRF_SECRET MAIL_API_KEY]
      config.roles["web"].port.should eq 4100
      config.roles.has_key?("worker").should be_false
      text(dir, "src/release_tasks.cr").should contain "BlogDB.migrator"
      text(dir, "src/release_tasks.cr").should_not contain "worker"
      text(dir, "src/server.cr").lines[0].should eq %(require "./blog")
      text(dir, "src/server.cr").lines[2].should eq %(require "./release_tasks")
      text(dir, "Dockerfile").should contain "FROM crystallang/crystal:1.22.4 AS build"
      text(dir, "Dockerfile").should contain "src/server.cr -o bin/blog"
      text(dir, ".dockerignore").should eq ".flint\nlib\n"
    end
  end

  it "makes up the app's own keys and leaves the others to the person" do
    project do |dir|
      _, output, _ = init(dir, "--azu", "--image", "localhost:5000/blog")
      text(dir, ".flint/secrets.env").should match /^CSRF_SECRET=[0-9a-f]{64}\nMAIL_API_KEY=\n/m
      File.info(File.join(dir, ".flint/secrets.env")).permissions.value.should eq 0o600
      output.should contain "Fill in MAIL_API_KEY in"
      output.should_not match /[0-9a-f]{64}/
    end
  end

  it "adds a worker for an app with jobs, and a database that lives elsewhere" do
    shard = "targets: { shop: { main: src/server.cr } }\ndependencies: { azu: {}, cql: {}, pg: {}, joobq: {} }\n"
    project({"shard.yml" => shard, "src/jobs/mail.cr" => "class Mail\nend\n"}) do |dir|
      init(dir, "--azu")
      config = Flint::Config.load(File.join(dir, "deploy.yml"))
      config.roles["worker"].command.should eq %w[./shop worker]
      config.env.secret.should eq %w[CSRF_SECRET MAIL_API_KEY DATABASE_URL REDIS_URL]
      config.volumes.should be_empty
      text(dir, "src/release_tasks.cr").should contain "JoobQ.forge"
    end
  end

  it "gives what the app declares a place: an accessory with its own password, a file, or a secret to fill in" do
    source = <<-CRYSTAL
      Azu.infrastructure do
        database :main_db, url: "MAIN_URL", engine: :postgres
        database :local, url: "LOCAL_URL", engine: :sqlite
        database :old, url: "OLD_URL", engine: :mysql
        redis :jobs, url: "REDIS_URL"
        secret "STRIPE_KEY"
      end
      CRYSTAL
    project({"src/infrastructure.cr" => source}) do |dir|
      _, output, _ = init(dir, "--azu", "--image", "localhost:5000/blog", "--server", "web1")
      config = Flint::Config.load(File.join(dir, "deploy.yml"))
      config.accessories.map { |name, one| {name, one.type, one.host, one.password.try(&.secret)} }.should eq [
        {"maindb", "postgres", "web1", "MAINDB_PASSWORD"}, {"jobs", "redis", "web1", "JOBS_PASSWORD"},
      ]
      config.env.clear["LOCAL_URL"].should eq "sqlite3:///data/blog.db"
      config.env.clear.has_key?("DATABASE_URL").should be_false
      config.env.secret.should eq %w[CSRF_SECRET MAIL_API_KEY MAIN_URL OLD_URL REDIS_URL STRIPE_KEY]

      values = Flint::EnvFile.parse(text(dir, ".flint/secrets.env"), "secrets.env")
      values["MAIN_URL"].should eq "postgres://blog:#{values["MAINDB_PASSWORD"]}@blog-maindb:5432/blog"
      values["REDIS_URL"].should eq "redis://:#{values["JOBS_PASSWORD"]}@blog-jobs:6379"
      values["JOBS_PASSWORD"].should match /\A[0-9a-f]{48}\z/
      output.should contain "Fill in MAIL_API_KEY, OLD_URL, STRIPE_KEY in"
      output.should contain "flint accessory boot"
      output.should_not contain values["MAINDB_PASSWORD"]
      filled = values.merge({"OLD_URL" => "mysql://x", "STRIPE_KEY" => "x"})
      Flint::Declared.read(dir).check(config, Flint::Secrets.new(config.secrets, filled))
    end
  end

  it "keeps the files that are there" do
    project({"Dockerfile" => "FROM mine\n", "src/server.cr" => %(require "./blog"\nrequire "./release_tasks"\nBlog.start\n)}) do |dir|
      init(dir, "--azu")
      text(dir, "Dockerfile").should eq "FROM mine\n"
      text(dir, "src/server.cr").lines.size.should eq 3
    end
  end

  it "says when it is not an Azu app" do
    with_dir { |dir| init(dir, "--azu")[2].should contain "There is no shard.yml" }
    project({"shard.yml" => "name: x\ndependencies: { kemal: {} }\n"}) { |dir| init(dir, "--azu")[2].should contain "does not depend on azu" }
  end
end
