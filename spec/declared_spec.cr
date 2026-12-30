require "./spec_helper"

private alias Declared = Flint::Declared

private SOURCE = <<-CRYSTAL
  require "azu"

  # Azu.infrastructure do
  #   secret "COMMENTED"
  # end
  Azu.infrastructure do
    database :main, url: "DATABASE_URL", engine: :postgres # the orders
    database(:reports,
      engine: :mysql,
      url: "REPORTS_URL",
    )
    # redis :off, url: "OFF_URL"
    redis :job_queue, url: "REDIS_URL"
    redis :cache, url: "REDIS_URL"
    secret "STRIPE_KEY"
  end
  CRYSTAL

private def declared(source : String = SOURCE) : Declared
  Declared.new(Declared.parse(source))
end

private def config(env : String, accessories : String = "{}") : Flint::Config
  Flint::Config.parse("service: shop\nimage: shop\nroles: { web: { hosts: [web1] } }\nenv: #{env}\naccessories: #{accessories}\n")
end

private def secrets(values = {} of String => String) : Flint::Secrets
  Flint::Secrets.new(config("{}").secrets, values)
end

describe Flint::Declared do
  it "reads a declaration from the source, and not from a comment" do
    declared.resources.map { |one| {one.kind, one.name, one.variable, one.engine} }.should eq [
      {"database", "main", "DATABASE_URL", "postgres"}, {"database", "reports", "REPORTS_URL", "mysql"},
      {"redis", "job_queue", "REDIS_URL", nil}, {"redis", "cache", "REDIS_URL", nil}, {"secret", "STRIPE_KEY", "STRIPE_KEY", nil},
    ]
    declared(%(Azu.infrastructure { secret "A" }\nAzu.infrastructure do secret "B" end)).resources.map(&.variable).should eq %w[A B]
    declared("Blog.start").resources.should be_empty
  end

  it "runs one server for two declarations of one address, and none that Flint has not" do
    declared.servers.map(&.name).should eq %w[main job_queue]
  end

  it "finds the accessory of the same name first, and adds what is missing" do
    given = config("{}", %({ queue: { type: redis, host: web1, version: "8" }, main: { type: postgres, host: web1, version: "16", password: { secret: P } } }))
    declared.served_by(given).transform_keys(&.name).should eq({"main" => "main", "job_queue" => "queue"})
    declared.complete(given).accessories.size.should eq 2

    alone = declared.complete(config("{}", %({ main: { type: redis, host: web1, version: "8" } })))
    alone.accessories.transform_values(&.type).should eq({"main" => "redis", "mainpostgres" => "postgres"})
  end

  it "refuses a deploy that lacks something, naming all of it" do
    error = expect_raises(Flint::Error) { declared.check(config("{ clear: { REDIS_URL: 'redis://x' }, secret: [DATABASE_URL] }"), secrets) }
    error.message.to_s.should contain "REPORTS_URL (mysql reports), STRIPE_KEY (secret)"
    error.message.to_s.should_not contain "REDIS_URL"
  end

  it "refuses an address of another kind, without showing it" do
    given = config("{ clear: { REPORTS_URL: 'mysql://x' }, secret: [DATABASE_URL, REDIS_URL, STRIPE_KEY] }")
    values = {"DATABASE_URL" => "sqlite3://hunter2", "REDIS_URL" => "rediss://x", "STRIPE_KEY" => "x"}
    error = expect_raises(Flint::Error) { declared.check(given, secrets(values)) }
    error.message.to_s.should contain "DATABASE_URL (postgres main)"
    error.message.to_s.should_not match /hunter2|REDIS_URL|REPORTS_URL/
    declared.check(given, secrets(values.merge({"DATABASE_URL" => "postgresql://x"})))
  end
end
