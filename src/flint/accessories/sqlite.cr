require "./accessory"

module Flint
  # A file in a volume of the app. Python's image has SQLite; a host has no program for it that one can count on.
  class SQLite < Accessory
    def image : String
      "python:3.13-alpine"
    end

    def address : String?
    end

    def blank? : Bool
      script(%(docker run --rm --network none --volume "$volume:/data" "$image" sh -c '[ -e "$1" ] || echo blank' sh "/data/$file")).includes?("blank")
    end

    def suffix : String
      "db.gz"
    end

    PYTHON = <<-'SH'
      python() { docker run --rm --interactive --network none --volume "$volume:/data" --volume "$dir:/backups:ro" "$image" python - "$@"; }

      SH

    # `VACUUM INTO` sees one moment of the database while the app writes on.
    def dump : String
      PYTHON + <<-'SH'
        dump() {
          python "/data/$file" <<'PY'
        import gzip, os, shutil, sqlite3, sys
        path = sys.argv[1]
        if not os.path.exists(path): sys.exit(f"there is no {path[6:]} in the volume")
        sqlite3.connect(path, timeout=60).execute("VACUUM INTO '/tmp/copy'")
        with open("/tmp/copy", "rb") as copy, gzip.GzipFile(fileobj=sys.stdout.buffer, mode="wb") as out: shutil.copyfileobj(copy, out)
        PY
        }

        SH
    end

    # SQLite's own backup, in the other direction: one transaction, which the app's open connections see like any other.
    def restore : String
      PYTHON + <<-'SH'
        restore() {
          python "/backups/${1##*/}" "/data/$file" <<'PY'
        import gzip, os, shutil, sqlite3, sys
        source, path = sys.argv[1:]
        with gzip.open(source) as packed, open("/tmp/copy", "wb") as copy: shutil.copyfileobj(packed, copy)
        copy = sqlite3.connect("/tmp/copy")
        if copy.execute("PRAGMA integrity_check").fetchone() != ("ok",): sys.exit("the backup is damaged")
        new = not os.path.exists(path)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        live = sqlite3.connect(path, timeout=60)
        copy.backup(live)
        live.close()
        if new:
            owner = os.stat("/data")
            os.chown(path, owner.st_uid, owner.st_gid)
        PY
        }

        SH
    end

    def verify : String
      PYTHON + <<-'SH'
        verify() {
          python "/backups/${1##*/}" <<'PY'
        import gzip, shutil, sqlite3, sys
        with gzip.open(sys.argv[1]) as packed, open("/tmp/copy", "wb") as copy: shutil.copyfileobj(packed, copy)
        db = sqlite3.connect("/tmp/copy")
        if db.execute("PRAGMA integrity_check").fetchone() != ("ok",): sys.exit("the backup is damaged")
        tables = [name for (name,) in db.execute("SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")]
        rows = sum(db.execute('SELECT count(*) FROM "%s"' % name.replace('"', '""')).fetchone()[0] for name in tables)
        print(f"{len(tables)} tables, {rows} rows")
        PY
        }

        SH
    end
  end
end
