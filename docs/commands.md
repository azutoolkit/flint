# Commands

| Command | |
| --- | --- |
| `flint init [--azu] [--server HOST] [--domain NAME] [--image NAME\|--direct]` | Write a `deploy.yml`, and with `--azu` [what an Azu app's image needs](azu.md) |
| `flint setup [--yes] [--upgrade-proxy]` | Make the hosts ready |
| `flint deploy [--plan] [--dirty] [--resume ID]` | Put the current commit live |
| `flint deploy --propose`, `flint approve [ID]`, `flint deploy --approved ID` | [One plans, a person approves, then exactly that is deployed](agents.md) |
| `flint mcp` | [Flint as tools for an AI agent](agents.md) |
| `flint rollback [RELEASE] [--plan]` | Put an older release live again; the one before when none is named |
| `flint promote [ID]`, `flint abort [ID]` | Let the release at the canary gate through, or take it away. `abort` also undoes a deploy that was stopped |
| `flint history [ID] [--limit N]` | The deploys made from this directory, or one with its steps and output. Asks no host |
| `flint status` | What runs where, who holds the lock, the last deploys |
| `flint logs [ROLE] [--lines COUNT] [--since WHEN] [--follow]` | What the containers of every host print, in one stream. `--follow` goes on through a deploy |
| `flint monitor [--once]` | [The servers and the app](monitoring.md): load, memory, disk, requests, queries, jobs |
| `flint exec [--role ROLE] -- PROGRAM ...` | Run a program in a running container; on a terminal it is interactive: `flint exec -- sh` |
| `flint accessory list\|boot\|backup\|restore\|verify\|remove [NAME] [BACKUP] [--yes] [--force]` | [Databases](accessories.md): start them, save them, put a backup back |
| `flint dev [--stop] [-- PROGRAM ...]` | [The same databases on this machine](accessories.md#on-your-own-machine), for development |
| `flint preview up\|down\|list [NAME] [--plan] [--dirty]` | [A pull request on an address of its own](previews.md), with its own database |
| `flint lock [status\|release] [--yes]` | Show the lock, or remove one that was left behind |
| `flint config [--schema]` | Check `deploy.yml` and show it with its defaults, or print its JSON Schema |
| `flint version` | |

`logs` and `exec` are about the release that serves; `--release ID` names another one and `--host HOST` one host.
`flint logs migrate` shows the last migration. Neither hides secrets that the app itself prints. With `--preview NAME` they, and `status`, are about a preview.

`--config FILE` names another `deploy.yml`, such as one for staging. `--verbose` shows everything the steps print; it
is also kept in `.flint/state.db`. `flint <command> --help` has the rest.

## For scripts and agents

- `--json` prints exactly one JSON document on stdout. Progress goes to stderr.
- Exit codes: `0` done, `1` it ran and failed, `2` the call was wrong and nothing changed.
- A command that asks a question ends with `2` when nobody is at a terminal. `--yes` answers it.
- `flint commands` describes every command and option as JSON.

`flint deploy --json` answers with `status`:

| `status` | Exit code | |
| --- | --- | --- |
| `completed` | 0 | The release is live |
| `waiting` | 0 | It waits at the canary gate, at `canary_url` |
| `unfinished` | 0 | It is live, and tidying up is not finished: `--resume` |
| `interrupted` | 1 | A host could not be reached: `--resume` or `abort` |
| `undone` | 1 | It failed and was undone; `reason` says why |
| `undo_incomplete` | 1 | It failed and `problems` says what could not be undone |

A refusal before anything ran has `ok: false` and `error`.
