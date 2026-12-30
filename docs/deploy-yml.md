# deploy.yml

An unknown key is an error, so a typo does not go unnoticed. `flint config` shows the file with its defaults filled in.

| Key | Default | |
| --- | --- | --- |
| `service` | required | The app's name on the hosts: lower-case letters, digits and dashes |
| `image` | required | The image's name, without a tag: Flint tags each release with its id |

## `registry`

| Key | Default | |
| --- | --- | --- |
| `mode` | `remote` | `remote`: push to a registry and pull on the hosts. `direct`: no registry, the image goes over SSH |
| `server` | Docker Hub | `ghcr.io`, `registry.example.com:5000`, ... |
| `username`, `password` | none | The login; `password: { secret: NAME }` names the secret. The hosts log in for the pull only and keep nothing |

`registry: { mode: direct }` sends the whole packed image to every host that does not have it, through the machine that
runs `flint`. Nothing else is needed for one or two servers and an image of up to a few hundred megabytes. A registry is
quicker with more: a host pulls only the layers that are new. `image` is any name then, such as `shop`.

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
| `tls` | `{ mode: auto }` | `auto`: a certificate from Let's Encrypt, for one web host. `edge`: for several, [below](#several-web-hosts). `off`: plain HTTP, behind a load balancer that has the certificate |

### Several web hosts

Only one server can answer Let's Encrypt for a name, so one stands in front of the others:

```yaml
proxy:
  host: shop.example.com
  tls: { mode: edge, node: web1, addresses: { web2: 10.0.0.2 } }
```

`node` is the server that `proxy.host` points to in DNS. It gets the certificate and sends each request to the web host
with the least to do; one that does not answer is left out for a while. It can be a web host itself or a server
of its own, which `flint setup` prepares like the others. `addresses` says where the node reaches a web host whose name
under `roles` it cannot resolve, such as a name from your `~/.ssh/config`. A deploy checks that before it sends anyone.

The way from the node to the web hosts is plain HTTP on port 80, so it belongs in a private network: the app is
told the visitor's address and HTTPS only when the node comes from a private address, and nobody else should reach port 80 of the
web hosts. When the node is down, the app is too. `mode: off` behind the load balancer of your cloud does not have that
weakness.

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
| `snapshot` | none | The accessory to save right before the migration |
| `on_failure` | `keep` | `restore` puts the snapshot back when the deploy fails. [Read this first](how-it-works.md#databases) |

## `deploy`

| Key | Default | |
| --- | --- | --- |
| `canary_gate` | `false` | Wait for `flint promote` before the release gets traffic |
| `health_timeout` | `60s` | How long a release has to become healthy |
| `settle_time` | `15s` | How long a new worker has to stay up before the old one stops. Make it longer than your worker needs to give up when it cannot reach its queue or database |
| `drain_timeout` | `30s` | How long the old release has to finish after `SIGTERM` |
| `retain_releases` | `3` | How many older releases stay on the hosts for `flint rollback` |
| `parallel` | `10` | How many hosts are worked on at once |

## `builder`

| Key | Default | |
| --- | --- | --- |
| `context` | `.` | |
| `dockerfile` | `Dockerfile` | |
| `platform` | the hosts' | `linux/amd64` or `linux/arm64` |
| `host` | this machine | A server that builds, reached over SSH like the others. It can be one of the hosts |
| `args` | none | Build arguments. They can be read from the image: no secrets |

`builder: { host: 10.0.0.5 }` is for a laptop with another architecture than the servers, or a slow one: compiling for
x86-64 on an ARM machine is emulated and takes many times as long. This machine then needs the `docker` command but no
running Docker; the files that `.dockerignore` lets through go to the server, only the changed ones. `flint setup`
installs Docker there. A build takes processor time and memory from whatever else runs on that server.

## `accessories`

[Databases and backups](accessories.md) explains them. Each has a name of lower-case letters and digits; the container is
`<service>-<name>`.

| Key | Default | |
| --- | --- | --- |
| `type` | required | `postgres`, `redis` or `sqlite` |
| `host` | required | The server it runs on. It need not be a host of a role |
| `version` | | The version of the official image, such as `"17"` |
| `image` | | Another image with the same database, in place of `version`: `pgvector/pgvector:pg17` |
| `volume` | `<service>-<name>` | The Docker volume with the data. For `sqlite` it is required, and one of the app's |
| `file` | | `sqlite`: the database file inside the volume |
| `database` | the service's name | `postgres`: the name of the database and of its user |
| `password` | | `{ secret: NAME }`. Required for `postgres` |
| `publish` | none | An address of the host to listen on, such as `10.0.0.1:5432`, for containers on other hosts |
| `args` | none | More arguments for the server: `[-c, shared_buffers=1GB]` |
| `backup.at` | by hand only | Save every day at this time, in UTC |
| `backup.keep` | `7` | How many backups stay on the host |
| `backup.to` | none | A bucket that gets a copy of each: `s3://bucket/path` |
| `backup.endpoint` | Amazon S3 | The address of another S3 service |
| `backup.region` | `us-east-1` | |
| `backup.access_key`, `backup.secret_key` | | `{ secret: NAME }`. Required with `to` |

## `preview`

[Previews](previews.md) explains it. Leave it out when you have none.

| Key | Default | |
| --- | --- | --- |
| `host` | required | The server the previews run on, best not one that serves the app |
| `domain` | required | A preview is at `<name>.<domain>`. Point `*.<domain>` at the host |
| `ttl` | `7d` | How long after its last `up` a preview goes by itself, from `1h` to `90d` |
| `tls` | `{ mode: auto }` | As under `proxy`, `auto` or `off` |
| `env` | none | Values that differ from `env`. A name of `env.secret` can be here too |
| `secrets` | `{ file: .flint/preview.env }` | Where a preview's secrets are read: a `file` or a `command` |
| `addresses` | none | Which variable gets the address of which accessory: `{ DATABASE_URL: db }` |
