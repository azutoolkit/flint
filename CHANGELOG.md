# Changelog

## Unreleased

- `flint setup` prepares servers: Docker, Flint's directory and network, and Caddy as the proxy.
- `flint deploy` builds, pushes and rolls out a release over SSH without dropping requests, and undoes it when a step
  fails. `--plan` shows the steps, `--resume` goes on after an interruption, also from another machine.
- `flint rollback` puts a release that is still on the servers live again.
- A canary gate (`deploy.canary_gate`) with `flint promote` and `flint abort`.
- `flint status`, `flint lock`, `flint config` with a JSON Schema for editors, and `--json` on every command.
- `flint logs` shows what the containers of every host print, and `--follow` goes on through a deploy.
- `flint exec` runs a program in a running container.
- `volumes` in `deploy.yml` keeps data across releases. An image that declares a `VOLUME` without one is refused.
- A deploy no longer fails when another service changes the proxy's routes at the same moment.
