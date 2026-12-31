"""End to end: the real binary against two servers. `python3 spec/e2e/run.py [scenario ...]`; KEEP=1 leaves the lab up.

Every scenario deploys a service of its own to the same two servers, and they all run at once."""
import base64, concurrent.futures, os, re, shutil, signal, socket, subprocess, sys, threading, time, traceback, urllib.error
import lab
from databases import a_snapshot_before_a_migration, databases
from previews import previews
from agents import agents
from lab import HOSTS, App, address, on, sh, wait

A, B = HOSTS


def equal(found, wanted, what=""):
    assert found == wanted, f"{what}: {found!r} is not {wanted!r}"


def free(app):
    equal(set(app.flint("lock")["locks"].values()), {None}, "locks")


class Load:
    """Requests without a pause, on new connections, against both servers."""

    def __init__(self, app, path="/"):
        self.app, self.path, self.failures, self.releases, self.count, self.going = app, path, [], [], 0, True
        self.threads = [threading.Thread(target=self.work, args=(host,)) for host in HOSTS for _ in range(4)]

    def work(self, host):
        while self.going:
            try:
                release = self.app.get(host, self.path)
                self.count += 1
                if release not in self.releases:
                    self.releases.append(release)
            except Exception as problem:
                self.failures.append(repr(problem))

    def __enter__(self):
        [thread.start() for thread in self.threads]
        return self

    def __exit__(self, *_):
        self.going = False
        [thread.join() for thread in self.threads]


def websocket(app, host):
    connection = socket.create_connection((address(host), 80), 10)
    key = base64.b64encode(os.urandom(16)).decode()
    connection.sendall(f"GET /ws HTTP/1.1\r\nHost: {app.host}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {key}\r\n\r\n".encode())
    assert b" 101 " in connection.recv(4096), "no WebSocket"
    connection.settimeout(60)
    return connection


def nobody_notices():
    """Two deploys and a rollback under load: no request fails, and a WebSocket is closed by the app, not cut."""
    app = App("load", worker=False)
    first = app.deploy()["release"]
    equal(app.live(), [first, first])
    old = websocket(app, A)
    with Load(app) as quick, Load(app, "/slow") as slow:
        second = app.deploy()
        third = app.deploy()["release"]
        back = app.flint("rollback")
    # 1012 is the app's own code; Caddy adds a frame with 1001, which would come alone if it had cut the connection.
    equal(old.recv(100)[:4], b"\x88\x02\x03\xf4", "the old WebSocket's close frame")
    equal(quick.failures + slow.failures, [], "failed requests")
    assert quick.count > 500 and len(quick.releases) == 3, (quick.count, quick.releases)
    equal(second["previous"], first)
    equal(back["release"], second["release"])
    equal(app.live(), [second["release"]] * 2)
    # Forward again, by name.
    equal(app.flint("rollback", third)["release"], third)
    equal(app.live(), [third] * 2)
    return f"{quick.count + slow.count} requests, none failed"


def a_new_neighbour():
    """Another service's first deploy changes Caddy's configuration, and an open WebSocket outlives it."""
    app = App("resident", worker=False)
    app.deploy()
    old = websocket(app, A)
    App("neighbour", worker=False).deploy()
    # Longer than the drain_timeout of 10 seconds: Caddy used to close it then.
    old.settimeout(15)
    try:
        raise AssertionError(f"the WebSocket got {old.recv(100)!r}")
    except TimeoutError:
        old.settimeout(60)
    app.deploy()
    equal(old.recv(100)[:4], b"\x88\x02\x03\xf4", "the close frame of the app's own")


def failures_are_undone():
    app = App("undo")
    good = app.deploy()["release"]
    before = {host: on(host, "docker ps -a --filter label=flint.service=undo --format '{{.Names}} {{.State}}' | sort") for host in HOSTS}
    # On a busy machine a program needs a while to fail. The deploy goes on as soon as it did.
    file = app.dir / "deploy.yml"
    file.write_text(file.read_text().replace("settle_time: 3s", "settle_time: 60s"))
    for mode, step in {"sick": "health", "bad-migration": "migrate", "bad-worker": "roll-worker"}.items():
        outcome = app.deploy(mode, 1)
        equal((outcome["ok"], outcome["status"]), (False, "undone"), mode)
        assert outcome["reason"].startswith(step), outcome["reason"]
        equal(app.live(), [good] * 2, mode)
        free(app)
        for host in HOSTS:
            equal(on(host, "docker ps -a --filter label=flint.service=undo --format '{{.Names}} {{.State}}' | sort"), before[host], f"containers after {mode}")
    # The secret went into the containers, and is in no record of the deploys.
    state = b"".join(file.read_bytes() for file in (app.dir / ".flint").glob("state.db*"))
    assert b"correct-horse" not in state and b"migrating with [secret DATABASE_URL]" in state
    equal(on(A, "grep -rl correct-horse /var/lib/flint || true"), "", "files with the secret")


