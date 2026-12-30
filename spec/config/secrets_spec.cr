require "../spec_helper"

private def source(file = "s.env", command = [] of String)
  Flint::Config::SecretSource.from_json({file: file, command: command}.to_json)
end

private NO_ENV = {} of String => String

describe Flint::Secrets do
  it "takes the shell's variable over the command, and the command over the file" do
    with_dir do |dir|
      File.write(File.join(dir, "s.env"), "A=file\nB=file\nC=\"two\\nlines\"\n")
      secrets = Flint::Secrets.new(source(command: ["printf", "A=command\nB=command\n"]), {"A" => "shell"}, dir)
      secrets.fetch(%w[A B C]).map(&.reveal).should eq ["shell", "command", "two\nlines"]
    end
  end

  it "names every missing secret and where it looked" do
    with_dir do |dir|
      ex = expect_raises(Flint::Secrets::Missing) { Flint::Secrets.new(source, {"A" => "", "B" => "x"}, dir).fetch(%w[A B C]) }
      ex.names.should eq %w[A C]
      ex.message.to_s.should contain "s.env (there is no such file)"
    end
  end

  it "never shows a value" do
    secret = Flint::Secret.new("KEY", "hunter2")
    [secret.to_s, secret.inspect, {secret: secret}.to_json, [secret].to_s].each(&.should_not contain("hunter2"))
  end

  it "says which command failed, or is not installed" do
    expect_raises(Flint::Error, "secrets command false failed") { Flint::Secrets.new(source(command: ["false"]), NO_ENV)["A"] }
    expect_raises(Flint::Error, "is it installed?") { Flint::Secrets.new(source(command: ["no-such-program"]), NO_ENV)["A"] }
  end

  it "does not repeat a value in a parse error" do
    with_dir do |dir|
      File.write(File.join(dir, "s.env"), "A=1\nB=\"hunter2\n")
      ex = expect_raises(Flint::EnvFile::ParseError) { Flint::Secrets.new(source, NO_ENV, dir)["A"] }
      ex.message.should eq "s.env:2: unterminated quote"
    end
  end
end
