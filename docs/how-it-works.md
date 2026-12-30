# How a deploy works

## The steps

| Step | Where | What | When a later step fails |
| --- | --- | --- | --- |
| `lock` | every host | nobody else deploys this service | unlock, last of all |
| `build`, `push`, `pull` | here, then every host | the image, tagged with the release's id | nothing: the image is removed by the next deploy |
| `build`, `send` | here, then every host | the same with `registry.mode: direct`: over SSH | |
| `boot` | web hosts | the new container, without traffic | remove it |
| `snapshot` | the database's host | only with `migrate.snapshot`: save the database | nothing: the backup stays |
| `migrate` | one host | your command, in the new image | the database stays as the migration left it, or with `on_failure: restore` the snapshot comes back |
| `health` | web hosts | wait for a `200`, asked from the proxy's side | nothing to undo |
| `canary-route`, `canary`, `gate` | web hosts | only with `canary_gate`: serve the release at `canary_host`, and wait for `flint promote` | take it away |
| `route` | web hosts | tell the proxy about `proxy.host`, when it does not know it | put the old route back |
| `swap` | web hosts | send everyone to the new release | send everyone back |
| `edge` | the server in front | only with `tls.mode: edge`: spread the traffic over the web hosts, when it does not yet | put the old route back |
| `roll-<role>` | that role's hosts | start the new container, see it stay up for `settle_time`, stop the old | start the old again |
| | | **The release is live. From here on nothing is undone** | |
| `drain` | every host | stop the old containers, with `drain_timeout` to finish | |
| `prune` | every host | keep `retain_releases` older releases, remove the rest | |
| `clean` | here | keep the newest 3 images where they are built | |
| `unlock` | every host | | |

The old web containers run until everything that can fail is behind, so going back is as quick as going forward.

## Why no request is lost

Caddy looks the address of the app up in a small file for every request. The swap replaces that file with a rename, and
the next request goes to the new release. Requests and WebSockets that are open stay where they are. A new route,
of any service on the host, does make Caddy load its configuration again: WebSockets stay open for up to 24 hours after that.

Changing Caddy's configuration would be the usual way, and it reloads the server. Measured under load, 40 such changes
lost 20 requests, and 43 file swaps lost none. So Flint changes the configuration only when a route itself changes,
which is on the first deploy of a service, and when `proxy` does.

For the old release to finish its work, the app has to stop accepting, finish and exit on `SIGTERM`, in less than
`drain_timeout`. Azu does, within its `SHUTDOWN_TIMEOUT` (30 seconds unless set).

## The journal, and resuming

Before a step runs, Flint writes "started" to `.flint/state.db`, and "done" after it. Each entry is copied to the first
web host as well (`/var/lib/flint/services/<service>/sagas`).

- **Flint is killed, or the laptop goes to sleep.** `flint deploy --resume ID` reads the journal and goes on. A step
  that was started and has no result is run again; every step can be repeated. A migration goes on by itself on the
  server, and the resumed deploy waits for the same one.
  With `registry.mode: direct` and no `builder.host`, only the machine that built the image can go on before it is sent.
- **A host cannot be reached.** The deploy stops there and can be resumed or aborted. During `swap` and `roll` it is
  undone at once instead, so the hosts do not serve different releases.
- **An undo fails.** Flint undoes what it can, keeps the lock, and names the hosts to look at. `--resume` tries the
  rest again.

Two flints cannot work on one deploy: the one that runs it says so on the server every 10 seconds, and another may take
over once it was silent for 30.

## Databases

**A failed deploy does not undo a migration.** The old release serves until the swap and keeps writing, so going back
to a snapshot would lose those writes. Write migrations that both releases can live with: add a column in one deploy,
stop using the old one in the next, and drop it in a third. `flint rollback` does not touch the database either.

A migration that fails ends the deploy before the new release gets traffic. On PostgreSQL, CQL runs migrations in a
transaction, so a failed one leaves nothing behind. MySQL cannot do that for `CREATE` and `ALTER`.

`migrate: { snapshot: db }` saves an [accessory](accessories.md) right before the migration. The backup has the id of
the release, so you can decide later: `flint accessory restore db RELEASE`.

`on_failure: restore` does it by itself when a later step fails, and when you `flint abort` a deploy that was
interrupted. **What the old release wrote since the snapshot is then gone from the database.** It is not lost for good:
the restore first saves the data as a backup of its own. Use it for an app that can be read-only during a deploy, or
that has a migration no old release can live with. It is refused together with `canary_gate`, which can wait for hours.

## On the servers

Everything is in `/var/lib/flint`, and every container carries the label `flint.service`. Flint touches nothing else,
so other containers can live next to it. Several services share the hosts and the proxy; each has its own lock.

The proxy's admin interface has no password, so it is a socket that only the ssh user can open, not a port.

## Limits

- **Certificates are on one server per service**: the web host, or with several the
  [`edge`](deploy-yml.md#several-web-hosts). Two servers that both answer for a name need a load balancer in front that
  has the certificate, and `tls: { mode: off }`.
- **A new route can cost a request.** When Caddy reloads it closes a connection whose request it is reading in that
  instant, without an answer. In a test with 1000 requests a second that was one request in every three reloads. It
  happens when a service comes to a host, a host name changes, the first canary is shown, and when a
  [preview](previews.md) comes or goes; it concerns every service on that host. An ordinary deploy reloads nothing.
- **A host that you take out of `deploy.yml` is not cleaned up.** Its containers run on until you stop them:
  `docker rm -f $(docker ps -aq --filter label=flint.service=shop)` on that host.
- All hosts of a service have one architecture.
- An image name that several services share is fine; a service name is not: it is what keeps them apart on a host.
