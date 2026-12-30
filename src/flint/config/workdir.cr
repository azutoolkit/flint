require "../error"
require "./config"
require "../deploy/git"

module Flint
  # `.flint`, next to deploy.yml: the journal of the deploys, and secrets.env when the secrets are kept in a file. It
  # must reach neither git nor an image.
  module Workdir
    NAME = ".flint"

    # Keeps the directory out of git, from inside, so no file of the app has to change.
    def self.ignore(dir : String) : Nil
      path = File.join(dir, NAME, ".gitignore")
      File.write(path, "*\n") if Dir.exists?(File.dirname(path)) && !File.exists?(path)
    end

    # Whether a line of a .dockerignore keeps the directory out of the image.
    def self.ignored_by?(line : String, inside : String = NAME) : Bool
      line.strip.strip('/').lchop("**/").in?(NAME, inside, "*", "**")
    end

    def self.check_git(dir : String) : Nil
      tracked = Git.tracked(dir, NAME)
      return if tracked.empty?
      raise Error.new("#{tracked.join(", ")} #{tracked.size == 1 ? "is" : "are"} in git. Run `git rm -r --cached #{NAME}`, and replace the secrets that were in there: the history keeps them")
    end

    # `COPY . .` in a Dockerfile takes everything that .dockerignore does not name.
    def self.check_image(dir : String, builder : Config::Builder) : Nil
      context = File.expand_path(builder.context, dir)
      inside = Path[File.expand_path(NAME, dir)].relative_to(context)
      return if inside.parts.first? == ".."
      # A file named after the Dockerfile wins over the general one.
      files = ["#{File.expand_path(builder.dockerfile, dir)}.dockerignore", File.join(context, ".dockerignore")]
      file = files.find { |path| File.file?(path) }
      return if file && File.read_lines(file).any? { |line| ignored_by?(line, inside.to_posix.to_s) }
      raise Error.new("The secrets in #{NAME} could end up in the image: add a line `#{inside.to_posix}` to #{(file || files.last).lchop("#{File.expand_path(dir)}/")}")
    end
  end
end
