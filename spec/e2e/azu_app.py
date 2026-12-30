"""End to end with a real Azu app: `azu new`, a scaffold, `flint init --azu`, two deploys. `AZU` names the azu binary.

It compiles the app twice with --release, so it takes some minutes."""
import http.cookiejar, os, re, shutil, urllib.parse, urllib.request
import lab
from lab import HOSTS, WORK, sh

AZU = os.environ.get("AZU", "azu")
HOST = HOSTS[0]


class Blog(lab.App):
    def __init__(self):
        self.name, self.host, self.dir = "blog", "blog.example.com", WORK / "blog"
        git = {"GIT_AUTHOR_NAME": "e2e", "GIT_AUTHOR_EMAIL": "e2e@example.com", "GIT_COMMITTER_NAME": "e2e", "GIT_COMMITTER_EMAIL": "e2e@example.com"}
        self.env = {**os.environ, **git}
        self.azu("new", "blog", "--type", "web", "--db", "sqlite", "--no-docker", "--yes", cwd=WORK)
        self.azu("generate", "scaffold", "Post", "title:string", "--yes")
        written = self.flint("init", "--azu", "--server", HOST, "--domain", self.host, "--image", "localhost:5000/blog")
        assert "Dockerfile" in written["written"] and "src/server.cr" in written["changed"], written
        file = self.dir / "deploy.yml"
        text = file.read_text().replace("ssh: { user: root }", f"ssh: {{ user: deploy, config: {WORK}/ssh_config }}")
        file.write_text(text.replace("health: /health }", "health: /health, tls: { mode: off } }"))
        # `require "flint/monitor"` as an app has it from the shard, which is this directory.
        shutil.copytree(lab.HERE.parent.parent / "src" / "flint" / "monitor", self.dir / "src" / "flint" / "monitor")
        shutil.copy(lab.HERE.parent.parent / "src" / "flint" / "monitor.cr", self.dir / "src" / "flint")
        app = self.dir / "src" / "blog.cr"
        assert '\nrequire "azu"\n' in app.read_text(), app.read_text()
        app.write_text(app.read_text().replace('\nrequire "azu"\n', '\nrequire "azu"\nrequire "./flint/monitor"\n', 1))
        self.jar = http.cookiejar.CookieJar()
        self.browser = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def azu(self, *args, cwd=None):
        return sh(AZU, *args, cwd=cwd or self.dir, env=self.env)

    def deploy(self):
        sh("git", "add", ".", cwd=self.dir)
        sh("git", "commit", "-qm", "next", cwd=self.dir, env=self.env)
        process = self.start("deploy", "--json")
        output, progress = process.communicate(timeout=1500)
        print(progress, flush=True)
        assert process.returncode == 0, output

    def page(self, path, **form):
        """As a browser on http://blog.example.com."""
        request = urllib.request.Request(f"http://{lab.address(HOST)}{path}", data=urllib.parse.urlencode(form).encode() if form else None,
                                         headers={"Host": self.host, "Accept": "text/html", **({"Origin": f"http://{self.host}"} if form else {})})
        # The jar goes by the name in the address.
        cookies = "; ".join(f"{cookie.name}={cookie.value}" for cookie in self.jar)
        if cookies:
            request.add_header("Cookie", cookies)
        with self.browser.open(request, timeout=20) as answer:
            return answer.read().decode()


def main():
    blog = Blog()
    blog.deploy()
    form = blog.page("/posts/new")
    token = re.search(r'name="_csrf"[^>]*value="([^"]+)"', form) or re.search(r'value="([^"]+)"[^>]*name="_csrf"', form)
    assert token, form
    blog.page("/posts", _csrf=token[1], title="It outlives a release")
    assert "It outlives a release" in blog.page("/posts")

    # A second table: its migration runs in the image, and the first table keeps its row.
    blog.azu("generate", "scaffold", "Tag", "name:string", "--yes")
    blog.deploy()
    assert "It outlives a release" in blog.page("/posts")
    blog.page("/tags")
    assert blog.flint("logs", "web")["lines"], "no logs"
    [blog.page("/posts") for _ in range(20)]
    app = lab.wait("the app's own numbers", lambda: next((found for found in [blog.flint("monitor")["hosts"][0]["containers"][0]["app"]] if found and found["requests"]["total"] > 20), None))
    print(app)
    assert any(route["route"] == "GET /posts" for route in app["routes"]) and app["database"]["rate"]["total"] > 20, app
    shown = blog.start("monitor", "--once").communicate(timeout=60)[0]
    assert "GET /posts" in shown and "outlives" not in shown, shown
    print(shown)
    print("ok    a real Azu app")


if __name__ == "__main__":
    lab.up()
    try:
        lab.App("setup").flint("setup", "--yes")
        main()
    finally:
        if not os.environ.get("KEEP"):
            lab.down()
