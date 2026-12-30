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
