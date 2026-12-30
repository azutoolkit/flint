# deploy.yml

An unknown key is an error, so a typo does not go unnoticed. `flint config` shows the file with its defaults filled in.

| Key | Default | |
| --- | --- | --- |
| `service` | required | The app's name on the hosts: lower-case letters, digits and dashes |
| `image` | required | The image's name, without a tag: Flint tags each release with its id |

## `registry`

| Key | Default | |
| --- | --- | --- |
| `mode` | `remote` | Push to a registry and pull on the hosts |
| `server` | Docker Hub | `ghcr.io`, `registry.example.com:5000`, ... |
| `username`, `password` | none | The login; `password: { secret: NAME }` names the secret. The hosts log in for the pull only and keep nothing |

## `ssh`

| Key | Default | |
| --- | --- | --- |
| `user` | `root` | |
| `port` | 22 | |
| `identity` | your agent's keys | A private key file |
| `config` | `~/.ssh/config` | Another ssh_config file. Jump hosts and names for hosts go there |

## `roles`

Names of your own choice, each a container on each of its hosts, from the same image.

| Key | Default | |
| --- | --- | --- |
| `hosts` | required | A list of host names, IPv4 addresses, or names from `~/.ssh/config` |
| `port` | none | What the app listens on inside the container, also given to it as `PORT`. The proxied role needs one |
| `command` | the image's own | The program and its arguments, one list item each. No shell is involved |

## `proxy`

Leave it out for an app without a public side.

| Key | Default | |
| --- | --- | --- |
| `host` | required | The public host name |
| `role` | `web` | The role that gets the traffic |
| `health` | `/health` | A path that answers `200` once the app can take traffic |
| `canary_host` | `canary.<host>` | Where a release that waits at the gate is reached. It needs a DNS record |
| `tls` | `{ mode: auto }` | `auto`: a certificate from Let's Encrypt, for one web host. `off`: plain HTTP, behind a load balancer that has the certificate |

## `env`

| Key | Default | |
| --- | --- | --- |
| `clear` | none | Names and values anyone may read |
| `secret` | none | A list of names. See [where the values come from](getting-started.md#2-give-it-the-secrets) |

Every container also gets `FLINT_RELEASE` (the release's id) and `FLINT_VERSION` (the commit).

## `volumes`

A list of what outlives a release, as `name:/path` for a Docker volume or `/on/the/host:/path` for a directory; `:ro` at
the end makes it read-only. Every container of the service gets all of them. Each host has its own: a SQLite database
belongs on one host. During a deploy the old and the new release use a volume at the same time.

`flint deploy` stops after the build when the image declares a `VOLUME` that is not in the list, because each release
would start with an empty one.

## `secrets`

| Key | Default | |
| --- | --- | --- |
| `file` | `.flint/secrets.env` | |
| `command` | none | A program that prints `NAME=value` lines |

## `migrate`

| Key | Default | |
| --- | --- | --- |
| `command` | required | Runs once per deploy, in the new image, before the release gets traffic |
| `role` | the proxied role | The role whose first host runs it |

## `deploy`

| Key | Default | |
| --- | --- | --- |
| `canary_gate` | `false` | Wait for `flint promote` before the release gets traffic |
| `health_timeout` | `60s` | How long a release has to become healthy |
| `drain_timeout` | `30s` | How long the old release has to finish after `SIGTERM`, and how long a WebSocket survives a change of Caddy's configuration |
| `retain_releases` | `3` | How many older releases stay on the hosts for `flint rollback` |
| `parallel` | `10` | How many hosts are worked on at once |

## `builder`

| Key | Default | |
| --- | --- | --- |
| `context` | `.` | |
| `dockerfile` | `Dockerfile` | |
| `platform` | the hosts' | `linux/amd64` or `linux/arm64` |
| `args` | none | Build arguments. They can be read from the image: no secrets |
