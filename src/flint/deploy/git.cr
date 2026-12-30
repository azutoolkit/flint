require "../ssh/exec"

module Flint
  # The commit a directory is at.
  record Git, commit : String, dirty : Bool do
    NONE = "no-git"

    # The files of `path` that are in the repository.
    def self.tracked(dir : String, path : String) : Array(String)
      Exec.run(["git", "-C", dir, "ls-files", "--", path]).stdout.lines
    rescue File::NotFoundError
      [] of String
    end

    def self.read(dir : String) : Git
      head = Exec.run(["git", "-C", dir, "rev-parse", "--short=12", "HEAD"])
      return Git.new(NONE, false) unless head.success?
      changes = Exec.run(["git", "-C", dir, "status", "--porcelain"])
      Git.new(head.stdout.strip, !changes.stdout.blank?)
    rescue File::NotFoundError
      Git.new(NONE, false)
    end
  end
end
