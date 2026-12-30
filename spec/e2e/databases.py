"""PostgreSQL, Redis and SQLite as accessories: saved, restored, checked, by hand and by the host's timer."""
import subprocess, time
import lab
from lab import HOSTS, App, address, on, sh, wait

A = HOSTS[0]
IMAGES = ["postgres:17-alpine", "redis:7-alpine", "python:3.13-alpine", "rclone/rclone:1.76"]
PASSWORD = 'correct-horse "staple" \\ $(id)'
BUCKET = "flint-e2e-bucket"


def settings():
    return f"""
volumes: [keep-data:/data]
accessories:
  db:
    type: postgres
    host: {A}
    image: postgres:17-alpine
    password: {{ secret: DB_PASSWORD }}
    args: [-c, work_mem=8MB]
    backup: {{ at: "03:00", keep: 2, to: s3://backups/keep, endpoint: "http://{address(BUCKET)}:8080", access_key: {{ secret: S3_KEY }}, secret_key: {{ secret: S3_SECRET }} }}
  jobs: {{ type: redis, host: {A}, image: "redis:7-alpine", password: {{ secret: DB_PASSWORD }} }}
  file: {{ type: sqlite, host: {A}, volume: keep-data, file: keep.db }}
"""


def psql(sql):
    return subprocess.run(["docker", "exec", "-i", A, "docker", "exec", "-i", "keep-db", "psql", "-XAtq", "-U", "keep"], input=sql, capture_output=True, text=True, check=True).stdout.strip()


def redis(*words):
    return on(A, f"docker exec keep-jobs redis-cli {' '.join(words)}")


def sqlite(app, sql):
    code = f"import sqlite3; db = sqlite3.connect('/data/keep.db'); print(db.execute({sql!r}).fetchone()); db.commit()"
    return app.flint("exec", "--", "python", "-c", code)["stdout"].strip()


def load(*images):
    for image in images:
        sh("docker", "image", "inspect", image, check=False) or sh("docker", "pull", "-q", image)
    subprocess.run(f"docker save {' '.join(images)} | docker exec -i {A} docker load", shell=True, check=True, capture_output=True)


def equal(found, wanted, what=""):
    assert found == wanted, f"{what}: {found!r} is not {wanted!r}"


