# Upgrade Guide: existing databases to a new pg-trx image

This guide covers moving a running PostgreSQL data directory from an older `ghcr.io/nudzo/pg-trx` image to a newer one. Extension catalog updates run automatically through the image entrypoint (see [Automatic Extension Upgrades](README.md#automatic-extension-upgrades)). This guide covers what to do around that: backup, verification, PostgreSQL release-note actions, rollback, and the manual fallback.

Target versions of the current image:

| Component | Version |
|---|---|
| PostgreSQL | 17.12 |
| pgvector | 0.8.7 |
| TimescaleDB | 2.32.1 |
| system_stats | 4.1 |

## TL;DR

1. **Back up first.** The upgrade runs on the first start of the new image, without asking, and it cannot be undone.
2. Swap the image, keeping the same data volume. No `pg_upgrade` and no dump/restore: within 17.x this is a PostgreSQL **minor** upgrade.
3. The entrypoint runs `ALTER EXTENSION ... UPDATE` in every database before the server accepts connections.
4. **Verify** that every database reports the new extension versions. A failed TimescaleDB update is not logged.
5. Review the PostgreSQL release-note actions (REINDEX, backups).

## How the automatic upgrade works

TimescaleDB loads its library by the version recorded in each database's catalog (`timescaledb-<extversion>.so`). The image ships only the current version's library, so a database still cataloged at an older version cannot load TimescaleDB until it is updated. The loader allows exactly one way out: `ALTER EXTENSION timescaledb UPDATE` as the **first statement of a fresh session**. `docker-upgrade-entrypoint.sh` does this for you:

```mermaid
flowchart TD
    S[Container start] --> A{"First arg is postgres<br/>(not --help)?"}
    A -- no --> X[exec docker-entrypoint.sh]
    A -- yes --> B{Data directory<br/>already initialized?}
    B -- "no (fresh volume)" --> X
    B -- yes --> C{PG_TRX_UPDATE_EXTENSIONS=off?}
    C -- yes --> X
    C -- no --> D[Start temporary socket-only server]
    D -- fails --> W1[WARNING: skipping upgrade] --> X
    D -- ok --> E[template1: ALTER EXTENSION timescaledb UPDATE]
    E --> F[For each database with datallowconn]
    F --> G["Fresh session: ALTER EXTENSION timescaledb UPDATE<br/>(errors suppressed)"]
    G --> H["ALTER EXTENSION ... UPDATE for every other extension<br/>whose extversion differs from the shipped default_version"]
    H -- fails --> W2["WARNING: extension upgrade failed in db"] --> F
    H --> F
    F -- done --> I[Stop temporary server] --> X
    X --> P[PostgreSQL serves clients]
```

| Component | Library naming | After the image swap | Handled by |
|---|---|---|---|
| TimescaleDB | Versioned (`timescaledb-<ver>.so`) | Unusable until updated | Entrypoint, blind per-database `ALTER` |
| pgvector | Unversioned (`vector.so`) | Works; catalog version lags | Entrypoint, version-lag query |
| system_stats | Unversioned | Works | Entrypoint, if the version lags |
| PostgreSQL | Same on-disk format within 17.x | Starts normally | Release-note actions are manual (below) |

### When the automatic upgrade does NOT run

- `PG_TRX_UPDATE_EXTENSIONS=off` is set.
- The container's entrypoint is overridden (for example `entrypoint:` in Compose pointing at `docker-entrypoint.sh`).
- The command does not start with `postgres` (or a `-flag`, which is treated as `postgres -flag`).
- The temporary server fails to start; the log then says `pg-trx: WARNING: could not start temporary server; skipping extension upgrade`.

In these cases use the [manual procedure](#manual-procedure).

## Procedure

The commands below assume these variables. Adjust them to your deployment.

```bash
CONTAINER=pg               # container name
PGUSER=postgres            # superuser (POSTGRES_USER)
OLD_IMAGE=ghcr.io/nudzo/pg-trx:full-17.10-pgv0.8.6-tsdb2.29.1-sysstat4.1   # the image you run now
NEW_IMAGE=ghcr.io/nudzo/pg-trx:full-17.12-pgv0.8.7-tsdb2.32.1-sysstat4.1
```

### 1. Back up

A TimescaleDB downgrade is not supported, and the old image does not ship the new versioned library. **The backup is the only rollback path.**

```bash
docker exec "$CONTAINER" pg_dumpall -U "$PGUSER" > "pg-trx-backup-$(date +%F).sql"
```

A filesystem or volume snapshot taken while the container is stopped works too.

### 2. Record current state

```bash
for db in $(docker exec "$CONTAINER" psql -X -At -U "$PGUSER" -d postgres \
    -c "SELECT datname FROM pg_database WHERE datallowconn ORDER BY 1"); do
  echo "== $db"
  docker exec "$CONTAINER" psql -X -At -U "$PGUSER" -d "$db" \
    -c "SELECT extname || ' ' || extversion FROM pg_extension WHERE extname IN ('timescaledb','vector','system_stats') ORDER BY 1"
done
```

### 3. Swap the image

Stop the container and recreate it from `$NEW_IMAGE` with the **same** data volume, environment and command. For Docker Compose, change the `image:` tag and run `docker compose up -d`.

`/docker-entrypoint-initdb.d/init-extensions.sql` does **not** run again, because the data directory already exists. Watch the startup log:

```bash
docker logs -f "$CONTAINER"
```

Expected: one `ALTER EXTENSION` line per database that has TimescaleDB, plus `pg-trx: upgrading extensions in "<db>":` for each database where pgvector (or another extension) was updated, then the normal PostgreSQL startup messages.

### 4. Verify

Re-run the loop from step 2. **Every** database that has TimescaleDB must report `timescaledb 2.32.1`, and pgvector must report `vector 0.8.7`.

> [!WARNING]
> The entrypoint suppresses errors from the TimescaleDB `ALTER`, because "extension does not exist" is the normal case in databases without TimescaleDB. A genuine failure therefore leaves **no trace in the log**. The version check in this step is the only reliable signal. If any database still shows the old TimescaleDB version, follow the [manual procedure](#manual-procedure) for it.

Also check:

```bash
docker exec "$CONTAINER" psql -X -U "$PGUSER" -c "SELECT version();"
docker logs --since 10m "$CONTAINER" 2>&1 | grep -iE 'pg-trx: WARNING|error|fatal' || echo "no errors"
```

If TimescaleDB jobs exist, none should be failing:

```sql
SELECT job_id, application_name, last_run_status
FROM timescaledb_information.job_stats
WHERE last_run_status = 'Failed';
```

### 5. Review PostgreSQL release-note actions

A minor upgrade needs no dump/restore, but 17.11 and 17.12 call for targeted follow-up in some setups. The entrypoint does **none** of this.

| Applies if you… | Action | Source |
|---|---|---|
| have btree indexes on `char(n)` / `bpchar` columns | `REINDEX` them | 17.12 |
| suspect index corruption (heavy VACUUM over multiple index passes, page deletions) | `REINDEX` the affected indexes | 17.12 |
| use incremental backups (`pg_basebackup --incremental`) | take a new **full** backup and base future incrementals on it | 17.12 |
| use `btree_gist` indexes on float columns that may contain NaN | `REINDEX` them | 17.11 |
| use `ltree` btree indexes with very long values (~14k+ labels) | `REINDEX` them | 17.11 |
| use logical replication with a third-party output plugin | add it to `output_plugin_libraries` | 17.11 |

To find `bpchar` btree indexes in a database:

```sql
SELECT DISTINCT i.indexrelid::regclass AS index_name
FROM pg_index i
JOIN pg_class c ON c.oid = i.indexrelid
JOIN pg_am am ON am.oid = c.relam AND am.amname = 'btree'
JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
WHERE a.atttypid = 'bpchar'::regtype;
```

Release notes: [17.11](https://www.postgresql.org/docs/release/17.11/), [17.12](https://www.postgresql.org/docs/release/17.12/).

## Manual procedure

Use this when the automatic upgrade did not run, or when step 4 shows a database still at the old TimescaleDB version. Each `psql -X -c` call is a fresh session in which the `ALTER` is the first statement. `-X` skips `.psqlrc`, which could otherwise run a statement first.

```bash
for db in $(docker exec "$CONTAINER" psql -X -At -U "$PGUSER" -d postgres \
    -c "SELECT datname FROM pg_database WHERE datallowconn ORDER BY 1"); do
  echo "== $db"
  docker exec "$CONTAINER" psql -X -U "$PGUSER" -d "$db" -v ON_ERROR_STOP=1 \
    -c "ALTER EXTENSION timescaledb UPDATE;" 2>&1 | grep -v 'does not exist'
  docker exec "$CONTAINER" psql -X -At -U "$PGUSER" -d "$db" -v ON_ERROR_STOP=1 -c "
    DO \$\$ BEGIN
      IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'vector') THEN
        ALTER EXTENSION vector UPDATE;
      END IF;
    END \$\$;"
done
```

Unlike the entrypoint, this loop shows TimescaleDB errors (only the expected `does not exist` is filtered). Re-run [step 4](#4-verify) afterwards.

## TimescaleDB changes up to 2.32.1

These only matter if you use hypertables, compression or continuous aggregates. If the extension is enabled but unused, the catalog tables involved are empty and the migrations have nothing to convert. Rows apply only if your starting version is older than the one listed.

| Version | Change |
|---|---|
| 2.28.0 | `_timescaledb_catalog.chunk_constraint` and `dimension_slice` tables removed (a compatibility view stays for now); adaptive chunking removed |
| 2.29.0 | PostgreSQL 15 support dropped (not relevant on 17) |
| 2.31.0 | Configurable extension hook order (`pgaudit` must come **after** `timescaledb` in `shared_preload_libraries`) |
| 2.32.0 | `bloom1_contains` removed; chunk operations require chunk ownership |
| 2.32.1 | Fixes background jobs failing on PostgreSQL 17.12+. **Minimum TimescaleDB version for PG 17.12** |

Full notes: [TimescaleDB releases](https://github.com/timescale/timescaledb/releases).

## Rollback

Once the new image has started on the volume, its catalogs are updated and the old image cannot use them: it does not ship the new `timescaledb-<ver>.so`.

1. Stop the container.
2. Restore the step 1 backup into a fresh data volume, or restore the volume snapshot.
3. Start `$OLD_IMAGE` on the restored volume.

## Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `could not access file "$libdir/timescaledb-<old-version>"` | That database's TimescaleDB catalog was not updated | [Manual procedure](#manual-procedure) |
| `extension "timescaledb" cannot be updated after the old version has already been loaded` | `ALTER` was not the first statement of the session | Reconnect with `psql -X` and run only the `ALTER` |
| `"timescaledb" already loaded with a different version` (session terminated) | A session that predates the update touched TimescaleDB | Reconnect; new sessions load the new version |
| `pg-trx: WARNING: could not start temporary server` | Data directory unusable by this PostgreSQL (e.g. a different major version) | Fix the underlying startup error shown next by the stock entrypoint |
| `pg-trx: WARNING: extension upgrade failed in "<db>"` | A non-TimescaleDB extension update failed | Inspect the preceding error, fix, then re-run its `ALTER EXTENSION ... UPDATE` |

## Agent notes

Constraints for automated execution:

- Treat step 1 (backup) as a hard precondition, **before** the first start of the new image: the upgrade runs at start without confirmation and has no downgrade path.
- Do not rely on the startup log alone. Success means every database with `datallowconn` reports `timescaledb 2.32.1` (where installed) and `vector 0.8.7` (where installed). The entrypoint hides TimescaleDB `ALTER` errors.
- If you upgrade manually, run each `ALTER EXTENSION timescaledb UPDATE` in its own `psql -X -c` invocation. Never batch it after other statements in the same session.
- Check whether `PG_TRX_UPDATE_EXTENSIONS=off` or an entrypoint override is configured. If either is, the manual procedure is required.
- Step 5 actions depend on the workload. Report which apply and do not run `REINDEX` without approval: it locks tables (use `REINDEX CONCURRENTLY` where possible).
