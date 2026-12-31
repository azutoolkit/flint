"""Two servers and a registry in containers, and an app to deploy to them. `python3 lab.py up|down` by hand."""
import json, os, pathlib, shutil, subprocess, sys, tempfile, threading, time, urllib.request

HERE = pathlib.Path(__file__).parent
FLINT = os.environ.get("FLINT", str(HERE.parent.parent / "bin" / "flint"))
NETWORK, REGISTRY = "flint-e2e", "flint-e2e-registry"
HOSTS = ["flint-e2e-a", "flint-e2e-b"]
CADDY = "caddy:2.11-alpine"
WORK = pathlib.Path(tempfile.gettempdir()) / "flint-e2e"


def sh(*argv, check=True, **options):
    done = subprocess.run(argv, capture_output=True, text=True, **options)
    if check and done.returncode:
        raise RuntimeError(f"{' '.join(argv)[:300]}\n{done.stdout}{done.stderr}")
    return done.stdout.strip()


def wait(what, check, seconds=150, process=None):
    """Asks until `check` says yes. With `process`, the flint that should bring it about: when it ends instead, its output says why."""
    end = time.time() + seconds
    while time.time() < end:
        try:
            if value := check():
                return value
        except Exception:
            pass
        if process and process.poll() is not None:
            raise RuntimeError(f"flint ended with {process.returncode} before {what}\n{''.join(process.communicate())}")
        time.sleep(0.3)
    raise RuntimeError(f"{what} did not happen in {seconds}s")


def address(name):
    return sh("docker", "inspect", "--format", "{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}", name)


def start_host(name, image="flint-e2e-host", preload=True):
    sh("docker", "run", "--detach", "--privileged", "--cgroupns", "private", "--tmpfs", "/run", "--network", NETWORK,
       "--name", name, "--hostname", name, "--label", "flint-e2e=1", image)
    key = (WORK / "key.pub").read_text()
    sh("docker", "exec", "-i", name, "sh", "-c", "cat > /home/deploy/.ssh/authorized_keys; chmod 600 /home/deploy/.ssh/authorized_keys; chown deploy /home/deploy/.ssh/authorized_keys", input=key)
    wait(f"sshd on {name}", lambda: "ssh-ed25519" in sh("ssh-keyscan", "-t", "ed25519", address(name)))
    if preload:
        wait(f"docker on {name}", lambda: sh("docker", "exec", name, "docker", "info"))
        load_caddy(name)


def load(name, *images):
    """Brings images of this machine to a server, so the servers need no way to Docker Hub."""
    for image in images:
        # An image that was only built from is not in the list, and cannot be saved.
        if not sh("docker", "image", "ls", "-q", image):
            sh("docker", "pull", "-q", image)
    done = subprocess.run(f"set -o pipefail; docker save {' '.join(images)} | docker exec -i {name} docker load", shell=True, executable="/bin/bash",
                          capture_output=True, text=True)
    assert done.returncode == 0, f"{' '.join(images)} to {name}: {done.stderr}"


def load_caddy(name):
    load(name, CADDY)


def ssh_config(names=HOSTS, file="ssh_config"):
    known = "".join(sh("ssh-keyscan", "-t", "ed25519", address(name)) + "\n" for name in names)
    with open(WORK / "known_hosts", "a") as file_:
        file_.write(known)
    blocks = "".join(f"Host {name}\n  HostName {address(name)}\n" for name in names)
    (WORK / file).write_text(f"{blocks}Host *\n  IdentityFile {WORK}/key\n  IdentitiesOnly yes\n  UserKnownHostsFile {WORK}/known_hosts\n")