def databases():
    sh("docker", "run", "--detach", "--network", lab.NETWORK, "--name", BUCKET, "--label", "flint-e2e=1", IMAGES[3],
       "serve", "s3", "--addr", ":8080", "--auth-key", "key-of-the-bucket,secret-of-the-bucket", "/tmp/s3")
    sh("docker", "exec", BUCKET, "mkdir", "-p", "/tmp/s3/backups")
    load(*IMAGES)
    app = App("keep", hosts=[A], worker=False)
    file = app.dir / "deploy.yml"
    file.write_text(file.read_text() + settings())
    with open(app.dir / ".flint" / "secrets.env", "a") as secrets:
        secrets.write(f"DB_PASSWORD='{PASSWORD}'\nS3_KEY=key-of-the-bucket\nS3_SECRET=secret-of-the-bucket\n")

    app.flint("accessory", "boot", code=2)  # nobody said yes
    first = app.flint("accessory", "boot", "--yes")["accessories"]
    equal([len(one["changed"]) for one in first], [2, 2, 1], first)
    equal(first[0]["address"], "postgres://keep:<DB_PASSWORD>@keep-db:5432/keep")
    equal([one["changed"] for one in app.flint("accessory", "boot", "--yes")["accessories"]], [[], [], []])
    containers = on(A, "docker ps -q --filter label=flint.accessory --no-trunc | sort")

    app.deploy()
    psql("create table orders(id int primary key); insert into orders select generate_series(1, 500)")
    redis("set", "job", "1")
    sqlite(app, "create table notes(text)")
    sqlite(app, "pragma journal_mode=wal")
    sqlite(app, "insert into notes values ('kept')")
    # The app is on the same network and gets in with the password only.
    reach = "import socket; socket.create_connection(('keep-db', 5432), 5); s = socket.create_connection(('keep-jobs', 6379), 5); s.sendall(b'PING\\r\\n'); print(s.recv(99))"
    assert "NOAUTH" in app.flint("exec", "--", "python", "-c", reach)["stdout"]

    seen = {one["name"]: one for one in app.flint("monitor")["hosts"][0]["containers"]}
    assert seen["keep-db"]["memory_bytes"] > 1e6 and seen["keep-jobs"]["role"] == "jobs" and len(seen) == 3, seen

    saved = {one["name"]: one["backup"] for one in app.flint("accessory", "backup")["saved"]}
    equal(app.flint("accessory", "verify", "db")["found"], "1 tables, about 500 rows")
    equal(app.flint("accessory", "verify", "jobs", saved["jobs"])["found"], "1 keys")
    equal(app.flint("accessory", "verify", "file")["found"], "1 tables, 1 rows")

    # Everything is lost; everything comes back, and what was there in between is saved. The app goes on running, with
    # the SQLite file open.
    psql("drop table orders; create table wrong(id int)")
    redis("flushall")
    sqlite(app, "delete from notes")
    held = subprocess.Popen(["docker", "exec", "-i", A, "docker", "exec", "-i", "keep-web-" + app.flint("status")["hosts"][0]["release"], "python", "-c",
                             "import sqlite3, sys, time\ndb = sqlite3.connect('/data/keep.db')\nprint(db.execute('select count(*) from notes').fetchone()[0], flush=True)\nsys.stdin.readline()\nprint(db.execute('select count(*) from notes').fetchone()[0], flush=True)"],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    equal(held.stdout.readline().strip(), "0")
    time.sleep(1)
    app.flint("accessory", "restore", "db", "latest", code=2)
    app.flint("accessory", "restore", "db", code=2)
    wrong = app.flint("accessory", "restore", "db", saved["db"], "--yes")["saved_before"]
    app.flint("accessory", "restore", "jobs", saved["jobs"], "--yes")
    app.flint("accessory", "restore", "file", saved["file"], "--yes")
    equal((psql("select count(*) from orders"), redis("get", "job"), sqlite(app, "select * from notes")), ("500", "1", "('kept',)"))
    held.stdin.write("\n")
    held.stdin.flush()
    equal(held.stdout.readline().strip(), "1", "a connection that was open")
    redis("set", "after", "2")
    on(A, "docker restart keep-jobs")
    wait("Redis with what was written after the restore", lambda: redis("get", "after") == "2")
    app.flint("accessory", "restore", "db", wrong, "--yes")
    equal(psql("select count(*) from wrong"), "0")
    equal(psql("select datname from pg_database where datname like 'keep%'"), "keep")
    app.flint("accessory", "restore", "db", saved["db"], "--yes")

    # A backup that is damaged changes nothing.
    on(A, "cd /var/lib/flint/backups/keep && head -c 900 db/$(ls db | grep dump | tail -1) > db/991231-000000.dump && echo x > jobs/991231-000000.rdb && echo x > file/991231-000000.db.gz")
    for name in ["db", "jobs", "file"]:
        app.flint("accessory", "verify", name, "991231-000000", code=1)
        app.flint("accessory", "restore", name, "991231-000000", "--yes", code=1)
    equal((psql("select count(*) from orders"), redis("get", "job"), sqlite(app, "select * from notes")), ("500", "1", "('kept',)"))
    on(A, "rm /var/lib/flint/backups/keep/*/991231-*")

    # The timer runs the same as the command, keeps two, and says when it failed.
    root = lambda script, check=True: sh("docker", "exec", A, "sh", "-c", script, check=check)
    assert "03:00:00" in root("systemctl list-timers flint-keep-db-backup.timer --all")
    root("systemctl start flint-keep-db-backup.service")
    backups = app.flint("accessory", "list", "db")["backups"]
    equal(sum(one["on_host"] for one in backups), 2, backups)
    assert sum(one["in_bucket"] for one in backups) >= 4, backups
    root("docker stop keep-db")
    root("systemctl start flint-keep-db-backup.service", check=False)
    listed = {one["name"]: one for one in app.flint("accessory", "list")["accessories"]}
    assert listed["db"]["last_backup"].startswith("failed") and listed["db"]["container"] == "exited", listed
    assert "FAILED" in app.start("accessory", "list").communicate(timeout=60)[0]
    app.flint("accessory", "boot", "db", "--yes")

    # The host's copies are gone; the bucket has them.
    on(A, "rm /var/lib/flint/backups/keep/db/*.dump")
    equal(app.flint("accessory", "verify", "db", saved["db"])["found"], "1 tables, about 500 rows")

    # New settings replace the container and keep the data; settings that do not work change nothing.
    text = file.read_text()
    file.write_text(text.replace("work_mem=8MB", "work_mem=9MB"))
    equal(len(app.flint("accessory", "boot", "--yes")["accessories"][0]["changed"]), 1)
    equal(psql("show work_mem; select count(*) from orders"), "9MB\n500")
    file.write_text(text.replace("work_mem=8MB", "work_mem=lots"))
    assert "the old ones are back" in app.flint("accessory", "boot", "--yes", code=1)["error"]
    equal(psql("show work_mem; select count(*) from orders"), "9MB\n500")
    file.write_text(text.replace("work_mem=8MB", "work_mem=9MB"))

    app.flint("accessory", "remove", "db", "--yes")
    equal(root("ls /etc/systemd/system | grep flint-keep || true"), "")
    app.flint("accessory", "boot", "--yes")
    equal(psql("select count(*) from orders"), "500")

    # No deploy touches them, and no password is in a file of the host.
    jobs = on(A, "docker inspect --format '{{.Id}}' keep-jobs")
    app.deploy()
    app.flint("rollback")
    equal(on(A, "docker inspect --format '{{.Id}}' keep-jobs"), jobs)
    equal(root("grep -rlE 'correct-horse|secret-of-the-bucket' /var/lib/flint /etc/systemd || true"), "", "files with a secret")


def a_snapshot_before_a_migration():
    """A deploy that fails puts the database back when deploy.yml says so, and else leaves it to a person."""
    load(IMAGES[2])
    app = App("snap", hosts=[A], worker=False)
    file = app.dir / "deploy.yml"
    text = file.read_text() + f"""
volumes: [snap-data:/data]
accessories: {{ file: {{ type: sqlite, host: {A}, volume: snap-data, file: shop.db, backup: {{ keep: 2 }} }} }}
"""
    file.write_text(text.replace("server.py, migrate]", "server.py, migrate], snapshot: file, on_failure: restore"))
    ran = "import sqlite3; print(','.join(row[0] for row in sqlite3.connect('/data/shop.db').execute('select * from migrations')))"
    migrations = lambda: app.flint("exec", "--", "python", "-c", ran)["stdout"].strip()

    first = app.deploy()["release"]
    equal(app.flint("accessory", "list", "file")["backups"], [], "backups of nothing")
    bad = app.deploy("bad-migration", 1)
    equal((bad["status"], migrations()), ("undone", first))
    equal(app.deploy("sick", 1)["status"], "undone")
    equal(migrations(), first)
    listed = [one["id"] for one in app.flint("accessory", "list", "file")["backups"]]
    equal(len(listed), 4, "two snapshots, and what each restore saved")

    file.write_text(text.replace("server.py, migrate]", "server.py, migrate], snapshot: file"))
    kept = app.deploy("sick", 1)["release"]
    equal(migrations(), f"{first},{kept}")
    app.flint("accessory", "restore", "file", kept, "--yes")
    equal(migrations(), first)
    second = app.deploy()["release"]
    equal(migrations(), f"{first},{second}")
    equal(sum(len(one["id"]) > 13 for one in app.flint("accessory", "list", "file")["backups"]), 2, "snapshots kept")
