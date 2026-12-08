#!/usr/bin/env bash
# Streams ONE backup item of this DIGIT box to stdout, for the backup server to pull into restic.
set -euo pipefail

# Usage: digit-backup-export <item>
#   postgres      pg_dumpall of docker-postgres (all databases + users)
#   mcp-postgres  pg_dumpall of digit-mcp-postgres
#   mongo         mongodump archive of novu-mongo (Novu templates, subscribers)
#   minio         tar of the MinIO volume (complaint attachments)
#   openbao       tar of the OpenBao volume (secret storage)
#   config        tar of /opt/digit (incl. .env, .openbao/init.json) and /etc/nginx

# CONFIGURATION
DIR="${DIGIT_DIR:-/opt/digit}"
PROJ="$(basename "$DIR")"
PG="${PG_CONTAINER:-docker-postgres}"
DBU="${DB_USER:-egov}"
MCPPG="${MCP_PG_CONTAINER:-digit-mcp-postgres}"
MONGO="${MONGO_CONTAINER:-novu-mongo}"

# Ask Docker where a volume lives given $1
volume_dir() {
  docker volume inspect -f '{{.Mountpoint}}' "${PROJ}_$1"
}

# Copy live volumes (while they are still being used) : tar exits 1 if a file changes while it is read. Accept 1, fail on 2 (error).
tar_live() {
  tar --warning=no-file-changed -cf - "$@" || [ $? -eq 1 ]
}

case "${1:-}" in
postgres) docker exec "$PG" pg_dumpall -U "$DBU" ;;
mcp-postgres) docker exec "$MCPPG" sh -c 'pg_dumpall -U "${POSTGRES_USER:-postgres}"' ;;
mongo) docker exec "$MONGO" sh -c 'mongodump --quiet --archive --authenticationDatabase admin --username "$MONGO_INITDB_ROOT_USERNAME" --password "$MONGO_INITDB_ROOT_PASSWORD"' ;;
minio) tar_live -C "$(volume_dir minio_data)" . ;;
openbao) tar_live -C "$(volume_dir openbao_data)" . ;;
config) tar_live -C / --exclude="${DIR#/}/.build" --exclude="${DIR#/}/otel" --exclude="${DIR#/}/configurator" "${DIR#/}" etc/nginx ;;
*) echo "usage: digit-backup-export postgres|mcp-postgres|mongo|minio|openbao|config" >&2; exit 2 ;;
esac
