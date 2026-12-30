require "../spec_helper"
require "../../src/flint/ssh/transport"

private NASTY = ["a b", "it's", "$(touch /tmp/pwned)", "`id`", "; rm -rf x", "\"q\"", "new\nline", "", "-e", "\\", "*", "é"]

describe Flint::Command do
  it "hands every word over as it is, through a shell" do
    show = %q(for word in "$@"; do printf '%s\0' "$word"; done)
    result = Flint::Exec.run(["sh", "-c", Flint::Command.script(show, NASTY).to_shell])
    result.stdout.split('\0')[0...-1].should eq NASTY
  end
end

describe Flint::Exec do
  it "feeds stdin, separates the streams and reports lines as they come" do
    lines = [] of String
    result = Flint::Exec.run(["sh", "-c", "cat; echo oops >&2; exit 3"], "one\ntwo", ->(line : String) { lines << line; nil })
    result.should eq Flint::Result.new(3, "one\ntwo", "oops\n")
    lines.sort.should eq %w[one oops two]
    result.problem.should eq "oops"
  end

  it "kills a program that takes too long" do
    started = Time.instant
    expect_raises(Flint::Exec::TimedOut) { Flint::Exec.run(["sleep", "30"], timeout: 100.milliseconds) }
    (Time.instant - started).should be < 5.seconds
  end

  it "copes with a program that does not read its input" do
    Flint::Exec.run(["true"], "x" * 1_000_000).success?.should be_true
  end
end

describe Flint::SSHTransport do
  it "asks ssh for a verified connection without prompts, and ends the options before the host" do
    ssh = Flint::SSHTransport.new(Flint::Config::SSH.from_json(%({"user":"deploy","port":2222,"identity":"/k","config":"/c"})))
    args = ssh.arguments("example.com")
    args.should contain "StrictHostKeyChecking=yes"
    args.should contain "BatchMode=yes"
    args.last(4).should eq ["-l", "deploy", "--", "example.com"]
    ssh.close
  end

  it "tells a connection that failed from a command that failed" do
    with_dir do |dir|
      fake = File.join(dir, "ssh")
      File.write(fake, "#!/bin/sh\necho 'connect to host h port 22: Connection refused' >&2\nexit ${CODE:-255}\n")
      File.chmod(fake, 0o755)
      ssh = Flint::SSHTransport.new(Flint::Config::SSH.from_json(%({"user":"root"})), fake)
      expect_raises(Flint::Saga::Unreachable, "h: connect to host h port 22: Connection refused") { ssh.run("h", Flint::Command.new(["id"])) }
      File.write(fake, "#!/bin/sh\necho no >&2\nexit 7\n")
      ex = expect_raises(Flint::Transport::Failed, "no") { ssh.run!("h", Flint::Command.new(["id"])) }
      ex.result.status.should eq 7
      ssh.close
    end
  end

  it "packs an image and hands it to ssh, and the answer is ssh's" do
    with_dir do |dir|
      {"docker" => "[ \"$DOCKER_HOST $1 $2\" = 'unix:///there save shop:1' ] && printf layers", "ssh" => "(zstd -dc || gzip -dc) 2>/dev/null; exit 3"}.each do |name, body|
        File.write(File.join(dir, name), "#!/bin/sh\n#{body}\n", 0o755)
      end
      ssh = Flint::SSHTransport.new(Flint::Config::SSH.from_json(%({"user":"root"})), File.join(dir, "ssh"))
      env = {"DOCKER_HOST" => "unix:///there", "PATH" => "#{dir}:#{ENV["PATH"]}"} of String => String?
      result = ssh.run("h", Flint::Command.new(["docker", "load"], image: Flint::Command::Image.new("shop:1", env)))
      {result.status, result.stdout}.should eq({3, "layers"})
      ssh.close
    end
  end

  it "leads to the host's Docker, and says when it cannot" do
    with_dir do |dir|
      fake = File.join(dir, "ssh")
      File.write(fake, <<-'SH', 0o755)
        #!/bin/sh
        for word in "$@"; do
          case "$word" in *:/var/run/docker.sock) touch "${word%%:*}"; exec sleep 30;; esac
        done
        SH
      ssh = Flint::SSHTransport.new(Flint::Config::SSH.from_json(%({"user":"root"})), fake)
      socket = ssh.docker("h")["DOCKER_HOST"].to_s
      ssh.docker("h")["DOCKER_HOST"].should eq socket
      File.exists?(socket.lchop("unix://")).should be_true
      ssh.close
      File.write(fake, "#!/bin/sh\necho 'administratively prohibited' >&2\nexit 255\n")
      refused = Flint::SSHTransport.new(Flint::Config::SSH.from_json(%({"user":"root"})), fake)
      expect_raises(Flint::Saga::Unreachable, "h: administratively prohibited") { refused.docker("h") }
      refused.close
    end
  end
end
