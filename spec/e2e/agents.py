"""An agent that proposes, a person that approves at a terminal, and a deploy of exactly that."""
import json, os, pty, subprocess, time
import lab
from lab import HOSTS, App


class Agent:
    def __init__(self, app):
        self.process = subprocess.Popen([lab.FLINT, "mcp"], cwd=app.dir, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.count, self.progress = 0, []
        assert self.ask("initialize", protocolVersion="2025-11-25", capabilities={}, clientInfo={"name": "e2e", "version": "1"})["serverInfo"]["name"] == "flint"

    def send(self, method, **params):
        self.count += 1
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "id": self.count, "method": method, "params": params}) + "\n")
        self.process.stdin.flush()
        return self.count

    def ask(self, method, **params):
        wanted = self.send(method, **params)
        for line in self.process.stdout:
            assert "correct-horse" not in line, "a secret was printed"
            message = json.loads(line)
            if message.get("id") == wanted:
                return message["result"]
            self.progress.append(message)
        raise AssertionError("the server ended: " + self.process.stderr.read())

    def tool(self, name, **arguments):
        answer = self.ask("tools/call", name=name, arguments=arguments, _meta={"progressToken": 1})
        return answer["isError"], answer.get("structuredContent") or answer["content"][0]["text"]


def at_a_terminal(app, *argv, answer):
    """Runs flint on a terminal of its own and types."""
    pid, terminal = pty.fork()
    if pid == 0:
        os.chdir(app.dir)
        os.execv(lab.FLINT, [lab.FLINT, *argv])
    shown = b""
    typed = False
    while True:
        try:
            shown += os.read(terminal, 4096)
        except OSError:
            break
        if b"[y/N]" in shown and not typed:
            os.write(terminal, answer.encode() + b"\n")
            typed = True
    return os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]), shown.decode()


def agents():
    app = App("agent", worker=False)
    agent = Agent(app)
    failed, plan = agent.tool("plan")
    assert not failed and "flint approve" in plan["next"], plan
    assert agent.tool("status")[1]["deploys"] == [], "a plan changed something"
    failed, refused = agent.tool("deploy", id=plan["id"])
    assert failed and "Nobody has approved" in refused["error"], refused
    app.flint("approve", code=2)  # there is no terminal

    code, shown = at_a_terminal(app, "approve", plan["id"], answer="y")
    assert code == 0 and "boot on" in shown, shown
    failed, done = agent.tool("deploy", id=plan["id"])
    assert (failed, done["status"], done["release"]) == (False, "completed", plan["id"]), done
    assert app.live() == [plan["id"]] * 2
    assert any("swap" in one["params"]["message"] for one in agent.progress), agent.progress
    failed, again = agent.tool("deploy", id=plan["id"])
    assert failed and "deployed already" in again["error"], again
    failed, logs = agent.tool("logs", role="migrate")
    assert not failed and "[secret DATABASE_URL]" in logs["lines"][0]["text"], logs

    # The agent's program ends in the middle of a deploy: it stops, and a person can end it.
    app.commit("slow-migration")
    second = agent.tool("plan")[1]["id"]
    assert at_a_terminal(app, "approve", answer="y")[0] == 0
    agent.send("tools/call", name="deploy", arguments={"id": second})
    lab.wait("the migration", lambda: f"agent-migrate-{second}" in lab.on(HOSTS[0], "docker ps --format '{{.Names}}'"))
    agent.process.stdin.close()
    assert agent.process.wait(60) == 0
    assert app.flint("history", second)["recent"][0]["status"] == "open"
    assert app.live() == [plan["id"]] * 2
    app.flint("abort", second)
    assert app.flint("status")["hosts"][0]["lock"] is None
