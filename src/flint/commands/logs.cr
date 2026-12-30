require "./containers"

module Flint::Commands
  class Logs < ContainerCommand
    @lines = 100
    @follow = false
    @since : String?

    # $1 the container, $2 how many lines, $3 since when.
    READ = %(docker logs --timestamps --tail "$2" ${3:+--since "$3"} "$1" 2>&1)

    # Follows every running container of the service, also those a deploy starts later and those Docker starts again.
    # The connection's end is the end of stdin: then the whole group of processes goes, or a quiet app would leave one
    # behind on the host.
    FOLLOW = <<-'SH'
      service=$1; role=$2; lines=$3; release=$4
      follow() {
        docker logs --follow --tail "$2" "$1" 2>&1 || true
        while at=$(date +%s); sleep 1; [ "$(docker container inspect --format '{{.State.Status}}' "$1" 2>/dev/null)" != exited ]; do
          docker logs --follow --since "$at" "$1" 2>&1 || break
        done
      }
      {
        seen=" "
        while :; do
          for name in $(docker ps --filter "label=flint.service=$service" ${role:+--filter "label=flint.role=$role"} ${release:+--filter "label=flint.release=$release"} --format '{{.Label "flint.role"}}/{{.Names}}'); do
            case "$seen" in
              *" $name "*) ;;
              *) seen="$seen$name "; follow "${name#*/}" "$lines" | sed -u "s/^/${name%%/*} /" & ;;
            esac
          done
          lines=all
          sleep 2
        done
      } &
      cat >/dev/null
      kill 0
      SH

    record Line, at : String, host : String, role : String, release : String, text : String do
      include JSON::Serializable
    end

    def name : String
      "logs"
    end

    def summary : String
      "Show what the containers print, of every host together"
    end

    def arguments : String
      "[ROLE]"
    end

    def arity : Range(Int32, Int32)
      0..1
    end

    def notes : String
      "`flint logs migrate` shows what the last migration printed. What the app prints is shown as it is, secrets included."
    end

    protected def options(parser : OptionParser) : Nil
      super
      parser.on("-n COUNT", "--lines COUNT", "The last lines of each container (default: 100)") do |count|
        @lines = count.to_i?.try { |number| number if number >= 0 } || raise ArgumentError.new("--lines takes a number, not #{count}")
      end
      parser.on("--since WHEN", "Not older than this: 10m, 2h or a time such as 2026-01-31T10:00:00Z") { |time| @since = time }
      parser.on("-f", "--follow", "Go on with new lines, also through a deploy, until Ctrl-C") { @follow = true }
    end

    def work : Nil
      role = positional.first?
      return follow(role) if @follow
      found = containers(role)
      raise none(role) if found.empty?
      lines = FanOut.map(found, config.deploy.parallel) { |one| read(one) }
      lines = lines.flatten.sort_by!(&.at)
      return stdout.puts({ok: true, service: config.service, lines: lines}.to_json) if json?
      width = found.max_of(&.label.size)
      lines.each { |line| show(line.role, line.host, line.text, width) }
    end

    private def read(one : Found) : Array(Line)
      command = Command.script(READ, [one.container.name, @lines.to_s, @since.to_s])
      transport.run!(one.host, command).scrub.lines.map do |line|
        at, _, text = line.partition(' ')
        Line.new(at, one.host, one.container.role, one.container.release, text)
      end
    end

    private def show(role : String, host : String, text : String, width : Int32) : Nil
      label = "#{role}@#{host}".ljust(width)
      stdout.puts "#{label}  #{text}"
    end

    private def follow(role : String?) : Nil
      raise UsageError.new("--follow does not end, and --json prints one document: use one of them") if json?
      raise UsageError.new("--follow goes on from now: --since is for reading back") if @since
      {Signal::INT, Signal::TERM, Signal::HUP}.each(&.trap { transport.close; exit 130 })
      targets = hosts(role)
      width = targets.max_of(&.size) + (role || config.roles.keys.max_by(&.size)).size + 1
      command = Command.script(FOLLOW, [config.service, role.to_s, @lines.to_s, @release.to_s])
      FanOut.each(targets, targets.size) do |host|
        transport.follow(host, command) { |line| show(host, line, width) }
      end
    end

    # A line that begins with the role. A method, as Crystal 1.22 cannot always compile this assignment in a block in a
    # block ("BUG: missing var").
    private def show(host : String, line : String, width : Int32) : Nil
      role, _, text = line.partition(' ')
      show(role, host, text, width)
      stdout.flush
    end
  end
end
