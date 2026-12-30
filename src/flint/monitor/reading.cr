require "./snapshot"
require "../deploy/names"
require "../ssh/transport"

module Flint
  module Monitor
    # How a host and the service's containers on it are now.
    struct Reading
      include JSON::Serializable

      record Container, name : String, role : String, release : String?, cpu_percent : Float64, memory_bytes : Int64, app : Snapshot? do
        include JSON::Serializable
      end

      ASK = <<-'SH'
        echo "now $(date +%s)"
        echo "load $(cut -d' ' -f1 /proc/loadavg) $(getconf _NPROCESSORS_ONLN)"
        echo "memory $(awk '/^MemTotal/ { total = $2 } /^MemAvailable/ { free = $2 } END { print total, free }' /proc/meminfo)"
        echo "disk $(df -Pk "$1" | awk 'NR == 2 { print $2, $3 + 0, $4 }')"
        containers=$({ docker ps --filter "label=flint.service=$2" --format '{{.Names}} {{.Label "flint.role"}} {{.Label "flint.release"}}'
          docker ps --filter label=flint.accessory --format '{{.Label "flint.accessory"}} {{.Names}}' | while read -r label name; do
            case $label in "$2"/*) echo "$name ${label#*/} -";; esac; done; } | grep -v ' migrate ' || true)
        [ -n "$containers" ] || exit 0
        printf '%s\n' "$containers" | sed 's/^/container /'
        printf '%s\n' "$containers" | cut -d' ' -f1 | xargs docker stats --no-stream --format 'stats {{.Name}} {{.CPUPerc}} {{.MemUsage}}'
        printf '%s\n' "$containers" | while read -r name _ release; do
          [ "$release" != - ] || continue
          echo "app $name $(docker exec "$name" head -c "$4" "$3" </dev/null 2>/dev/null | tr '\n' ' ')"
        done
        SH

      getter host : String
      getter load = 0.0
      getter cpus = 1
      getter memory_bytes = 0_i64
      getter memory_available_bytes = 0_i64
      getter disk_bytes = 0_i64
      getter disk_available_bytes = 0_i64
      getter containers = [] of Container

      def self.ask(transport : Transport, host : String, service : String) : Reading
        command = Command.script(ASK, [Names::ROOT, service, Snapshot::FILE, (Snapshot::MAXIMUM + 1).to_s])
        new(host, transport.run!(host, command))
      end

      def initialize(@host : String, answer : String)
        found = [] of {String, String, String}
        stats, apps = {} of String => {Float64, Int64}, {} of String => String
        now = Time.utc
        answer.scrub.each_line do |line|
          key, _, value = line.partition(' ')
          words = value.split(' ', remove_empty: true)
          case key
          when "now"       then now = Time.unix(words[0].to_i64)
          when "container" then found << {words[0], words[1], words[2]}
          when "stats"     then stats[words[0]] = {words[1].rchop('%').to_f? || 0.0, Reading.bytes(words[2])}
          when "app"       then apps[words[0]] = words[1..].join(' ')
          else                  measure(key, words)
          end
        end
        @containers = found.sort.map do |name, role, release|
          cpu, memory = stats[name]? || {0.0, 0_i64}
          Container.new(name, role, release == "-" ? nil : release, cpu, memory, apps[name]?.try { |text| Snapshot.parse?(text, now) })
        end
      end

      private def measure(key : String, words : Array(String)) : Nil
        case key
        when "load"   then @load, @cpus = words[0].to_f, words[1].to_i
        when "memory" then @memory_bytes, @memory_available_bytes = words[0].to_i64 * 1024, words[1].to_i64 * 1024
        when "disk"   then @disk_bytes, @disk_available_bytes = (words[1].to_i64 + words[2].to_i64) * 1024, words[2].to_i64 * 1024
        end
      end

      UNITS = {"KIB" => 1024_i64, "MIB" => 1024_i64 ** 2, "GIB" => 1024_i64 ** 3, "TIB" => 1024_i64 ** 4, "B" => 1_i64}

      # Docker's `210.3MiB`.
      def self.bytes(text : String) : Int64
        match = text.match(/\A([\d.]+)([A-Za-z]+)\z/) || return 0_i64
        ((match[1].to_f? || 0.0) * (UNITS[match[2].upcase]? || 1_i64)).to_i64
      end

      def disk_percent : Int32
        disk_bytes == 0 ? 0 : (100 - disk_available_bytes * 100 // disk_bytes).to_i
      end
    end
  end
end
