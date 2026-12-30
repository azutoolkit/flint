require "./spec_helper"

private def keys(schema : JSON::Any) : Array(String)
  own = schema["properties"]?.try(&.as_h) || {} of String => JSON::Any
  nested = own.values + [schema["additionalProperties"]?].compact.select(&.as_h?)
  own.keys + nested.flat_map { |shape| keys(shape) }
end

describe "docs" do
  it "has every key of deploy.yml" do
    page = File.read("docs/deploy-yml.md")
    keys(Flint::Config.json_schema).uniq!.reject { |key| page.matches?(/`(?:.*\b)?#{key}\b/) }.should be_empty
  end

  it "has every command and option" do
    page = File.read("docs/commands.md")
    Flint::CLI.new.commands.each do |command|
      page.should contain "flint #{command.name}"
      command.declared_options.map(&.names.last).reject(&.in?("--help", "--dry-run")).each { |name| page.should contain name }
    end
  end

  it "has examples that parse" do
    %w[README.md docs/getting-started.md].each do |page|
      File.read(page).scan(/^( *)```yaml\n(.*?)^ *```/m).map(&.[2]).select(&.includes?("service:")).each { |yaml| Flint::Config.parse(yaml) }
    end
  end
end
