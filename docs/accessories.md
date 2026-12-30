# Databases and backups

An *accessory* is a database or a store that the app needs: PostgreSQL, Redis, or a SQLite file. Flint starts it on one
of your servers, saves it every day, and puts a backup back when you ask. **No deploy touches it**, and neither does a
rollback.

```yaml
accessories:
  db:
    type: postgres
    version: "17"
    host: 10.0.0.1
    password: { secret: DB_PASSWORD }
    backup: { at: "03:00", keep: 7 }
  jobs:
    type: redis
    version: "7"
    host: 10.0.0.1
    password: { secret: REDIS_PASSWORD }
```

```bash
flint setup                 # once per server, also for one that only has a database
flint accessory boot
```

`boot` prints how the app connects: `postgres://shop:<DB_PASSWORD>@shop-db:5432/shop`. Put that, with the password, in
the app's `DATABASE_URL` secret. The name `shop-db` works for every container on the same server, and nothing on the
internet can connect. An app on *another* server needs `publish: 10.0.0.1:5432` with an address of a private network:
Docker opens that port past a firewall such as `ufw`, and PostgreSQL's connection is not encrypted.

## Changing one

Change `deploy.yml` and run `flint accessory boot` again. It says what it would do and asks first. Replacing a container
takes the database away for some seconds; when it does not start with the new settings, the old container comes back. The
data is in a volume and stays.

| Change | |
| --- | --- |
| A new password in the secrets | Redis: `flint accessory boot jobs --force`. PostgreSQL reads the variable only when the volume is empty: change it with `alter role` first |
| PostgreSQL 17 to 18 | `boot` refuses, since 18 cannot read the data of 17. Add a second accessory with the new version, copy a backup into it, and point the app at it |
| `flint accessory remove db` | Takes away the container and the timer. The volume and the backups stay |

## Backups

`backup.at` is a time of the day in UTC. The server saves by itself, with a systemd timer; the machine you deploy from
can be off. `flint accessory backup` does the same now. The last `keep` backups stay on the server, in
`/var/lib/flint/backups/<service>/<name>`, readable by the SSH user only.

| | What is saved | Meanwhile |
| --- | --- | --- |
| `postgres` | `pg_dump`, compressed | Goes on |
| `redis` | A snapshot (RDB) | Goes on |
| `sqlite` | `VACUUM INTO`, compressed: one moment of the database, also while the app writes | Goes on |

A server that breaks takes its backups with it, so give them a second place. Any S3 service will do:

```yaml
    backup:
      at: "03:00"
      to: s3://my-bucket/shop
      endpoint: https://ACCOUNT.r2.cloudflarestorage.com   # leave out for Amazon S3
      region: auto
      access_key: { secret: BACKUP_KEY }
      secret_key: { secret: BACKUP_SECRET }
```

Flint adds to the bucket and deletes nothing there: `keep` is about the server. Let the bucket expire old files with a
lifecycle rule. The keys are in the settings of a stopped container (`<service>-<name>-upload`), so whoever may use Docker
on the server can read them: give them this bucket only.

`flint accessory list` shows when each was saved last, and says so when the last backup failed. Look at it, or let a
script do so with `--json`: Flint sends no alarms.

`migrate: { snapshot: db }` in `deploy.yml` also saves it before every migration. Those backups have the id of the
release, and the newest `keep` of them stay besides the daily ones.

## Restoring

```bash
flint accessory list db              # the backups, on the server and in the bucket
flint accessory verify db            # restores the latest into something that is thrown away, and says what is in it
flint accessory restore db latest    # or an id from the list
```

A restore **saves the data of now first**, and prints that backup's id: restoring the wrong one can be undone. `keep`
does not remove backups in a restore; the next daily one does. Everything written since the backup was made is not in it.

| | How | For the app |
| --- | --- | --- |
| `postgres` | Into a new database, which then takes the old one's name | Its connections are closed; it has to connect again |
| `redis` | The server restarts with the backup | Away for some seconds, longer with much data |
| `sqlite` | In one transaction, into the same file | Open connections see the old data as they see any change |

A backup that is damaged is refused, and the data stays as it is.

## SQLite

A SQLite database is a file in a [volume](deploy-yml.md#volumes) of the app, so there is nothing to start. The accessory
is its backups:

```yaml
volumes: [shop-data:/data]
accessories:
  db: { type: sqlite, host: 10.0.0.1, volume: shop-data, file: shop.db, backup: { at: "03:00" } }
```

## On your own machine

`flint dev` starts the databases of `deploy.yml` here, with the same versions and settings, and prints how the app reaches
them:

```console
$ flint dev
db started
jobs started
DATABASE_URL=postgres://shop:development@127.0.0.1:5432/shop
REDIS_URL=redis://:development@127.0.0.1:6379
```

What an Azu app [declares](azu.md#what-the-app-declares) and `deploy.yml` does not have is started too, under the variable
the app names. `flint dev -- azu dev` runs a program with that environment. The databases run on until `flint dev --stop`; the data stays
in volumes such as `shop-dev-db`. Everything is on this machine only: no server is asked, no data of a server is used, and
the password is not the real one. When a port is taken, the next free one is used and printed. The first PostgreSQL is
`DATABASE_URL` and the first Redis `REDIS_URL`; a second one called `stats` is `STATS_DATABASE_URL`.

## What it does not do

One server runs one copy: there is no replication and no failover. A backup every day can lose a day. When that is too
much, use a managed database, and give the app its address; Flint does not need to know about it.