def up():
    down()
    WORK.mkdir()
    sh("ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(WORK / "key"))
    sh("docker", "network", "create", NETWORK)
    sh("docker", "run", "--detach", "--network", NETWORK, "--name", REGISTRY, "--label", "flint-e2e=1", "--publish", "127.0.0.1:5000:5000", "registry:2")
    if not sh("docker", "image", "ls", "-q", CADDY):
        sh("docker", "pull", CADDY)
    in_parallel(start_host, HOSTS)
    ssh_config()


def down():
    names = sh("docker", "ps", "-aq", "--filter", "label=flint-e2e=1").split()
    if names:
        sh("docker", "rm", "--force", "--volumes", *names)
    sh("docker", "network", "rm", NETWORK, check=False)
    shutil.rmtree(WORK, ignore_errors=True)


def in_parallel(work, items):
    failed = []

    def one(item):
        try:
            work(item)
        except Exception as problem:
            failed.append(problem)

    threads = [threading.Thread(target=one, args=(item,)) for item in items]
    [thread.start() for thread in threads]
    [thread.join() for thread in threads]
    if failed:
        raise failed[0]


def on(host, script):
    return sh("docker", "exec", host, "su", "deploy", "-c", script)


class App:
    """A checkout of the app with a deploy.yml of its own."""

    SECRET = "postgres://shop:correct-horse-battery@db/shop"

    def __init__(self, name="shop", deploy="", hosts=HOSTS, worker=True, registry=None, builder=None):
        self.name, self.host = name, f"{name}.example.com"
        self.dir = WORK / name
        shutil.copytree(HERE / "app", self.dir)
        roles = f"  web: {{ hosts: [{', '.join(hosts)}], port: 4000 }}\n"
        if worker:
            roles += f"  worker: {{ hosts: [{hosts[0]}], command: [python, server.py, worker] }}\n"
        (self.dir / "deploy.yml").write_text(f"""\
service: {name}
image: {name if registry else f"localhost:5000/{name}"}
registry: {registry or "{ mode: remote }"}
builder: {builder or "{}"}
ssh: {{ user: deploy, config: {WORK}/ssh_config }}
roles:
{roles}proxy: {{ host: {self.host}, tls: {{ mode: off }} }}
env: {{ secret: [DATABASE_URL] }}
migrate: {{ command: [python, server.py, migrate] }}
deploy: {{ health_timeout: 8s, settle_time: 3s, drain_timeout: 10s, retain_releases: 2{deploy} }}
""")
        (self.dir / ".flint").mkdir()
        (self.dir / ".flint" / "secrets.env").write_text(f"DATABASE_URL={self.SECRET}\n")
        for ignore in (".gitignore", ".dockerignore"):
            (self.dir / ignore).write_text(".flint\n")
        sh("git", "init", "-q", cwd=self.dir)
        self.commit("ok")

    def commit(self, mode):
        (self.dir / "mode").write_text(mode)
        sh("git", "add", ".", cwd=self.dir)
        sh("git", "-c", "user.name=e2e", "-c", "user.email=e2e@example.com", "commit", "-qm", mode, "--allow-empty", cwd=self.dir)

    def start(self, *args, cwd=None):
        return subprocess.Popen([FLINT, *args], cwd=cwd or self.dir, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def flint(self, *args, code=0, cwd=None, timeout=170):
        process = self.start(args[0], "--json", *args[1:], cwd=cwd)
        try:
            output, progress = process.communicate(timeout=timeout)
        except subprocess.TimeoutExpired:
            process.kill()
            output, progress = process.communicate()
            raise AssertionError(f"flint {' '.join(args)}: not done after {timeout} seconds\n{output}\n{progress}") from None
        if process.returncode != code:
            raise AssertionError(f"flint {' '.join(args)}: exit code {process.returncode}, not {code}\n{output}\n{progress}")
        assert "correct-horse" not in output + progress, "a secret was printed"
        self.progress = progress
        return json.loads(output)

    def deploy(self, mode="ok", code=0, *args):
        self.commit(mode)
        return self.flint("deploy", *args, code=code)

    def get(self, host, path="/", name=None, timeout=10):
        request = urllib.request.Request(f"http://{address(host)}{path}", headers={"Host": name or self.host})
        with urllib.request.urlopen(request, timeout=timeout) as answer:
            return answer.read().decode()

    def live(self):
        return [self.get(host) for host in HOSTS]


if __name__ == "__main__":
    {"up": up, "down": down}[sys.argv[1]]()
