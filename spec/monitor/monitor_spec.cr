require "../spec_helper"
require "../support/fake_hosts"
require "azu"
require "../../src/flint/monitor"

private FILE = <<-YAML
  service: shop
  image: shop
  roles:
    web: { hosts: [web1, web2], port: 4000 }
  proxy: { host: shop.example.com, tls: { mode: off } }
  accessories: { db: { type: redis, version: 7, host: data1 } }
  YAML

private def meter(now : Int64, *durations : Float64) : Flint::Monitor::Meter
  Flint::Monitor::Meter.new(now - 3600).tap { |meter| durations.each { |ms| meter.add(ms, now: now) } }
end

private def recorder(&)
  with_dir { |dir| yield Flint::Monitor::Recorder.new(File.join(dir, "monitor.json")), File.join(dir, "monitor.json") }
end

private def answer(app : String, disk : String = "1000 500 500") : String
  <<-TEXT
    now 1000000000
    load 0.42 4
    memory 8388608 4194304
    disk #{disk}
    container shop-web-261230-120000-bbbb web 261230-120000-bbbb
    container shop-db db -
    stats shop-web-261230-120000-bbbb 12.34% 210.5MiB / 7.6GiB
    stats shop-db 0.10% 1GiB / 7.6GiB
    app shop-web-261230-120000-bbbb #{app}
    TEXT
end

private def snapshot(at : Int64, route : String = "GET /orders/:id") : String
  meter = meter(at, 10.0, 10.0, 200.0)
  meter.add(2000.0, failed: true, now: at)
  rate = meter.rate(at)
  Flint::Monitor::Snapshot.new(at, at - 100, 100_i64, 50_000_000_i64, 1_i64, rate, [Flint::Monitor::Snapshot::Route.new(route, rate)],
    Flint::Monitor::Snapshot::Database.new(rate, 1_i64, 3, 20), [Flint::Monitor::Snapshot::Queue.new("mail", rate)]).to_json
end

private def monitor(web : String, option : String = "--once") : {Int32, String, String}
  hosts = FakeHosts.new
  hosts.answers["docker stats"] = Flint::Result.new(0, web, "")
  with_dir do |dir|
    File.write(File.join(dir, "deploy.yml"), FILE)
    return run_on(hosts, dir, "monitor", option)
  end
  raise "unreachable"
end

describe Flint::Monitor::Meter do
  it "answers percentiles a fifth too high at most, whatever the size of the duration" do
    [0.2, 3.0, 47.0, 900.0, 61_000.0].each do |ms|
      found = meter(1000, ms).rate(1000).p50_ms.should_not be_nil
      found.should be >= ms * 0.999
      found.should be <= ms * 1.21
    end
    rate = meter(1000, *Tuple.new(1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 1.0, 100.0)).rate(1000)
    (rate.p50_ms || 0.0).should be < 2
    (rate.p95_ms || 0.0).should be > 90
  end

  it "forgets after a minute, and keeps the totals" do
    meter = Flint::Monitor::Meter.new(0)
    60.times { |second| meter.add(1.0, failed: second < 30, now: 1000_i64 + second) }
    meter.rate(1059).per_second.should be_close(1.0, 0.1)
    meter.rate(1059).failed_per_second.should be_close(0.5, 0.1)
    later = meter.rate(1059 + 65)
    later.per_second.should eq 0
    later.p95_ms.should be_nil
    {later.total, later.errors}.should eq({60, 30})
  end

  it "does not spread the first seconds of a process over a minute" do
    meter = Flint::Monitor::Meter.new(1000)
    10.times { meter.add(1.0, now: 1002) }
    meter.rate(1002).per_second.should eq 5.0
  end
end

private def failing_statement(file : String, sql : String) : Nil
  schema = CQL::Schema.define(:monitored, "sqlite3://#{file}", CQL::Adapter::SQLite) do
    table(:x) { primary :id, Int64 }
  end
  schema.exec(sql)