def a_failed_swap_goes_back():
    """Host B cannot swap, and at first cannot be undone either."""
    app = App("stuck")
    good = app.deploy()["release"]
    on(B, "mkdir /var/lib/flint/caddy/run/upstreams/stuck.new")
    outcome = app.deploy("ok", 1)
    equal(outcome["status"], "undo_incomplete")
    equal(app.live(), [good] * 2)
    assert app.flint("deploy", "--dirty", code=1)["error"].count("is locked"), "a stuck service stays locked"
    on(B, "rmdir /var/lib/flint/caddy/run/upstreams/stuck.new")
    equal(app.flint("deploy", "--resume", outcome["id"], code=1)["status"], "undone")
    equal(app.live(), [good] * 2)
    free(app)


def killed_and_resumed():
    """Flint dies in the middle of a migration; another checkout goes on, and the migration ran once."""
    app = App("killed")
    good = app.deploy()["release"]
    app.commit("slow-migration")
    process = app.start("deploy")
    name = wait("the migration", lambda: re.search(r"killed-migrate-(\S+)", on(A, "docker ps --format '{{.Names}}'")))
    process.send_signal(signal.SIGKILL)
    release = name.group(1)
    other = lab.WORK / "killed-ci"
    sh("git", "clone", "-q", str(app.dir), str(other))
    shutil.copytree(app.dir / ".flint", other / ".flint", ignore=lambda *_: ["state.db", "state.db-wal", "state.db-shm"])
    assert "right now" in app.flint("deploy", "--resume", release, code=1, cwd=other)["error"]
    equal(app.live(), [good] * 2)
    time.sleep(31)
    outcome = app.flint("deploy", "--resume", release, cwd=other)
    equal((outcome["status"], outcome["release"]), ("completed", release))
    equal(app.live(), [release] * 2)
    equal(on(A, f"docker logs killed-migrate-{release} | grep -c migrating"), "1", "migrations run")
    free(app)


def stopped_with_ctrl_c():
    app = App("ctrlc")
    app.commit("slow-migration")
    process = app.start("deploy", "--json")
    release = wait("the migration", lambda: re.search(r"ctrlc-migrate-(\S+)", on(A, "docker ps --format '{{.Names}}'")), process=process).group(1)
    process.send_signal(signal.SIGINT)
    output, _ = process.communicate(timeout=60)
    equal(process.returncode, 1)
    assert f"--resume {release}" in output, output
    # Its claim is given back, so nobody has to wait.
    equal(app.flint("abort")["status"], "undone")
    free(app)
    equal(on(B, "docker ps -aq --filter label=flint.service=ctrlc"), "")


def canary_gate():
    app = App("gate", ", canary_gate: true")
    outcome = app.deploy()
    equal(outcome["status"], "waiting")
    equal([app.get(host, name="canary.gate.example.com") for host in HOSTS], [outcome["release"]] * 2)
    other = lab.WORK / "gate-other"
    sh("git", "clone", "-q", str(app.dir), str(other))
    shutil.copytree(app.dir / ".flint", other / ".flint", ignore=lambda *_: ["state.db", "state.db-wal", "state.db-shm"])
    equal(app.flint("promote", cwd=other)["status"], "completed")
    equal(app.live(), [outcome["release"]] * 2)
    second = app.deploy()
    equal(app.live(), [outcome["release"]] * 2, "before the promotion")
    assert "is locked" in app.flint("deploy", code=1)["error"]
    # Host B goes away while the release waits: the promotion stops, everyone stays where they are, and it goes on later.
    settings = (app.dir / "deploy.yml").read_text()
    lost = (lab.WORK / "ssh_config").read_text().replace(f"HostName {address(B)}", "ProxyCommand false")
    (lab.WORK / "lost_ssh_config").write_text(lost)
    (app.dir / "deploy.yml").write_text(settings.replace("/ssh_config", "/lost_ssh_config"))
    equal(app.flint("promote", code=1)["status"], "interrupted")
    equal(app.live(), [outcome["release"]] * 2, "with host B gone")
    (app.dir / "deploy.yml").write_text(settings)
    equal(app.flint("deploy", "--resume", second["id"])["status"], "completed")
    equal(app.live(), [second["release"]] * 2)
    third = app.deploy()
    equal(app.get(B, name="canary.gate.example.com"), third["release"])
    equal(app.flint("abort")["status"], "undone")
    equal(app.live(), [second["release"]] * 2, "after the abort")
    # The route of the canary host stays, so a deploy need not change Caddy's configuration; nothing is behind it.
    try:
        app.get(A, name="canary.gate.example.com")
        raise AssertionError("the canary still answers")
    except urllib.error.HTTPError as problem:
        equal(problem.code, 502)
    free(app)


