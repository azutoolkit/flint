# Working in flint

Flint is a CLI in Crystal that deploys containers over SSH. `README.md` has the commands to build and test it, and
`docs/how-it-works.md` the ideas behind it: read that before changing a step.

| Path | Holds |
| --- | --- |
| `src/flint/config/` | `deploy.yml`: `layout.cr` declares every key once, for the checks, the defaults and the JSON Schema |
| `src/flint/saga/` | the engine. It knows nothing of hosts: `Journal` (append-only), `State` (its fold), `Step`, `Engine`, `Store` |
| `src/flint/ssh/` | how a command reaches a host |
| `src/flint/deploy/` | plans, the proxy, host facts, `steps/` (what a deploy does), `Deployment` (one saga, run) |
| `src/flint/commands/` | one class per command |
| `src/flint/init/` | what `flint init --azu` reads of an app and writes into it. A change to it also runs `spec/e2e/azu_app.py` |
| `src/flint/dev.cr`, `dev/` | opt-in, compiled into an Azu app: the Deployments tab. It runs the `flint` program and must link neither CQL nor SQLite |
| `spec/e2e/` | two servers in containers, and scenarios that drive the real binary |

Rules:

- **A step can be repeated.** A crash can come between its effect and the record of it, so `run` meets its own finished
  work and `undo` is asked to undo what never happened. Save what is to be restored only when it is not saved yet.
- **The steps follow from the plan alone.** Nothing they need may come from `deploy.yml` or the hosts at run time, or a
  resume would do something else than was planned.
- **No value is pasted into a script.** A script is a constant and gets its values as `$1`, `$2`.
- **A secret is never in an argument, a file, the plan, the journal or a log line.** It goes over stdin
  (`Context#secret_lines`), and output passes `Context#redact`.
- **Do not change Caddy's configuration to swap a release**: it drops requests. See `Caddy`.
- stdout is a command's data, stderr everything else; with `--json` stdout is one document. Exit codes: 0, 1 (it ran and
  failed), 2 (the call was wrong and nothing changed).
- A new key goes into `LAYOUT` and `Config`, and into `docs/deploy-yml.md`; a new option into `docs/commands.md`.
- A bug fix comes with a spec that fails without it. A change to a step also runs `spec/e2e/run.py`.