rescue
end

describe Flint::Monitor::Recorder do
  it "hears what Azu reports, and writes no address, statement or parameter" do
    recorder do |recorder, file|
      Azu::Instrumentation.isolate do
        recorder.listen
        Azu::Instrumentation.report_response(Azu::Instrumentation::RequestEvent.new("GET", "/orders/:id", "/orders/7?token=hunter2", 500, 12.milliseconds, nil))
        Azu::Instrumentation.report_response(Azu::Instrumentation::RequestEvent.new("GET", nil, "/wp-admin", 404, 1.millisecond, nil))
        # CQL itself, as Azu keeps no statement outside development.
        failing_statement("#{file}.db", "select * from users where email = 'ada@example.com'")
        CQL::Telemetry.unsubscribe("flint.monitor")
        recorder.query(80.0, false)
        Azu::JobStore.instance.record("1", "mail", "failed", "SendMail", nil, 5.0, "no such user ada@example.com")
        Azu::JobStore.instance.record("2", "mail", "enqueued")
      end
      recorder.write
      text = File.read(file)
      %w[hunter2 ada@ select /orders/7 wp-admin SendMail].each { |word| text.should_not contain word }
      File.info(file).permissions.value.should eq 0o600

      found = Flint::Monitor::Snapshot.parse?(text).should_not be_nil
      requests = found.requests.should_not be_nil
      {requests.total, requests.errors}.should eq({2, 1})
      found.routes.map(&.route).should eq ["GET /orders/:id"]
      database = found.database.should_not be_nil
      {database.rate.total, database.rate.errors, database.slow}.should eq({2, 1, 1})
      found.queues.map { |queue| {queue.name, queue.rate.total, queue.rate.errors} }.should eq [{"mail", 1, 1}]
      found.memory_bytes.should_not be_nil
    end
  end

  it "leaves the file to the process that serves" do
    recorder do |task, file|
      other = snapshot(Time.utc.to_unix)
      File.write(file, other)
      task.write
      File.read(file).should eq other
      File.write(file, snapshot(Time.utc.to_unix - 60))
      task.write
      Flint::Monitor::Snapshot.parse?(File.read(file)).should_not be_nil
    end
  end
end

describe "flint monitor" do
  it "shows the servers, the containers and what the app says" do
    code, output, _ = monitor(answer(snapshot(1_000_000_000)))
    code.should eq 0
    output.should contain "web1  load 0.42 on 4 CPUs, memory 4.0 GB of 8.0 GB, disk 50% full"
    output.should match /web +261230-120000-bbbb +12.34% CPU +210 MB \(heap 47 MB\) +0.07\/s p50 .* FAILED req .*, 3 of 20 connections/
    output.should match /db +0.1% CPU +1.0 GB/
    output.should match /Slowest routes\n +GET \/orders\/:id/
    output.should match /Jobs\n +mail .* 4 since the start, 1 failed/
  end

  it "says what is missing: the app's part, and room on the disk" do
    _, output, _ = monitor(answer("", "1000 950 50"))
    output.should contain "THE DISK IS NEARLY FULL"
    output.should contain %(require "flint/monitor")
  end

  it "takes nothing old, and no name that could play with a terminal" do
    monitor(answer(snapshot(1_000_000_000 - 60)))[1].should contain "No container says"
    _, output, _ = monitor(answer(snapshot(1_000_000_000, "GET /\e[2J")))
    output.should_not contain "\e"
    monitor(answer("{\"v\":1}"))[0].should eq 0
  end

  it "answers one document" do
    code, output, _ = monitor(answer(snapshot(1_000_000_000)), "--json")
    code.should eq 0
    hosts = JSON.parse(output)["hosts"].as_a
    hosts.map(&.["host"].as_s).should eq %w[web1 web2 data1]
    hosts[0]["containers"][1]["app"]["requests"]["total"].should eq 4
  end
end
