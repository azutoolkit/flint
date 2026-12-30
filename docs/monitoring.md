# Monitoring

`flint monitor` shows how the servers and the app are now, over the SSH login that a deploy uses:

```console
$ flint monitor
shop  14:02:11 UTC, over the last minute

203.0.113.10  load 0.42 on 4 CPUs, memory 3.1 GB of 7.8 GB, disk 41% full
  db      0.6% CPU   212 MB
  web     261230-120000-k3xq  12.34% CPU  180 MB (heap 48 MB)  42.1/s p50 3.4 ms p95 18 ms req  120.5/s p50 0.6 ms p95 4.1 ms SQL, 3 of 20 connections
  worker  261230-120000-k3xq  1.1% CPU    96 MB (heap 30 MB)

Slowest routes
  GET /orders/:id  3.1/s p50 21 ms p95 120 ms
```

On a terminal it goes on until Ctrl-C; `--once` shows it once, and `--json` answers one document for a script.

## What the app says

Load, memory and disk are there for every app. Requests, queries, jobs and the heap need one line in an Azu app:

```yaml
# shard.yml
dependencies:
  flint:
    github: azutoolkit/flint
```

```crystal
# src/blog.cr, after require "azu"
require "flint/monitor"
```

It does nothing outside a container that Flint started. There it counts what Azu reports anyway, and writes the numbers
every two seconds to a file in the container's memory. It opens no port, and only who can log in to the server can read it.

- **No address, parameter, SQL statement or error message is in it.** A route is shown as it is written in the source
  (`GET /orders/:id`). To see a slow statement, give
  the app `AZU_DB_INSTRUMENT: "true"` for a while: Azu then logs each one over `database.slow_query_ms`.
- Queries need `azu/cql`, and jobs `azu/joobq`. Jobs are counted in the container that runs them.
- A percentile is up to a fifth too high: the app keeps counts, not every duration.
- Requests for static files, and those that no route answers, are not in the list of routes.

## What it does not do

It shows now. It keeps nothing, draws no history and sends no alarm: for that, let a monitoring service call your
`/health` address, and a script look at `flint monitor --json` and `flint accessory list --json`.
