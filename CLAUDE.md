# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project

Multi-stage Dockerfile that builds PostgreSQL with three extensions baked in: `pgvector`, `timescaledb`, and `system_stats`. The image is published to `ghcr.io/nudzo/pg-trx` for both `linux/amd64` and `linux/arm64`, and is intended as a drop-in replacement for the official `postgres` image.

The repo is just five meaningful files: `Dockerfile`, `init-extensions.sql`, `docker-upgrade-entrypoint.sh`, `.github/workflows/build-image.yml`, and `README.md`. There is no application code, no test suite, and no package manager.

## Build & test

```bash
# Local build (uses ARG defaults in Dockerfile)
docker build -t custom-postgres .

# Override versions
docker build \
  --build-arg PG_VERSION=17.10 \
  --build-arg PGVECTOR_VERSION=0.8.6 \
  --build-arg TIMESCALEDB_VERSION=2.29.1 \
  --build-arg SYSTEM_STATS_VERSION=4.1 \
  -t custom-postgres .

# Smoke test that extensions load
docker run -d --name pgtrx-test -e POSTGRES_PASSWORD=test custom-postgres
sleep 5
docker exec pgtrx-test psql -U postgres -c \
  "SELECT extname, extversion FROM pg_extension WHERE extname IN ('vector','timescaledb','system_stats');"
docker rm -f pgtrx-test
```

There is no lint or unit-test step. Validation is "does the image build on both arches and do the three extensions load."

## Architecture

Four-stage Dockerfile, one stage per extension plus a final assembly stage:

1. `pgvector-builder` — clones pgvector, `make && make install`
2. `timescaledb-builder` — clones TimescaleDB, runs `./bootstrap` then `make install`. Needs `libicu-dev` (PostgreSQL 17 links against ICU; missing this breaks the bootstrap with a `ucol.h` error — see commit `28516f9`).
3. `system-stats-builder` — clones system_stats, builds via PGXS
4. Final stage — starts from clean `postgres:${PG_VERSION}` and `COPY --from=...` the compiled `.so` files plus extension control/sql files. Build dependencies never make it into the final image.

The final stage also:
- Appends `shared_preload_libraries = 'timescaledb'` to `/usr/share/postgresql/postgresql.conf.sample` — **required** for TimescaleDB to function. This modifies the *sample* config so it's applied at `initdb` time for fresh data directories.
- Copies `init-extensions.sql` into `/docker-entrypoint-initdb.d/`, which the upstream postgres entrypoint runs automatically on first start (only on a fresh data directory — existing volumes won't re-run it).
- Installs `docker-upgrade-entrypoint.sh` as the image `ENTRYPOINT` (restoring `CMD ["postgres"]`, which setting `ENTRYPOINT` resets). On a *pre-existing* data directory it sources the upstream entrypoint's helpers, starts the socket-only temp server, runs `ALTER EXTENSION ... UPDATE` for every installed extension lagging its shipped `default_version` in every database, then execs the stock `docker-entrypoint.sh`. Needed because TimescaleDB's preloaded loader resolves `$libdir/timescaledb-<extversion>`, so a stale `extversion` on an upgraded image hard-fails every session. Fail-soft throughout; opt out with `PG_TRX_UPDATE_EXTENSIONS=off`.

## Version updates

Bump the four `ARG` lines at the top of `Dockerfile`. The GitHub Actions workflow extracts them from the Dockerfile via `grep`, so the Dockerfile is the single source of truth for default versions. `workflow_dispatch` can override them per-run.

When changing the PostgreSQL **major** version (currently 17), you must also update every hardcoded `17` in the Dockerfile:
- `postgresql-server-dev-17` package names in all three builder stages
- `/usr/lib/postgresql/17/lib/` and `/usr/share/postgresql/17/extension/` paths in the COPY statements
- The verification `ls` at the bottom

There is also a fixed `PG_VERSION: 17.10` in the workflow `env:` block as a fallback when `workflow_dispatch` runs without an input — keep it in sync with the Dockerfile ARG.

## CI / tagging

`.github/workflows/build-image.yml` runs on changes to `Dockerfile`, `init-extensions.sql`, `docker-upgrade-entrypoint.sh`, or itself. Four jobs:

1. `prepare` — extracts versions from the Dockerfile, computes `full-${PG}-pgv${PGV}-tsdb${TS}-sysstat${SS}` as the canonical generation tag
2. `build` — matrix over `linux/amd64` (ubuntu-latest) and `linux/arm64` (ubuntu-24.04-arm). Each arch builds natively (no QEMU) and pushes by digest only
3. `merge` — combines the per-arch digests into a multi-arch manifest, then creates `-amd64` / `-arm64` single-arch tags alongside it
4. `cleanup` — keeps the two most recent build *generations* (identified by the `full-*` tag) and deletes older container versions from GHCR. Versions without any `full-*` tag (PR/branch builds) are left alone

Default-branch tags pushed: `<major>` (e.g. `17`), `<full-version>` (e.g. `17.10`), the long `full-...` generation tag, and `latest` — plus `-amd64` / `-arm64` variants of each.

## Constraints to preserve

- The image must remain a drop-in replacement for `postgres:${PG_VERSION}` — do not override upstream labels, env vars, or volume layout. Only add labels under custom or `org.opencontainers.image.*` keys. The `ENTRYPOINT` is the one deliberate exception: `docker-upgrade-entrypoint.sh` only prepends the extension upgrade and then `exec`s the stock `docker-entrypoint.sh`, so all upstream entrypoint behaviour (initdb, `POSTGRES_*` env, `/docker-entrypoint-initdb.d`, `--help`/`--version` pass-through) is preserved.
- The Dockerfile must build standalone (outside GitHub Actions) with no external scripts beyond what's in this repo (`init-extensions.sql`, `docker-upgrade-entrypoint.sh`).
- Both `linux/amd64` and `linux/arm64` must build successfully.
