#!/usr/bin/env bash

function usage() {
cat <<EOF

Usage: $0 [OPTION]

Builds a developer copy of the portal database without credentials, for people
who clone the portal with "dip pull-data" but must not get the real backup.
Loads the full dump written by dump-assets-db.sh into a throwaway Postgres
container (no network, same image as production), runs dev-db-scrub.sql, and
writes a data-only dump plus the Rails asset folders into DEV_DUMP_DIR,
readable by DEV_DUMP_GROUP. Production is never touched. Needs to be executed
as root, after dump-assets-db.sh.

Setup:

Requires these variables in ${HOME}/.backup.env, besides those of dump-assets-db.sh:
  - DEV_DUMP_DIR: directory the developer copy is written to
  - DEV_DUMP_GROUP: existing group allowed to read DEV_DUMP_DIR
  - DEV_DUMP_PASSWORD_HASH: Devise bcrypt hash of the password every user gets
    in the copy (single-quoted, it contains dollar signs)

Options:
  -h, --help      Show this help message and exit

EOF
}

case "${1}" in
    "-h" | "--help")
        usage
        exit 0
        ;;
esac

set -euo pipefail

source "${HOME}/.backup.env"

req_env_vars=( "LOCAL_BACKUP_DIR" "DB_CONTAINER_NAME" "DB_DUMP_NAME" "DB_DATA_DUMP_NAME" "DEV_DUMP_DIR" "DEV_DUMP_GROUP" "DEV_DUMP_PASSWORD_HASH" )
error_msg=
for var in "${req_env_vars[@]}"; do
    if [ -z "${!var:-}" ]; then
        error_msg="${error_msg}Environment variable '${var}' is not set.\n"
    fi
done
if [ -n "${error_msg}" ]; then
    echo -e "${error_msg}"
    echo "Please set the required environment variables in '${HOME}/.backup.env'."
    exit 1
fi

if [[ "${DEV_DUMP_PASSWORD_HASH}" != \$2* ]]; then
    echo "DEV_DUMP_PASSWORD_HASH is not a bcrypt hash."
    exit 1
fi

if ! getent group "${DEV_DUMP_GROUP}" > /dev/null; then
    echo "Group '${DEV_DUMP_GROUP}' does not exist."
    exit 1
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
scrub_sql="${script_dir}/dev-db-scrub.sql"
full_dump="${LOCAL_BACKUP_DIR}/${DB_DUMP_NAME}"
image="$(docker inspect --format '{{.Config.Image}}' "${DB_CONTAINER_NAME}")"
container="dev-dump-scrub-$$"

function cleanup() {
    docker rm -f -v "${container}" > /dev/null 2>&1 || true
}
trap cleanup EXIT

echo "Starting throwaway container ${container} from ${image}..."
# Durability is off: the container is discarded, and the dump has one INSERT per row.
docker run -d --name "${container}" --network none \
    -e POSTGRES_HOST_AUTH_METHOD=trust "${image}" \
    -c fsync=off -c synchronous_commit=off -c full_page_writes=off > /dev/null

# The entrypoint runs a temporary server during init; wait for the real one.
for _ in $(seq 1 120); do
    if docker logs "${container}" 2>&1 | grep -q "init process complete" \
        && docker exec "${container}" pg_isready -U postgres -q; then
        break
    fi
    sleep 1
done
docker exec "${container}" pg_isready -U postgres -q

echo "Loading ${full_dump}..."
docker exec -i "${container}" psql -q -1 -v ON_ERROR_STOP=1 -U postgres -d postgres \
    < "${full_dump}" > /dev/null

echo "Removing credentials..."
docker exec -i "${container}" psql -q -v ON_ERROR_STOP=1 -U postgres -d postgres \
    -v pw_hash="${DEV_DUMP_PASSWORD_HASH}" < "${scrub_sql}"

echo "Writing developer dump..."
mkdir -p "${DEV_DUMP_DIR}"
tmp_dump="${DEV_DUMP_DIR}/.${DB_DATA_DUMP_NAME}.tmp"
docker exec "${container}" pg_dump -U postgres -d postgres \
    --column-inserts --data-only --no-owner --no-privileges > "${tmp_dump}"
mv "${tmp_dump}" "${DEV_DUMP_DIR}/${DB_DATA_DUMP_NAME}"

echo "Copying Rails assets..."
# -L: rrsync refuses symlink options in a restricted directory, so none may exist there.
rsync -aL --delete "${LOCAL_BACKUP_DIR}/storage" "${LOCAL_BACKUP_DIR}/uploads" "${DEV_DUMP_DIR}/"
mkdir -p "${DEV_DUMP_DIR}/public"
rsync -aL --delete "${LOCAL_BACKUP_DIR}/public/system" "${DEV_DUMP_DIR}/public/"

echo "Setting permissions..."
chgrp -R "${DEV_DUMP_GROUP}" "${DEV_DUMP_DIR}"
chmod -R u=rwX,g=rX,o= "${DEV_DUMP_DIR}"

echo "Developer dump done."
