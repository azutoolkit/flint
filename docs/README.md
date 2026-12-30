# Flint

![Flint: zero-downtime saga deploys and Azu dev telemetry](assets/flint-hero.jpg)

Flint deploys containers to your own Linux servers over SSH. It is one binary on your machine, and the servers need
nothing but Docker. Every deploy is a written plan whose steps are recorded one by one, so it can be read beforehand,
resumed after a crash, and undone when a step fails.

- **No request is dropped by an ordinary deploy.** The new release starts next to the old one, gets traffic only once it
  is healthy on every host, and the old one finishes its requests. [When a request can be lost](how-it-works.md#limits)
- **A failure undoes itself.** Containers and routes go back, newest step first. A migration stays, unless you ask for
  [a snapshot](how-it-works.md#databases).
- **It can be resumed from another machine.** A copy of the journal is on your first web host.
- **Secrets travel over SSH's stdin**, and are in no command line, plan or log of Flint.

## Install

On Linux, or macOS 15 and newer. The command takes the release for your system and processor, `x86_64` or `arm64`:

```bash
curl -fsSL "https://github.com/azutoolkit/flint/releases/latest/download/flint-$(uname -s | tr A-Z a-z)-$(uname -m | sed s/aarch64/arm64/).tar.gz" | tar -xz flint
sudo mkdir -p /usr/local/bin && sudo install flint /usr/local/bin/
flint version
```

By hand, take the archive from the [releases](https://github.com/azutoolkit/flint/releases/latest); `darwin` is macOS.
`SHA256SUMS`, next to the archives, has their checksums. "The file could not be run" or "exec format error" means that
the binary is for another system.

## Where to go

| You want to | Read |
| --- | --- |
| Deploy an app that has a `Dockerfile` | [Getting started](getting-started.md) |
| Deploy an app made with `azu new` | [Deploying an Azu app](azu.md) |
| Run PostgreSQL or Redis on your server, with backups | [Databases and backups](accessories.md) |
| Give each pull request an address and a database | [Previews of pull requests](previews.md) |
| See load, requests and queries of a running app | [Monitoring](monitoring.md) |
| Let an agent propose a deploy that you approve | [AI agents](agents.md) |
| Look up a key or a command | [deploy.yml](deploy-yml.md), [Commands](commands.md) |
| Know what each step does, and what is undone | [How a deploy works](how-it-works.md) |

## Where it deploys to

Any x86-64 or ARM64 Linux server you can reach with an SSH key: a VPS, a cloud VM, a machine at home. `flint setup`
installs Docker on Debian, Ubuntu, Fedora and the RHEL family, and uses the Docker it finds elsewhere. Flint does not
create servers, and does not deploy to Kubernetes or to app platforms.