def two_at_once():
    app = App("twice")
    app.commit("slow-migration")
    first = app.start("deploy", "--json")
    wait("the lock", lambda: on(A, "readlink /var/lib/flint/services/twice/lock"))
    assert "is locked" in app.flint("deploy", code=1)["error"]
    output, progress = first.communicate(timeout=170)
    equal(first.returncode, 0, progress)
    on(A, "ln -sn '261229-000000-aaaa nobody@nowhere' /var/lib/flint/services/twice/lock")
    assert "nobody@nowhere" in app.flint("deploy", code=1)["error"]
    app.flint("lock", "release", code=2)
    app.flint("lock", "release", "--yes")
    app.deploy()


def logs_exec_and_volumes():
    app = App("look")
    file = app.dir / "deploy.yml"
    file.write_text(file.read_text() + "volumes: [look-data:/data]\n")
    first = app.deploy()["release"]
    lines = app.flint("logs", "web")["lines"]
    equal(sorted((line["host"], line["text"]) for line in lines if "serving" in line["text"]), [(host, f"serving as {first}") for host in HOSTS])
    # What the app itself prints is shown as it is.
    assert f"migrating with {App.SECRET}" in app.start("logs", "migrate").communicate(timeout=60)[0]

    # The program gets its words, the app's environment and what is piped in; its exit code comes back.
    answer = app.flint("exec", "--", "sh", "-c", "echo $DATABASE_URL | wc -c; echo 'a  b' > /data/kept")
    equal(answer["stdout"].strip(), str(len(App.SECRET) + 1))
    equal(app.flint("exec", "--", "sh", "-c", "exit 7", code=1)["exit_code"], 7)
    piped = subprocess.run([lab.FLINT, "exec", "--", "sh", "-c", "tr a-z A-Z"], cwd=app.dir, input="through", capture_output=True, text=True, timeout=60)
    equal((piped.returncode, piped.stdout), (0, "THROUGH"), piped.stderr)

    # Following goes on through a deploy, and leaves nothing behind on the hosts.
    follow = app.start("logs", "web", "--follow", "--lines", "1")
    seen = []
    threading.Thread(target=lambda: [seen.append(line) for line in follow.stdout], daemon=True).start()
    wait("the first release's lines", lambda: sum(first in line for line in seen) == 2)
    second = app.deploy()["release"]
    wait("the second release's lines", lambda: sum(second in line for line in seen) == 2)
    follow.send_signal(signal.SIGINT)
    equal(follow.wait(20), 130, "a followed log that is stopped")
    for host in HOSTS:
        wait(f"no process left on {host}", lambda: "docker logs" not in sh("docker", "exec", host, "ps", "-eo", "args"))

    # What was written to the volume is there in the next release.
    equal(app.flint("exec", "--", "cat", "/data/kept")["stdout"], "a  b\n")


def a_volume_without_a_name():
    app = App("lost", hosts=[A], worker=False)
    with open(app.dir / "Dockerfile", "a") as file:
        file.write("VOLUME /data\n")
    answer = app.deploy(code=1)
    equal(answer["status"], "undone")
    assert "lost-data:/data" in answer["reason"], answer
    free(app)


