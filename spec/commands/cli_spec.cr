require "../spec_helper"

describe Flint::CLI do
  Flint::CLI.new.commands.each do |command|
    describe command.name do
      it "shows its help without running" do
        code, output, err = run_flint(command.name, "--help")
        code.should eq 0
        output.should contain "Usage: flint #{command.name}"
        err.should eq ""
      end

      it "refuses an unknown option with exit code 2" do
        code, output, err = run_flint(command.name, "--no-such-option")
        code.should eq 2
        output.should eq ""
        err.should contain "--no-such-option"
      end

      it "answers one JSON document for a wrong call" do
        # Any number of arguments is right for some; none is wrong for those.
        any = command.arity.end == Int32::MAX && command.arity.begin > 0
        code, output, _ = any ? run_flint(command.name, "--json") : run_flint(command.name, "--json", "too", "many", "arguments", "here")
        code.should eq 2
        JSON.parse(output)["ok"].as_bool.should be_false
      end
    end
  end

  it "suggests the command that was meant" do
    code, _, err = run_flint("confg")
    code.should eq 2
    err.should contain "did you mean config?"
  end

  it "describes itself as data" do
    _, output, _ = run_flint("commands")
    JSON.parse(output)["commands"].as_a.map(&.["name"].as_s).should contain "config"
  end

  it "prints a checked configuration, and what is wrong with a bad one" do
    with_dir do |dir|
      path = File.join(dir, "deploy.yml")
      File.write(path, MINIMAL)
      code, output, _ = run_flint("config", "--json", "-c", path)
      code.should eq 0
      JSON.parse(output)["service"].as_s.should eq "shop"
      File.write(path, "service: shop")
      code, _, err = run_flint("config", "-c", path)
      code.should eq 1
      err.should contain "image is missing"
    end
  end
end
