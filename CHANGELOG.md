# Changelog

## Unreleased

## v0.1.2

- The Deployments tab has three parts: the newest deploy, followed step by step while it goes on, the history, and previews. A preview is planned,
  deployed and taken away there; it goes up only as the plan on the page says. It needs azu 1.39.

## v0.1.0

- `flint setup` prepares servers: Docker, Flint's directory and network, and Caddy as the proxy.
- `flint deploy` builds, pushes and rolls out a release over SSH without dropping requests, and undoes it when a step
  fails. `--plan` shows the steps, `--resume` goes on after an interruption, also from another machine.
- `flint rollback` puts a release that is still on the servers live again.
- A canary gate (`deploy.canary_gate`) with `flint promote` and `flint abort`.
- `flint status`, `flint lock`, `flint config` with a JSON Schema for editors, and `--json` on every command.
- `flint init` writes a `deploy.yml`. With `--azu` it prepares an app made with `azu new`: a Dockerfile, and an image that
  runs its own migrations and jobs.
- `require "flint/dev"` adds a Deployments tab to an Azu app's `/dev-dashboard`, with buttons to promote, abort, go on and
  roll back, and sends the same to `azu dev`.
- `flint history` shows the deploys made from this directory, or one with its steps and output, without asking a host.
- `flint logs` shows what the containers of every host print, and `--follow` goes on through a deploy.
- `flint exec` runs a program in a running container.
- `volumes` in `deploy.yml` keeps data across releases. An image that declares a `VOLUME` without one is refused.
- `flint accessory` starts PostgreSQL and Redis on a server, saves them and SQLite files every day, there and in an S3
  bucket, restores a backup, and checks that one can be restored.
- `migrate.snapshot` saves the database before each migration, and `migrate.on_failure: restore` puts it back when the
  deploy fails.
- `flint monitor` shows the servers and containers, and with `require "flint/monitor"` in an Azu app its requests, queries,
  jobs and memory. No address, statement or parameter leaves the app.
- `flint dev` starts the databases of `deploy.yml` on this machine and prints the app's environment for them.
- `flint mcp` offers Flint to an AI agent: it can look and propose a deploy, and deploy only what a person approved with
  `flint approve`. `flint deploy --propose` and `--approved` do the same without an agent.
- `proxy.tls.mode: edge` gives several web hosts HTTPS: one server has the certificate and spreads the traffic.
- `flint preview up 12` deploys a pull request at an address of its own, with its own database and secrets, and
  `flint preview down 12` takes it away with its data. One that is forgotten goes by itself.
- What an Azu app declares with `Azu.infrastructure` is read from its source: `flint init --azu` writes the accessories and
  secrets for it, `flint deploy` refuses when something has no place in `deploy.yml` or is an address of another kind, and
  `flint dev` starts it.
- `registry.mode: direct` sends the image over SSH, without a registry, and `builder.host` builds on a server.
- The end of a deploy no longer removes an image that another service with the same image name is about to start.
- A deploy no longer fails when another service changes the proxy's routes at the same moment, also not while it looks at
  the route it is about to replace.
- An open WebSocket no longer closes when another service is deployed to the same server for the first time.
- A new worker has to stay up for `deploy.settle_time` (15 seconds) before the old one stops, and a deploy goes back as soon
  as it fails. Five seconds were too few for one that needs a while to give up, and the deploy counted it as good.
