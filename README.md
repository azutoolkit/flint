# Flint

![Flint: zero-downtime saga deploys and Azu dev telemetry](docs/assets/flint-hero.jpg)

Flint deploys containers to your own Linux servers over SSH. It is one static binary with nothing to install or run on
the servers but Docker. Every deploy is a saga: a written plan whose steps are recorded one by one, so it can be read
beforehand, resumed after a crash, and undone when a step fails.

```console
$ flint deploy
Deploying shop 261229-234735-7e5z (commit ff45f596c674)
  ✓ lock         0.0s
  ✓ build        41.7s
  ✓ push         3.2s
  ✓ pull         2.8s
  ✓ boot         0.3s
  ✓ migrate      0.6s
  ✓ health       2.1s
  ✓ route        0.1s
  ✓ swap         0.0s
  ✓ roll-worker  15.8s
  ✓ drain        1.1s
  ✓ prune        0.2s
  ✓ unlock       0.0s
261229-234735-7e5z is live at https://shop.example.com
```

- **No request is dropped.** The new release starts next to the old one, and gets traffic only once it is healthy on
  every host. The old one finishes its requests and closes its WebSockets itself. The end-to-end tests deploy under
  constant load and fail on a single lost request.
- **A failure undoes itself.** Containers, routes and the lock go back, newest step first, also after a `kill -9`.
- **It can be resumed anywhere.** A copy of the journal is on your first host, so a colleague or a fresh CI job can go
  on with a deploy, promote a canary or roll back.
- **Secrets stay secret.** They travel on SSH's stdin: not in a command line, a file on the server, the plan or a log.

## Start

1. [Install the binary](docs/README.md#install) of the [release](https://github.com/azutoolkit/flint/releases) for your
   system, or build it with `shards build --production`.
2. Write a `deploy.yml` next to the app's `Dockerfile`:

   ```yaml
   service: shop
   image: ghcr.io/acme/shop
   registry: { server: ghcr.io, username: acme, password: { secret: REGISTRY_TOKEN } }
   roles:
     web: { hosts: [203.0.113.10], port: 4000 }
   proxy: { host: shop.example.com, health: /health }
   env:
     clear: { CRYSTAL_ENV: production }
     secret: [DATABASE_URL]
   ```

   Without a registry, write `image: shop` and `registry: { mode: direct }`: the image goes over SSH.
3. Put the secrets in `.flint/secrets.env` and add `.flint` to `.dockerignore`; or set them in the shell's
   environment.
4. Run `flint setup` once, then `flint deploy`.

[Getting started](docs/getting-started.md) goes through it step by step.

## Where it deploys to

Any x86-64 or ARM64 Linux server you can reach with an SSH key: a VPS, a cloud VM, a machine at home. `flint setup`
installs Docker on Debian, Ubuntu, Fedora and the RHEL family, and uses the Docker it finds elsewhere. Flint does not
create servers, and does not deploy to Kubernetes or to app platforms.

## Documentation

- [Getting started](docs/getting-started.md)
- [Deploying an Azu app](docs/azu.md)
- [deploy.yml](docs/deploy-yml.md)
- [Previews of pull requests](docs/previews.md), and [AI agents](docs/agents.md)
- [Commands](docs/commands.md)
- [How a deploy works](docs/how-it-works.md): the steps, what is undone, databases, limits

## Development

```bash
shards install
crystal spec                      # fast; needs no server
crystal run lib/ameba/bin/ameba.cr -- src spec
mkdir -p bin && crystal build src/cli.cr -o bin/flint
docker build -t flint-e2e-host spec/e2e/host
docker build --build-arg DOCKER=no -t flint-e2e-bare spec/e2e/host
python3 spec/e2e/run.py           # deploys to two servers in containers, about two minutes
AZU=$(which azu) python3 spec/e2e/azu_app.py   # an app made with `azu new`; compiles it twice, about ten minutes
```

MIT. Part of the [Azu toolkit](https://github.com/azutoolkit).