def without_a_registry():
    """The image goes over SSH; flint dies while it does, and the next one goes on."""
    app = App("direct", registry="{ mode: direct }")
    app.commit("ok")
    process = app.start("deploy")
    release = wait("the lock", lambda: on(A, "readlink /var/lib/flint/services/direct/lock").split()[0])
    wait("the image on its way", lambda: "docker load" in sh("docker", "exec", A, "ps", "-eo", "args"))
    process.send_signal(signal.SIGKILL)
    time.sleep(31)
    equal(app.flint("deploy", "--resume", release)["status"], "completed")
    equal(app.live(), [release] * 2)
    second = app.deploy()["release"]
    equal(app.live(), [second] * 2)
    equal(app.flint("rollback")["release"], release)
    equal(sorted(on(B, "docker image ls direct --format '{{.Tag}}'").split()), [release, second])
    free(app)


def a_builder():
    """Host B builds: this machine never has the image, and B sends nothing to itself."""
    lab.load(B, "python:3-alpine")
    app = App("built", registry="{ mode: direct }", builder=f"{{ host: {B} }}")
    first = app.deploy()["release"]
    equal(app.live(), [first] * 2)
    equal(sh("docker", "image", "ls", "-q", "built"), "", "images here")
    assert "it is there already" in app.start("history", first).communicate(timeout=60)[0]
    bad = app.deploy("bad-build", 1)
    assert bad["reason"].startswith("build"), bad
    equal(app.live(), [first] * 2)
    # Another builder, which serves nothing: it keeps the newest images only.
    text = (app.dir / "deploy.yml").read_text()
    (app.dir / "deploy.yml").write_text(text.replace(f"[{A}, {B}]", f"[{A}]"))
    for _ in range(4):
        last = app.deploy()["release"]
    equal(app.get(A), last)
    kept = on(B, "docker image ls built --format '{{.Tag}}'").split()
    assert last in kept and len(kept) <= 5, kept


def old_releases_go():
    app = App("prune")
    # Another service with the same image name has pulled a release and not started it yet.
    other = "991231-000000-abcd"
    on(A, f"docker tag caddy:2.11-alpine localhost:5000/prune:{other}")
    releases = [app.deploy()["release"] for _ in range(4)]
    names = on(A, "docker ps -a --filter label=flint.service=prune --filter label=flint.role=web --format '{{.Label \"flint.release\"}}'").split()
    equal(sorted(names), releases[1:])
    equal(sorted(on(A, "docker image ls localhost:5000/prune --format '{{.Tag}}'").split()), [*releases[1:], other])
    assert "gone" in app.flint("rollback", releases[0], code=1)["error"]
    # A role that is taken out of deploy.yml stops too.
    settings = (app.dir / "deploy.yml").read_text()
    (app.dir / "deploy.yml").write_text("\n".join(line for line in settings.split("\n") if "worker:" not in line))
    app.deploy()
    equal(on(A, "docker ps --filter label=flint.role=worker --filter label=flint.service=prune -q"), "")


def https():
    """One host and tls auto: Caddy takes the route, and sends plain HTTP to HTTPS."""
    app = App("tls", hosts=[A], worker=False)
    settings = (app.dir / "deploy.yml").read_text()
    (app.dir / "deploy.yml").write_text(settings.replace("mode: off", "mode: auto"))
    equal(app.deploy()["url"], "https://tls.example.com")
    answer = sh("curl", "-sS", "-o", "/dev/null", "-w", "%{http_code} %{redirect_url}", "-H", "Host: tls.example.com", f"http://{address(A)}/x")
    equal(answer, "308 https://tls.example.com/x")


