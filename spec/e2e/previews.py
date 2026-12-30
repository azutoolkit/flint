"""Pull requests at addresses of their own, on a host that serves the app as well."""
import json, subprocess
import lab
from databases import IMAGES, equal
from lab import HOSTS, App, on

B = HOSTS[1]
ORDERS = "docker exec -i {} psql -XAtq -U {}"


def psql(service, sql):
    user = service.replace("-", "_")
    return subprocess.run(["docker", "exec", "-i", B, *ORDERS.format(f"{service}-db", user).split()], input=sql, capture_output=True, text=True, check=True).stdout.strip()


def left(name):
    """Everything on the host that has the name of a preview."""
    return on(B, f"""{{ docker ps -a --format '{{{{.Names}}}}'; docker volume ls -q; ls /var/lib/flint/services /var/lib/flint/caddy/run/upstreams;
      curl -s --unix-socket /var/lib/flint/caddy/run/admin.sock http://localhost/config/ | grep -o 'flint-{name}' || true; }} | grep '{name}' || true""")


def previews():
    lab.load(B, IMAGES[0], IMAGES[2])
    app = App("many", hosts=[B])
    file = app.dir / "deploy.yml"
    file.write_text(file.read_text() + f"""
volumes: [many-data:/data]
accessories:
  db: {{ type: postgres, host: {B}, image: "postgres:17-alpine", password: {{ secret: DB_PASSWORD }} }}
  file: {{ type: sqlite, host: {B}, volume: many-data, file: shop.db }}
preview:
  host: {B}
  domain: preview.example.com
  ttl: 1h
  tls: {{ mode: off }}
  addresses: {{ DATABASE_URL: db }}
""")
    with open(app.dir / ".flint" / "secrets.env", "a") as secrets:
        secrets.write("DB_PASSWORD=correct-horse\n")
    app.flint("accessory", "boot", "--yes")
    live = app.deploy()["release"]
    psql("many", "create table orders(id int); insert into orders values (1)")

    equal(app.flint("preview", "up", "12", "--plan")["plan"]["config"]["service"], "many-pr-12")
    equal(left("many-pr-12"), "", "a plan")
    equal(app.flint("preview", "list")["previews"], [])
    first = app.flint("preview", "up", "12")
    equal((first["status"], first["url"]), ("completed", "http://pr-12.preview.example.com"))
    equal(app.get(B, name="pr-12.preview.example.com"), first["release"])
    psql("many-pr-12", "create table orders(id int); insert into orders values (7)")
    printed = app.flint("logs", "--preview", "12", "migrate")["lines"][0]["text"]
    assert printed.startswith("migrating with postgres://many_pr_12:") and "@many-pr-12-db:5432/many_pr_12" in printed, printed

    # The next commit keeps the data; a broken one is undone and the one before still answers.
    app.commit("ok")
    second = app.flint("preview", "up", "12")["release"]
    app.commit("sick")
    broken = app.flint("preview", "up", "12", code=1)
    equal((broken["status"], broken["command"]), ("undone", "preview"))
    equal(app.get(B, name="pr-12.preview.example.com"), second)
    equal((psql("many-pr-12", "select * from orders"), psql("many", "select * from orders")), ("7", "1"))

    # Cut off in the middle, as by a CI that starts again: the next one ends it and starts over.
    app.commit("slow-migration")
    process = app.start("preview", "up", "new-cart")
    lab.wait("the migration", lambda: "many-new-cart-migrate" in left("many-new-cart"))
    process.kill()
    process.wait()
    app.commit("ok")
    lab.wait("the first flint to be taken for dead", lambda: "right now" not in subprocess.run(
        [lab.FLINT, "preview", "up", "new-cart"], cwd=app.dir, capture_output=True, text=True).stderr, 90)
    listed = app.flint("preview", "list")["previews"]
    equal([(one["name"], one["running"]) for one in listed], [("new-cart", True), ("pr-12", True)])

    # The timer leaves what has time left, and takes the rest with its data.
    on(B, "sed -i 's/^expires .*/expires 1/' /var/lib/flint/services/many-new-cart/preview")
    equal(sorted(on(B, "sudo systemctl list-timers --all --no-legend 'flint-previews*' | grep -o 'flint-previews.timer'").split()), ["flint-previews.timer"])
    on(B, "sudo systemctl start flint-previews.service")
    equal(left("many-new-cart"), "", "after the timer")
    equal(app.get(B, name="pr-12.preview.example.com"), second)

    equal(app.flint("preview", "down", "12")["removed"], True)
    equal(left("many-pr-12"), "", "after down")
    equal(app.flint("preview", "down", "12")["removed"], False)
    equal(app.flint("preview", "down", "../many", code=2)["ok"], False)
    equal((app.get(B), psql("many", "select * from orders")), (live, "1"))
    equal(left("gone"), "", "leftovers")
