# Deploying an Azu app

For an app made with `azu new`. In its directory:

```console
$ flint init --azu --server 203.0.113.10 --domain blog.example.com --image ghcr.io/acme/blog
wrote    deploy.yml
wrote    Dockerfile
wrote    src/release_tasks.cr
wrote    .flint/secrets.env
changed  src/server.cr
changed  .dockerignore

Next
  1. Fill in REGISTRY_TOKEN in .flint/secrets.env
  2. Commit, then run `flint setup` and `flint deploy`
```

`--direct` in place of `--image` needs no registry: the image goes to the server over SSH.

It keeps files that exist, so a `Dockerfile` from `azu new --docker` stays as it is, and it stops when there is a
`deploy.yml`.

## What it sets up

- **Migrations.** `azu db:migrate` needs the compiler, which is not in the image. `src/release_tasks.cr` gives the app's
  own binary the task: `./blog db:migrate` applies the pending migrations and ends. Every deploy runs it in the new
  image before that image gets traffic. The old release is still serving then, so write migrations that suit both.
- **Jobs.** An app with classes in `src/jobs` gets a role `worker` that runs `./blog worker`: JoobQ in a container of its
  own. It needs `REDIS_URL`.
- **SQLite.** The database lives in the volume `blog-data`, on one server. Keep `web` on one host.
- **PostgreSQL or MySQL.** `DATABASE_URL` is a secret that you fill in.
- **Secrets.** The names come from `Azu::Env.secret` in the code and from `.env.example`. `CSRF_SECRET` and
  `SESSION_SECRET` get random values in `.flint/secrets.env`. Keep a copy: with another value every session ends.
- **The visitor's address.** `TRUSTED_PROXIES` makes the app believe Caddy about the address and about `https`.
- **Time to finish.** `drain_timeout` is 40 seconds, longer than the 30 that Azu gives open requests. Azu closes its
  WebSockets with a close frame at the start of that time, and clients connect again, to the new release.

## What the app declares

An app can say in its code which databases, Redis servers and secrets it needs:

```crystal
Azu.infrastructure do
  database :main, url: "DATABASE_URL", engine: :postgres
  redis :jobs, url: "REDIS_URL"
  secret "STRIPE_KEY"
end
```

Flint reads that from the files under `src`, without compiling them.

- **`flint init --azu`** writes a PostgreSQL and a Redis [accessory](accessories.md) on your server, with a daily backup,
  and puts their passwords and the finished addresses into `.flint/secrets.env`. A SQLite database becomes a file in the
  volume. MySQL, a database without `engine:` and other secrets are for you to fill in. Then the order is `flint setup`,
  `flint accessory boot`, `flint deploy`.
- **`flint deploy`** stops before it asks a server when a declared variable is neither under `env.clear` nor under
  `env.secret`, or when the address in it is of another kind, such as `mysql://` for a PostgreSQL database.
- **`flint dev`** starts what is declared on your own machine, under the variables the app reads, also before there is a
  `deploy.yml`.

Nothing is created besides containers on servers you have: no cloud database, no bucket, no server. What the declaration
means to the app itself is in Azu's documentation, *Declared infrastructure*.

## Deployments in the dashboard

`flint/dev` adds a tab **Deployments** to `/dev-dashboard`: the newest deploy with every step on every server, its output,
and all deploys made from this directory. A deploy that waits at the canary gate has the buttons **Promote** and
**Abort**, one that stopped has **Go on**, and an older release has **Serve it again**.

```yaml
# shard.yml
dependencies:
  flint:
    github: azutoolkit/flint
```

```crystal
# src/blog.cr, after require "azu/dev"
require "flint/dev"
```

- It reads and does everything through the `flint` program, which has to be on the `PATH`, or named by the variable
  `FLINT`. So a button has the locks and checks of the command line, and the app links nothing more.
- **Now** draws the newest deploy step by step from top to bottom, with each step on every server. While it goes on the page
  follows it, and *Replay* plays a finished one again. **Deploys** is the history.
- **Previews** deploys the current commit as a [preview](previews.md). Give it the number of a pull request and press *Show the
  plan*; *Deploy the preview* appears under a plan that worked, and does just that. The previews on the server are listed when you
  ask, since that takes a connection to it. *Take it away* removes one with its data.
- Only a browser on the same machine can press a button, as with every other action of the dashboard. Nothing of it runs
  outside development.
- **Your development settings do not reach a deploy.** The app has loaded `.env`, and flint takes a secret from its
  environment first. So a button passes on only `PATH`, `HOME`, the SSH agent, Docker's and the proxy's variables. Keep
  the secrets in `.flint/secrets.env` or behind `secrets.command`; one that is only in your shell is reported as missing.
- Under `azu dev` the same is in the terminal, in the view **Deployments** (`P`).
- When `azu dev` builds the app anew it also stops a flint that a button started. That deploy stops between two steps:
  **Go on** finishes it.
