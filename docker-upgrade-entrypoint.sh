#!/usr/bin/env bash
set -Eeo pipefail

# The official entrypoint is source-guarded (_is_sourced): sourcing it only
# defines its helper functions (docker_setup_env, docker_temp_server_start,
# docker_temp_server_stop, _pg_want_help, ...) without running _main.
source /usr/local/bin/docker-entrypoint.sh

upgrade_extensions() {
	# TimescaleDB pins its .so to the installed extversion, so a session to an
	# affected DB fails at its first statement -- EXCEPT when that statement is
	# ALTER EXTENSION timescaledb UPDATE, which the loader special-cases.
	# Hence: blind per-DB ALTER, one fresh session each, errors tolerated
	# ("does not exist" / "already up to date" are the normal cases).
	# template1 first, so the DB enumeration below cannot be blocked by it.
	psql -X -U "$POSTGRES_USER" -d template1 \
		-c 'ALTER EXTENSION timescaledb UPDATE;' 2>/dev/null || :
	local db stmts
	for db in $(psql -X -U "$POSTGRES_USER" -d template1 -At \
			-c 'SELECT datname FROM pg_database WHERE datallowconn'); do
		psql -X -U "$POSTGRES_USER" -d "$db" \
			-c 'ALTER EXTENSION timescaledb UPDATE;' 2>/dev/null || :
		# Everything else: update whatever lags the shipped default version.
		stmts="$(psql -X -U "$POSTGRES_USER" -d "$db" -At \
			-c "SELECT format('ALTER EXTENSION %I UPDATE;', e.extname)
			      FROM pg_extension e
			      JOIN pg_available_extensions a ON a.name = e.extname
			     WHERE a.default_version <> e.extversion")" || :
		if [ -n "$stmts" ]; then
			echo "pg-trx: upgrading extensions in \"$db\":"
			printf '%s\n' "$stmts"
			printf '%s\n' "$stmts" | psql -X -U "$POSTGRES_USER" -d "$db" \
				-v ON_ERROR_STOP=1 \
				|| echo >&2 "pg-trx: WARNING: extension upgrade failed in \"$db\" -- continuing startup"
		fi
	done
}

if [ "${1:0:1}" = '-' ]; then
	set -- postgres "$@"
fi

if [ "$1" = 'postgres' ] && ! _pg_want_help "$@"; then
	docker_setup_env
	docker_create_db_directories
	if [ "$(id -u)" = '0' ]; then
		exec gosu postgres "$BASH_SOURCE" "$@"
	fi
	if [ -n "$DATABASE_ALREADY_EXISTS" ]; then
		if [ "${PG_TRX_UPDATE_EXTENSIONS:-on}" = 'off' ]; then
			echo 'pg-trx: PG_TRX_UPDATE_EXTENSIONS=off; skipping extension upgrade'
		else
			# Mirrors the official init path: required when the cluster was
			# initialized with password auth on local sockets
			# (POSTGRES_INITDB_ARGS like --auth-local=scram-sha-256).
			export PGPASSWORD="${PGPASSWORD:-$POSTGRES_PASSWORD}"
			if docker_temp_server_start "$@"; then
				upgrade_extensions
				docker_temp_server_stop
			else
				# e.g. incompatible data directory: let the stock entrypoint
				# produce the canonical error instead of dying mid-wrapper.
				docker_temp_server_stop 2>/dev/null || :
				echo >&2 "pg-trx: WARNING: could not start temporary server; skipping extension upgrade"
			fi
			unset PGPASSWORD
		fi
	fi
fi

exec docker-entrypoint.sh "$@"