def an_edge():
    """Two web hosts behind one server that has the certificate; here one that Caddy makes itself."""
    app = App("edge", worker=False)
    file = app.dir / "deploy.yml"
    settings = file.read_text().replace("mode: off", "mode: edge, node: " + A)
    file.write_text(settings)
    admin = "curl -sS --fail-with-body --unix-socket /var/lib/flint/caddy/run/admin.sock -H 'Content-Type: application/json'"
    policy = '{"automation":{"policies":[{"subjects":["edge.example.com"],"issuers":[{"module":"internal"}]}]}}'
    on(A, f"{admin} -X POST http://localhost/config/apps/tls -d '{policy}'")
    # The edge cannot resolve a name that only the ssh configuration has: nobody is sent there.
    lost = app.deploy("ok", 1)
    equal((lost["status"], lost["problems"][0]["step"]), ("undone", "edge"))
    assert "proxy.tls.addresses" in lost["reason"], lost["reason"]

    file.write_text(settings.replace("node: " + A, f"node: {A}, addresses: {{ {B}: {address(B)} }}"))
    release = app.deploy()
    equal(release["url"], "https://edge.example.com")
    ask = lambda path="/": sh("curl", "--noproxy", "*", "-sSk", "-w", " %{http_code}", "--resolve", f"edge.example.com:443:{address(A)}", f"https://edge.example.com{path}")
    wait("the certificate", lambda: ask() == f"{release['release']} 200")
    equal(len({ask("/container") for _ in range(20)}), 2, "containers that answer")
    equal(sh("curl", "-sS", "-o", "/dev/null", "-w", "%{http_code} %{redirect_url}", "-H", "Host: edge.example.com", f"http://{address(A)}/x"), "308 https://edge.example.com/x")

    # A host that is gone costs no request.
    rule = f"DOCKER-USER -d {address(B)} -p tcp --dport 80 -j REJECT --reject-with tcp-reset"
    on(A, f"sudo iptables -I {rule}")
    equal({ask() for _ in range(20)}, {f"{release['release']} 200"})
    on(A, f"sudo iptables -D {rule}")

    # The edge no longer runs the app itself.
    file.write_text(file.read_text().replace(f"hosts: [{A}, {B}]", f"hosts: [{B}]"))
    second = app.deploy()["release"]
    equal({ask() for _ in range(5)}, {f"{second} 200"})
    equal(app.flint("status")["hosts"][0]["missing"], [])


def a_bare_server():
    """Ubuntu with nothing but sshd: setup installs Docker, and the first deploy works."""
    name = "flint-e2e-bare1"
    lab.start_host(name, "flint-e2e-bare", preload=False)
    lab.ssh_config([name], "bare_ssh_config")
    app = App("bare", hosts=[name], worker=False)
    settings = (app.dir / "deploy.yml").read_text().replace("/ssh_config", "/bare_ssh_config")
    (app.dir / "deploy.yml").write_text(re.sub("proxy: .*", "", settings))
    # Docker comes from the distribution's mirror, which can be slow.
    changed = app.flint("setup", "--yes", timeout=600)["hosts"][0]["changed"]
    assert changed[0].startswith("install Docker") and len(changed) == 4, changed
    lab.load_caddy(name)
    (app.dir / "deploy.yml").write_text(settings)
    equal(len(app.flint("setup", "--yes")["hosts"][0]["changed"]), 1, "changes of the second setup")
    release = app.deploy()["release"]
    equal(app.get(name), release)


SCENARIOS = [previews, agents, databases, a_snapshot_before_a_migration, a_new_neighbour, failures_are_undone, a_failed_swap_goes_back, killed_and_resumed, stopped_with_ctrl_c, canary_gate,
             two_at_once, logs_exec_and_volumes, a_volume_without_a_name, without_a_registry, a_builder, old_releases_go, https, an_edge, a_bare_server]


def the_proxy_comes_back():
    """Last, alone: the proxy is replaced, and every route is there again."""
    app = App("proxy")
    release = app.deploy()["release"]
    on(A, "docker rm -f flint-caddy")
    app.flint("setup", "--yes")
    equal(app.live(), [release] * 2)
    equal(app.flint("setup")["hosts"][0]["changed"], [], "a second setup")


def run(scenario):
    start = time.time()
    try:
        note = scenario()
        print(f"ok    {scenario.__name__}  {time.time() - start:.0f}s  {note or ''}", flush=True)
        return True
    except Exception:
        print(f"FAIL  {scenario.__name__}  {time.time() - start:.0f}s\n{traceback.format_exc()}", flush=True)
        return False


if __name__ == "__main__":
    # The first deploy of another app makes Caddy reload, which can cost a request: the one that counts them has no company.
    alone = [nobody_notices, the_proxy_comes_back]
    wanted = [scenario for scenario in [*SCENARIOS, *alone] if not sys.argv[1:] or scenario.__name__ in sys.argv[1:]]
    if not os.environ.get("REUSE"):
        lab.up()
    try:
        App("setup").flint("setup", "--yes")
        with concurrent.futures.ThreadPoolExecutor(10) as pool:
            passed = list(pool.map(run, [scenario for scenario in wanted if scenario not in alone]))
        passed += [run(scenario) for scenario in alone if scenario in wanted]
    finally:
        if not os.environ.get("KEEP"):
            lab.down()
    sys.exit(0 if all(passed) else 1)
