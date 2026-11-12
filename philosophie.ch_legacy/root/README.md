# Portal Server Backup

Automated daily backup of the philosophie.ch legacy portal to Infomaniak Swiss Backup via rclone.

## What gets backed up

- PostgreSQL database (full dump + data-only dump)
- Rails assets (storage, uploads, public/system, public/pictures)

## How it works

A single cron job (`run-backup.sh`) runs at midnight UTC and orchestrates:

1. **dump-assets-db.sh**: rsyncs Rails assets and dumps the database from the Docker container into a local backup directory. Exits non-zero if either dump fails.
2. **trigger-backup.sh**: uploads DB dumps to a dated remote directory (`db/YYYY-MM-DD/`), syncs assets to a separate remote directory (`assets/`), then prunes old snapshots according to the retention policy.
3. **run-backup.sh**: runs both scripts, logs the result to `rootcron.log`, and sends an email alert on failure. After a successful backup it runs `dump-dev-db.sh`, which alerts separately and never marks the backup as failed.

## Developer copy

`dump-dev-db.sh` gives developers who must not see credentials (interns, for example) a database they can load with `dip pull-data`. It restores the full dump in a throwaway container, removes credentials with `dev-db-scrub.sql`, and writes a data-only dump plus the Rails assets to a separate directory that only one group can read. Every user in the copy gets the same dev password; its hash lives in `.backup.env`, generated in the portal with `Devise::Encryptor.digest(Alchemy::User, "<password>")` in a Rails console.

## Manual snapshots

`snapshot.sh` takes an on-demand copy in the same format as the nightly dumps, for example before a risky bulk change, into its own timestamped (and optionally labelled) directory under `MANUAL_SNAPSHOT_DIR`. It never touches the nightly backup, uploads nothing and prunes nothing: delete old snapshots by hand. Everything is owned by the sysadmin user, so no root is needed to read, move or delete them. By default only the database is dumped; `--assets` adds the Rails assets, hardlinking files unchanged since the last nightly copy so they take no extra space. See `snapshot.sh --help` for usage.

## Retention policy

- 1 snapshot per day for the past 7 days
- 1 per week for the past 3 months
- 1 per month for the past 6 months
- Older snapshots are deleted automatically

## Configuration

All config lives in `/root/.backup.env` on the server. See `.backup.env.example` for the required variables.

rclone must be configured with the Swift backend in `/root/.config/rclone/rclone.conf`.

Email alerts are sent via exim4 configured as a smarthost relay through Infomaniak SMTP.

## Deployment

Edit the `SERVER` variable in `deploy.sh` to match your SSH config, then run:

```bash
bash deploy.sh
```
