#!/usr/bin/env python3
"""Weekly check: which profiles, pages and events did someone change in the portal outside the sheets?

Put the CSV downloads of the profiles, pages and events tabs in non-staff-changes/sheets/ (one file per tab, the
tab name in the file name), then run from this folder:

    python3 non-staff-changes.py [YYYY-MM-DD]

The date is where the check starts; without it, the date of the previous run is used. The script pushes the
portal tasks, finds on the server what users, editors and admins saved since then (portal-tasks
non_staff_changes.rb), exports those rows read-only, and compares them with the sheet downloads.

Results land in non-staff-changes/results/<date>/: per tab, every sheet row with an id, sorted by id, with the
columns id, key, portal_changes, portal_changes_date and the tab's who-and-when columns (UPDATER_COLUMNS,
fresh from the portal for the checked rows), to paste into the sheet sorted by id the same way. A row without a new change keeps what the sheet already had. Rows the portal has and the sheet
does not are listed in <tab>_not_in_sheet.csv. The exports of the checked rows are kept as <tab>_export.csv.
"""
import csv
import datetime
import io
import re
import shlex
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
WORK = HERE / "non-staff-changes"
SHEETS = WORK / "sheets"
LAST_RUN = WORK / "last_run.txt"
REMOTE_DIR = "tmp/non_staff_changes"

TABS = {  # tab: column holding the key shown next to the id
    "profiles": "login",
    "pages": "urlname",
    "events": "title",
}
UPDATER_COLUMNS = {  # tab: the read-only columns on who and when, refreshed from the portal for the checked rows
    "profiles": ["last_updaters"],
    "pages": ["last_updated_by", "last_updated_date"],
    "events": ["last_updated"],
}
NOT_COMPARED = {
    "_request", "status", "changes_made", "error_message", "error_trace", "warning_messages",
    "update_links_report", "original_order", "result_order",
    "last_updaters", "last_updated_by", "last_updated_date", "last_updated", "last_updater",
    "portal_changes", "portal_changes_date",
}


def load_env():
    env = {}
    for line in (HERE / ".env").read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            name, value = line.split("=", 1)
            env[name.strip()] = value.strip().strip('"').strip("'")
    return env


ENV = load_env()


def remote(command, capture=False):
    """Run a command in the portal container; stream its output unless captured."""
    tty = [] if capture else ["-t"]
    inner = (f"c=$(docker ps --format '{{{{.Names}}}}' | grep {ENV['SERVER_CONTAINER_BASENAME']}) && "
             f"docker exec {' '.join(tty)} -w /rails $c {command}")
    args = ["ssh", *tty, "-p", ENV["SERVER_PORT"], ENV["SERVER_USER_AT_IP"], inner]
    if capture:
        return subprocess.run(args, check=True, capture_output=True, text=True).stdout
    subprocess.run(args, check=True)
    return None


def rails(script, *args):
    remote(f"bundle exec rails runner portal-tasks/{script} {' '.join(shlex.quote(a) for a in args)}")


def fetch(path):
    return remote(f"cat {shlex.quote(path)}", capture=True)


def fetch_newest_and_remove(pattern):
    path = remote(f"sh -c {shlex.quote(f'ls -t {pattern} | head -1')}", capture=True).strip()
    text = fetch(path)
    remote(f"rm {shlex.quote(path)}", capture=True)
    return text


def read_table(text):
    """(docs, rows) of a sheet download or report: the header is the first line with an id and a _request column,
    the docs row (column descriptions, only in sheet downloads) the line above it."""
    lines = list(csv.reader(io.StringIO(text)))
    for index, line in enumerate(lines):
        if "id" in line and "_request" in line:
            docs = dict(zip(line, lines[index - 1])) if index > 0 else {}
            return docs, [dict(zip(line, values)) for values in lines[index + 1:]]
    sys.exit("no header row with 'id' and '_request' found")


def read_rows(text):
    return read_table(text)[1]


def short(value, limit=100):
    value = " ".join((value or "").split())
    return value if len(value) <= limit else value[:limit] + "…"


def normalized(value):
    value = (value or "").replace("\r\n", "\n").strip()
    return value.lower() if value.lower() in ("true", "false") else value


def id_order(row):
    value = row["id"].strip()
    return (0, int(value), "") if value.isdigit() else (1, 0, value)


def write_csv(path, header, rows):
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(header)
        writer.writerows(rows)


