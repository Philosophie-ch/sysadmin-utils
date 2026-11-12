#!/usr/bin/env bash

function usage() {
cat <<EOF

Usage: $0 [--assets] [LABEL]

Takes an on-demand snapshot of the philosophie.ch_legacy portal, in the same
format as the nightly backup (dump-assets-db.sh), into its own timestamped
directory under MANUAL_SNAPSHOT_DIR. The nightly backup directory is never
written to, and nothing is uploaded or pruned: snapshots stay on the server
until deleted by hand. Needs to be executed as root.

The snapshot is written to a hidden ".partial" directory first and only gets
its final name when every step succeeded. Everything is owned by
SYSADMIN_USERNAME, so snapshots can be moved or deleted without root.

Arguments:
  LABEL           Optional, appended to the directory name
                  (letters, digits, dot, underscore and hyphen only)

Options:
  --assets        Also copy the Rails assets. Files unchanged since the last
                  nightly backup are hardlinked to it, so they take no extra
                  space (only when both are on the same filesystem).
  -h, --help      Show this help message and exit

Setup:

Requires these variables in ${HOME}/.backup.env, besides those of dump-assets-db.sh:
  - MANUAL_SNAPSHOT_DIR: directory the snapshots are written to

EOF
}

with_assets=0
label=""

while [ $# -gt 0 ]; do
    case "${1}" in
        "-h" | "--help")
            usage
            exit 0
            ;;
        "--assets")
            with_assets=1
            ;;
        -*)
            echo "Unknown option '${1}'."
            usage
            exit 1
            ;;
        *)
            if [ -n "${label}" ]; then
                echo "Only one label is allowed."
                exit 1
            fi
            label="${1}"
            ;;
    esac
    shift
done

if [ -n "${label}" ] && [[ ! "${label}" =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Invalid label '${label}': use only letters, digits, dot, underscore and hyphen."
    exit 1
fi

set -euo pipefail

source "${HOME}/.backup.env"

req_env_vars=( "MANUAL_SNAPSHOT_DIR" "SYSADMIN_USERNAME" "LOCAL_BACKUP_DIR" "RAILS_ASSETS_TO_BACKUP_DIR" "DB_CONTAINER_NAME" "DB_DUMP_NAME" "DB_DATA_DUMP_NAME" )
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

name="$(date +"%Y-%m-%d_%H%M%S")${label:+_${label}}"
final_dir="${MANUAL_SNAPSHOT_DIR}/${name}"
work_dir="${MANUAL_SNAPSHOT_DIR}/.${name}.partial"

function cleanup() {
    if [ -d "${work_dir}" ]; then
        echo "Snapshot failed, removing ${work_dir}."
        rm -rf "${work_dir}"
    fi
}
trap cleanup EXIT

mkdir -p "${MANUAL_SNAPSHOT_DIR}"
chown "${SYSADMIN_USERNAME}:${SYSADMIN_USERNAME}" "${MANUAL_SNAPSHOT_DIR}"
chmod 700 "${MANUAL_SNAPSHOT_DIR}"
mkdir "${work_dir}"

# Same pg_dump options as dump-assets-db.sh, streamed out of the container so
# the nightly dump directory is never touched.
pg_url='postgresql://${POSTGRES_USER}:${POSTGRES_PASSWORD}@127.0.0.1/${POSTGRES_DB}'

echo "Dumping database..."
docker exec "${DB_CONTAINER_NAME}" /bin/bash -c \
    "pg_dump \"${pg_url}\" --column-inserts --no-owner --no-privileges" \
    > "${work_dir}/${DB_DUMP_NAME}"
echo "Full dump done."

docker exec "${DB_CONTAINER_NAME}" /bin/bash -c \
    "pg_dump \"${pg_url}\" --column-inserts --data-only --no-owner --no-privileges" \
    > "${work_dir}/${DB_DATA_DUMP_NAME}"
echo "Data-only dump done."

if [ "${with_assets}" -eq 1 ]; then
    echo "Copying Rails assets..."
    # Hardlinks only work within one filesystem; otherwise copy everything.
    link_dest=1
    if [ ! -d "${LOCAL_BACKUP_DIR}" ] \
        || [ "$(stat -c %d "${LOCAL_BACKUP_DIR}")" != "$(stat -c %d "${MANUAL_SNAPSHOT_DIR}")" ]; then
        echo "Nightly backup not on the same filesystem: copying all assets."
        link_dest=0
    fi

    # Owner, group and permissions are not preserved, so that unchanged files
    # match the nightly copy (owned by SYSADMIN_USERNAME) and get hardlinked.
    rsync_opts=( -rtLK --no-perms --no-owner --no-group )

    function copy_assets() {
        local src="$1" dest="$2" nightly="$3"
        mkdir -p "${dest}"
        if [ "${link_dest}" -eq 1 ]; then
            rsync "${rsync_opts[@]}" --link-dest="${nightly}" "${src}" "${dest}/"
        else
            rsync "${rsync_opts[@]}" "${src}" "${dest}/"
        fi
    }

    # The nightly copy keeps public/system and public/pictures one level deeper
    # (public/system/system, public/pictures/pictures), hence the link targets.
    copy_assets "${RAILS_ASSETS_TO_BACKUP_DIR}/storage" "${work_dir}" "${LOCAL_BACKUP_DIR}"
    copy_assets "${RAILS_ASSETS_TO_BACKUP_DIR}/uploads" "${work_dir}" "${LOCAL_BACKUP_DIR}"
    copy_assets "${RAILS_ASSETS_TO_BACKUP_DIR}/public/system" "${work_dir}/public" "${LOCAL_BACKUP_DIR}/public/system"
    copy_assets "${RAILS_ASSETS_TO_BACKUP_DIR}/public/pictures" "${work_dir}/public" "${LOCAL_BACKUP_DIR}/public/pictures"
    echo "Rails assets done."
fi

echo "Setting permissions..."
# Same modes as dump-assets-db.sh, so hardlinked files shared with the nightly
# copy keep the modes they already have.
chown -R "${SYSADMIN_USERNAME}:${SYSADMIN_USERNAME}" "${work_dir}"
chmod -R 740 "${work_dir}"
chmod 700 "${work_dir}"

mv "${work_dir}" "${final_dir}"

echo "Snapshot done: ${final_dir} ($(du -sh "${final_dir}" | cut -f1))"
