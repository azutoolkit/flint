# Previews of pull requests

`flint preview up 12` puts the current commit at `https://pr-12.preview.example.com`, with a database of its own.
`flint preview down 12` takes it away, with everything it stored.

```yaml
preview:
  host: 10.0.0.9
  domain: preview.example.com
  addresses: { DATABASE_URL: db }
```

1. Point `*.preview.example.com` at the server, and run `flint setup` once: it prepares `preview.host` too.
2. Put the preview's secrets in `.flint/preview.env`, or name a `command` that prints them. They are test keys, not
   the app's.
3. `flint preview up 12 --plan` shows what would happen, `flint preview up 12` does it.

A preview is a service of its own, `shop-pr-12`, made from the same `deploy.yml`: the same image, roles, port and
migration, all on `preview.host`. It goes up like any deploy, so a second `up` replaces the first without a gap, and a
broken one is undone. What differs:

| | |
| --- | --- |
| Databases | `addresses` says which variable leads to which accessory. Those are started for the preview, empty, with a new password. They stay through every `up` until `down` |
| Volumes | Its own: `shop-files` becomes `shop-pr-12-files` |
| `env.clear` | The app's, with `preview.env` over it |
| `env.secret` | The same names, with values from `preview.secrets`. A value is never taken from `.flint/secrets.env` |
| Backups, snapshots, the canary gate | None |

An Azu app that [declares its databases](azu.md#what-the-app-declares) needs no `addresses`.

`logs`, `exec` and `status` work on a preview with `--preview 12`. `flint preview list` shows which are there.

## It cannot reach the app's data

`up` stops when a value names one of the app's databases, such as `shop-db`, or when `.flint/preview.env` has the same
database address as `.flint/secrets.env`. It cannot know what else you put in there: a live payment key is one, and it
works in a preview like anywhere. Set such a name to nothing with `preview.env: { STRIPE_KEY: "" }`.

A preview runs code that nobody has reviewed. Give previews a server of their own, so that a mistake there costs
nothing: containers on one host share its memory, its disk and Flint's network.

## Forgotten ones

`up` sets the time a preview has left, `ttl`. A timer on the server looks every hour and takes away what is past it,
with its data. It works without Flint, your laptop or your CI.

## On GitHub

```yaml
name: Preview
on:
  pull_request:
    types: [opened, reopened, synchronize, closed]
concurrency: preview-${{ github.event.number }}
jobs:
  preview:
    # A fork's pull request is a stranger's code, and must not get the key of a server.
    if: github.event.pull_request.head.repo.full_name == github.repository
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      # Install flint, then put the ssh key and the server's host key in ~/.ssh.
      - if: github.event.action != 'closed'
        run: flint preview up ${{ github.event.number }}
        env:
          CSRF_SECRET: ${{ secrets.PREVIEW_CSRF_SECRET }}
      - if: github.event.action == 'closed'
        run: flint preview down ${{ github.event.number }}
```

A job that was cancelled leaves a deploy half done: the next `up` undoes it first. `down` is fine when there is nothing.

## Limits

- Let's Encrypt gives 50 certificates a week for a domain and what is under it, and every new preview needs one. With
  more, set `tls: { mode: off }` and put something that has a certificate for `*.preview.example.com` in front.
- A new preview, and one that goes, makes the proxy of its server load its configuration again. Under load that can cost
  a request of whatever else is served there.
- The database starts empty. Let the app's migration or a seed command fill it: a copy of real data does not belong
  in a preview.