def main():
    if len(sys.argv) > 1:
        since = datetime.date.fromisoformat(sys.argv[1]).isoformat()
    elif LAST_RUN.exists():
        since = LAST_RUN.read_text().strip()
    else:
        sys.exit("first run: give the start date, e.g. python3 non-staff-changes.py 2026-12-10")

    sheet_files = {}
    for tab in TABS:
        matches = [path for path in SHEETS.glob("*.csv") if tab in path.name.lower()]
        if len(matches) != 1:
            sys.exit(f"need exactly one CSV with '{tab}' in its name in {SHEETS}, found {len(matches)}")
        sheet_files[tab] = matches[0]

    # The exports write the same report names as the normal runs: never overwrite one that was not pulled yet.
    in_container = remote("sh -c 'ls portal-tasks-reports 2>/dev/null || true'", capture=True).split()
    unpulled = [name for name in in_container
                if name.endswith(("_profiles_tasks_report.csv", "_pages_tasks_report.csv", "_events_get_report.csv"))]
    if unpulled:
        sys.exit(f"reports not pulled yet in the container: {', '.join(unpulled)}. Run ./pull-reports.sh first.")

    print(f"=> Changes since {since}")
    subprocess.run(["./push-tasks.sh"], cwd=HERE, check=True)

    print("=> Finding non-staff changes")
    rails("non_staff_changes.rb", since)
    candidates = {}
    for row in csv.DictReader(io.StringIO(fetch(f"{REMOTE_DIR}/candidates.csv"))):
        candidates.setdefault(row["entity"], {})[row["id"]] = row

    exports = {}
    export_texts = {}  # the raw exports, kept in the results folder
    for tab in TABS:
        if not candidates.get(tab):
            exports[tab] = {}
            continue
        print(f"=> Exporting {len(candidates[tab])} {tab}")
        if tab == "events":
            rails("events.rb", "info", f"{REMOTE_DIR}/events_get.csv")
            text = fetch_newest_and_remove("portal-tasks-reports/*_events_get_report.csv")
        else:
            rails(f"export_{tab}.rb", f"{REMOTE_DIR}/{tab}_ids.txt")
            text = fetch_newest_and_remove(f"portal-tasks-reports/*_{tab}_tasks_report.csv")
        exports[tab] = {row["id"].strip(): row for row in read_rows(text)}
        export_texts[tab] = text

    today = datetime.date.today().isoformat()
    out_dir = WORK / "results" / today
    out_dir.mkdir(parents=True, exist_ok=True)
    print(f"=> Results in {out_dir}")
    for tab, text in export_texts.items():
        (out_dir / f"{tab}_export.csv").write_text(text, encoding="utf-8")

    for tab, key_column in TABS.items():
        docs, sheet_rows = read_table(sheet_files[tab].read_text(encoding="utf-8-sig"))
        sheet_rows = [row for row in sheet_rows if row["id"].strip()]
        # The sheet's docs row marks the columns the scripts never write: their changes are not content changes
        read_only = {column for column, doc in docs.items() if re.search(r"READ[- ]ONLY", doc)}
        sheet_ids = {row["id"].strip() for row in sheet_rows}
        found = candidates.get(tab, {})
        changed = 0
        result = []
        for row in sorted(sheet_rows, key=id_order):
            row_id = row["id"].strip()
            note, date = row.get("portal_changes", ""), row.get("portal_changes_date", "")
            portal = exports[tab].get(row_id)
            if row_id in found and portal:
                fields = [column for column in portal
                          if column in row and column not in NOT_COMPARED and column not in read_only
                          and not column.startswith("_") and normalized(portal[column]) != normalized(row[column])]
                if fields:
                    note = " ;;; ".join(f"{column}: {{{{ {short(row[column])} }}}} => {{{{ {short(portal[column])} }}}}"
                                        for column in fields)
                    date = today
                    changed += 1
            source = portal if row_id in found and portal else row
            updaters = [source.get(column, "") for column in UPDATER_COLUMNS[tab]]
            result.append([row_id, row.get(key_column, ""), note, date, *updaters])
        write_csv(out_dir / f"{tab}_portal_changes.csv",
                  ["id", key_column, "portal_changes", "portal_changes_date", *UPDATER_COLUMNS[tab]], result)

        missing = [[c["id"], c["key"], c["by"], c["date"]] for row_id, c in found.items() if row_id not in sheet_ids]
        if missing:
            write_csv(out_dir / f"{tab}_not_in_sheet.csv", ["id", key_column, "by", "date"], missing)
        print(f"   {tab}: {changed} rows changed, {len(missing)} not in the sheet")

    LAST_RUN.write_text(today + "\n")


if __name__ == "__main__":
    main()
