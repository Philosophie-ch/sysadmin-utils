#!/usr/bin/env bash
set -e

# Must match an entry in ~/.ssh/config
SERVER="philo-000"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "Deploying backup scripts to ${SERVER}..."
rsync -avP \
    "${SCRIPT_DIR}/dump-assets-db.sh" \
    "${SCRIPT_DIR}/trigger-backup.sh" \
    "${SCRIPT_DIR}/run-backup.sh" \
    "${SCRIPT_DIR}/dump-dev-db.sh" \
    "${SCRIPT_DIR}/snapshot.sh" \
    "${SCRIPT_DIR}/dev-db-scrub.sql" \
    "${SCRIPT_DIR}/logrotate-backup" \
    "${SERVER}:/tmp/"

ssh -t "${SERVER}" "sudo cp /tmp/dump-assets-db.sh /tmp/trigger-backup.sh /tmp/run-backup.sh /tmp/dump-dev-db.sh /tmp/snapshot.sh /tmp/dev-db-scrub.sql /root/ && sudo chmod 700 /root/dump-assets-db.sh /root/trigger-backup.sh /root/run-backup.sh /root/dump-dev-db.sh /root/snapshot.sh && sudo chmod 600 /root/dev-db-scrub.sql && sudo chown root:root /root/dump-assets-db.sh /root/trigger-backup.sh /root/run-backup.sh /root/dump-dev-db.sh /root/snapshot.sh /root/dev-db-scrub.sql && sudo cp /tmp/logrotate-backup /etc/logrotate.d/backup && sudo chmod 644 /etc/logrotate.d/backup && sudo chown root:root /etc/logrotate.d/backup && rm /tmp/dump-assets-db.sh /tmp/trigger-backup.sh /tmp/run-backup.sh /tmp/dump-dev-db.sh /tmp/snapshot.sh /tmp/dev-db-scrub.sql /tmp/logrotate-backup"

echo "All scripts deployed to ${SERVER}:/root/"
