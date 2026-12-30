require "./accessory"

module Flint
  # The saved copies of an accessory: files on its host, and in a bucket when `backup.to` names one.
  class Backups
    record Copy, id : BackupId, size : Int64?, on_host : Bool, in_bucket : Bool

    # Writes to a file of its own name first, so what has a proper name is whole. `last` says how it ended, for
    # `flint accessory list`: nobody watches the timer. Everything here has a name relative to the directory it is in.
    SAVE = <<-'SH'
      suffix=$1; keep=$2
      umask 077; mkdir -p "$dir"; cd "$dir"
      id=$(date -u +%y%m%d-%H%M%S); doing=dump
      trap 'code=$?; if [ "$code" = 0 ]; then echo "ok $id"; else rm -f "./$id.part"; echo "failed $id $doing"; fi > ./last' EXIT
      dump > "./$id.part"
      mv "./$id.part" "./$id.$suffix"
      if docker container inspect "$container-upload" >/dev/null 2>&1; then doing=upload; docker start --attach "$container-upload" >&2; fi
      doing=prune
      if [ "$keep" != all ]; then
        ls | grep -E "^[0-9]{6}-[0-9]{6}\.$suffix\$" | sort -r | tail -n "+$((keep + 1))" | while read -r old; do rm -f "./$old"; done
      fi
      echo "$id"
      SH

    # The same before a migration. Made once, whatever is repeated, and counted by itself: a day with many deploys must not
    # push the daily backups out.
    SNAPSHOT = <<-'SH'
      suffix=$1; keep=$2; id=$3
      umask 077; mkdir -p "$dir"; cd "$dir"
      if [ ! -e "./$id.$suffix" ]; then
        trap 'rm -f "./$id.part"' EXIT
        dump > "./$id.part"
        mv "./$id.part" "./$id.$suffix"
      fi
      ls | grep -E "^[0-9]{6}-[0-9]{6}-[a-z0-9]+\.$suffix\$" | sort -r | tail -n "+$((keep + 1))" | while read -r old; do rm -f "./$old"; done
      SH

    LIST = <<-'SH'
      if [ -d "$dir" ]; then cd "$dir"; for file in *."$1"; do [ ! -e "$file" ] || echo "$(wc -c < "$file") $file"; done; fi
      SH

    # rclone gets its settings and the keys from its environment.
    REMOTE = <<-'SH'
      with_secrets
      umask 077; mkdir -p "$dir"
      docker run --rm --network flint-net --user "$(id -u):$(id -g)" --volume "$dir:/backups" "$@"
      SH

    IMAGE = "rclone/rclone:1.76"

    def initialize(@accessory : Accessory)
    end

    private getter accessory : Accessory
    delegate suffix, to: accessory

    # Saves the data now. `keep` is how many stay, or nil for all.
    def save(keep : Int32? = accessory.settings.backup.keep) : BackupId
      answer = accessory.script(accessory.dump + SAVE, [suffix, (keep || "all").to_s])
      BackupId.parse?(answer.lines.last? || "") || raise Error.new("The backup answered #{answer.inspect}")
    end

    # Saves the data as it is before a release's migration. Answers false when there is nothing to save yet.
    def snapshot(release : String) : Bool
      return false if accessory.blank?
      accessory.script(accessory.dump + SNAPSHOT, [suffix, accessory.settings.backup.keep.to_s, release])
      true
    end

    def snapshot?(release : String) : Copy?
      list(bucket: false).find { |copy| copy.id.text == release }
    end

    # What the timer runs, and the words it gives it.
    def self.program(accessory : Accessory) : {String, Array(String)}
      {"set -eu\n" + Context::PRELUDE + Accessory::VARIABLES + accessory.dump + SAVE,
       accessory.words + [accessory.suffix, accessory.settings.backup.keep.to_s]}
    end

    # Newest first.
    def list(bucket : Bool = true) : Array(Copy)
      sizes = {} of BackupId => Int64
      accessory.script(LIST, [suffix]).each_line do |line|
        size, _, file = line.strip.partition(' ')
        id?(file).try { |id| sizes[id] = size.to_i64 }
      end
      remote = bucket && bucket? ? rclone("lsf", place).lines.compact_map { |file| id?(file.strip) }.to_set : Set(BackupId).new
      (sizes.keys + remote.to_a).uniq.sort!.reverse!.map { |id| Copy.new(id, sizes[id]?, sizes.has_key?(id), remote.includes?(id)) }
    end

    # The backup by its id, or `latest`; also one that only the bucket has.
    def find(wanted : String) : Copy
      copies = list
      copy = wanted == "latest" ? copies.first? : copies.find { |one| one.id.text == wanted }
      copy || raise Error.new(copies.empty? ? "There is no backup of #{accessory.name}" : "There is no backup #{wanted} of #{accessory.name}. `flint accessory list #{accessory.name}` shows them")
    end

    private def fetch(copy : Copy) : Nil
      return if copy.on_host
      rclone("copyto", "#{place}/#{copy.id}.#{suffix}", "/backups/#{copy.id}.part")
      accessory.script(%(cd "$dir"; mv "./$1.part" "./$1.$2"), [copy.id.text, suffix])
    end

    # Puts the backup in place of the data, after saving that. Answers the id of the saved data.
    def restore(copy : Copy) : BackupId?
      fetch(copy)
      before = save(keep: nil) unless accessory.blank?
      accessory.script(accessory.restore + %(restore "$dir/$1"\n), ["#{copy.id}.#{suffix}"])
      before
    end

    # Restores into something that is thrown away, and answers what is in there.
    def verify(copy : Copy) : String
      fetch(copy)
      accessory.script(accessory.verify + %(verify "$dir/$1"\n), ["#{copy.id}.#{suffix}"]).strip.lines.last? || ""
    end

    private def id?(file : String) : BackupId?
      BackupId.parse?(file.rchop(".#{suffix}")) if file.ends_with?(".#{suffix}")
    end

    # --- the bucket

    def bucket? : Bool
      !accessory.settings.backup.to.nil?
    end

    private def place : String
      "TO:#{accessory.settings.backup.to.to_s.lchop("s3://")}/#{accessory.name}"
    end

    private def options : Array(String)
      backup = accessory.settings.backup
      options = ["--env", "HOME=/tmp", "--env", "RCLONE_CONFIG_TO_TYPE=s3", "--env", "RCLONE_CONFIG_TO_PROVIDER=#{backup.endpoint ? "Other" : "AWS"}",
                 "--env", "RCLONE_CONFIG_TO_REGION=#{backup.region}", "--env", "RCLONE_CONFIG_TO_NO_CHECK_BUCKET=true"]
      backup.endpoint.try { |endpoint| options << "--env" << "RCLONE_CONFIG_TO_ENDPOINT=#{endpoint}" }
      keys.each_key { |name| options << "--env" << name }
      options
    end

    private def keys : Hash(String, Config::SecretName?)
      backup = accessory.settings.backup
      {"RCLONE_CONFIG_TO_ACCESS_KEY_ID" => backup.access_key, "RCLONE_CONFIG_TO_SECRET_ACCESS_KEY" => backup.secret_key} of String => Config::SecretName?
    end

    private def rclone(*args : String) : String
      accessory.script(REMOTE, options + [IMAGE] + args.to_a, accessory.values(keys))
    end

    # A container that only waits to be started: it holds the keys, so no file of the host does. It adds what the bucket
    # lacks and deletes nothing there, whatever happens to the host.
    UPLOADER = <<-'SH'
      with_secrets
      umask 077; mkdir -p "$dir"
      docker image inspect "$1" >/dev/null 2>&1 || docker pull --quiet "$1" >/dev/null; shift
      if docker container inspect "$container-upload" >/dev/null 2>&1; then docker rm --force "$container-upload" >/dev/null; fi
      docker create --name "$container-upload" --network flint-net --user "$(id -u):$(id -g)" --volume "$dir:/backups:ro" --log-driver local "$@" >/dev/null
      SH

    NO_UPLOADER = %(if docker container inspect "$container-upload" >/dev/null 2>&1; then docker rm --force "$container-upload" >/dev/null; fi)

    def install_uploader : Nil
      bucket? ? accessory.script(UPLOADER, uploader, accessory.values(keys)) : remove_uploader
    end

    def remove_uploader : Nil
      accessory.script(NO_UPLOADER)
    end

    # What the uploader is made with; without the keys.
    def uploader : Array(String)
      return [] of String unless bucket?
      [IMAGE, "--label", accessory.label] + options + [IMAGE, "copy", "/backups", place, "--include", "*.#{suffix}", "--immutable"]
    end
  end
end
