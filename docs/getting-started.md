# Getting started

You need a Linux server that you can log in to with an SSH key, Docker on the machine you deploy from, and an
app with a `Dockerfile` that answers `200` on a health path. A Docker registry is optional: with
[`registry: { mode: direct }`](deploy-yml.md#registry) the image goes to the server over SSH.

An app made with `azu new` has a shorter way: [Deploying an Azu app](azu.md).

## 1. Describe the deploy

`flint init` writes a first `deploy.yml`. With everything in it, it looks like this:

```yaml
service: shop
image: ghcr.io/acme/shop
registry: { server: ghcr.io, username: acme, password: { secret: REGISTRY_TOKEN } }
ssh: { user: deploy }
roles:
  web: { hosts: [203.0.113.10], port: 4000 }
  worker: { hosts: [203.0.113.10], command: ["./shop", "worker"] }
proxy: { host: shop.example.com }
env:
  clear: { CRYSTAL_ENV: production }
  secret: [DATABASE_URL, CSRF_SECRET]
migrate: { command: ["./shop", "db:migrate"] }
```

`flint config` checks it and shows every default. An unknown key or a wrong value is reported with its line.

For completion in an editor, run `flint config --schema > deploy.schema.json` and put
`# yaml-language-server: $schema=deploy.schema.json` on the file's first line.

## 2. Give it the secrets

`deploy.yml` holds only the names. The values come from, in this order:

1. the environment of the shell that runs `flint` (the way for CI),
2. the output of `secrets.command`, for a password manager:

   ```yaml
   secrets: { command: [op, inject, --in-file, secrets.tpl] }
   ```
3. `.flint/secrets.env`, with `NAME=value` lines.

Flint keeps `.flint` out of git by itself. Add a line `.flint` to `.dockerignore`, so that `COPY . .` does not take it
into the image; `flint deploy` refuses to build without it.

## 3. Prepare the server

Log in once with plain `ssh`, compare the host key's fingerprint and accept it: Flint refuses a host it does not know.
Then:

```console
$ flint setup
203.0.113.10: install Docker (Ubuntu 24.04.5 LTS)
203.0.113.10: make /var/lib/flint
203.0.113.10: make the network flint-net
203.0.113.10: start the proxy caddy:2.11-alpine on ports 80 and 443
Make these changes? [y/N]:
```

It checks every host before it changes the first. A user other than root needs `sudo` without a password for this, and
only for this. Such a user is added to the group `docker`, which amounts to root on that server.

Point the DNS record of `proxy.host` at the server, and let ports 80 and 443 in. Caddy then gets the certificate by
itself. Docker opens published ports past `ufw`; Flint publishes no other port.

## 4. Deploy

```console
$ flint deploy --plan    # what would happen; changes nothing
$ flint deploy
```

`flint rollback` puts the release before live again.

## From CI

```yaml
- run: flint deploy
  env:
    REGISTRY_TOKEN: ${{ secrets.REGISTRY_TOKEN }}
    DATABASE_URL: ${{ secrets.DATABASE_URL }}
    CSRF_SECRET: ${{ secrets.CSRF_SECRET }}
```

The job needs the SSH key in an agent, and the servers' host keys in `~/.ssh/known_hosts`. Write them there from a
value you stored; an `ssh-keyscan` in the job would trust whoever answers.
