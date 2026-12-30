# AI agents

`flint mcp` gives an agent tools to look at your servers and to propose a deploy. It deploys only a plan that you
approved.

```bash
claude mcp add flint -- flint mcp
```

Other clients take the same command: `flint mcp`, started in the directory of `deploy.yml`, or with `--config FILE`.

| Tool | |
| --- | --- |
| `status`, `history`, `config`, `accessories`, `previews`, `monitor` | What the commands of these names show |
| `logs` | The last lines of the containers |
| `plan` | Plans a deploy of the current commit and keeps the plan. Nothing on a server changes |
| `deploy` | Deploys a plan by its id, when a person approved it |

There is no tool to promote, abort, roll back, restore a database or run a program in a container.

## Approving

```
$ flint approve
deploy shop 261230-101500-k3x9 (commit 4f2a91c), linux/amd64
Live now: 261229-180210-m2pq
  1. lock on web1: lock shop, so no other deploy changes it
  ...
Let shop 261230-101500-k3x9 be deployed, planned by ada@laptop? [y/N]: y
Approved. `flint deploy --approved 261230-101500-k3x9` deploys it, once, within an hour
```

- The approval is for this plan and no other. When the commit, `deploy.yml` or the live release changed since, the
  deploy refuses and the agent has to propose a new one.
- It is good for one deploy, within an hour.
- `flint approve` asks at a terminal, and no option answers for you.

With `deploy.canary_gate` you decide a second time, when the release can be seen: `flint promote`.

The same works between people, or for a script: `flint deploy --propose`, `flint approve`, `flint deploy --approved ID`,
all in the same directory.

## What it protects from, and what not

The approval holds against an agent that has only these tools. An agent that may also run commands as you can run
`flint deploy` itself, and can reach your ssh key without Flint: keep `flint` and `ssh` out of what it may run without
asking.

Values of the secrets in `deploy.yml` are hidden in everything the tools answer. What else the app prints, such as an
address of a visitor, is in the logs, and the agent's model reads it. Logs are also written by strangers: a request can
contain text that is meant for an agent. That is why the tools that read cannot change anything.

A deploy that is running when the agent's program ends stops at its next step. `flint status` shows it, and
`flint deploy --resume ID` or `flint abort ID` ends it.
