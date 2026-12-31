#!/usr/bin/env python3
"""Weekly check: which profiles, pages and events did someone change in the portal outside the sheets?

The sheet tabs (SHEET_TABS; a missing one is skipped) are read with the Sheets API when GOOGLE_KEY and
SHEET_ID_FILE exist (a service account the spreadsheet is shared with as Viewer). Without them, put the CSV
downloads of the tabs in non-staff-changes/sheets/ as Google names them ("portal data - <tab>.csv"). Run from
this folder with the sysadmin-utils .venv python (it has google-auth):

    ../../.venv/bin/python non-staff-changes.py [YYYY-MM-DD]

The date is where the check starts; without it, the date of the previous run is used. The script pushes the
portal tasks, finds on the server what users, editors and admins saved since then (portal-tasks
non_staff_changes.rb), exports those rows read-only, and compares them with the sheet downloads.

Results land in non-staff-changes/results/<date>/: per tab, every sheet row with an id, sorted by id, with the
columns id, key, portal_changes, portal_changes_date and the tab's who-and-when columns (UPDATER_COLUMNS,
fresh from the portal for the checked rows), to paste into the sheet sorted by id the same way. A row without a
new change keeps what the sheet already had. Rows are matched by id, whichever tab they sit in. Rows the portal
has and no downloaded tab of their entity does are listed in <entity>_not_in_sheet.csv. The exports of the
checked rows are kept as <entity>_export.csv.
"""
import csv
import datetime
import difflib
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
GOOGLE_KEY = WORK / "google-key.json"  # key of the service account the sheet is shared with as Viewer
SHEET_ID_FILE = WORK / "sheet_id.txt"  # id of the portal data spreadsheet (from its URL)
REMOTE_DIR = "tmp/non_staff_changes"

SHEET_TABS = {  # sheet tab title: the entity its rows are (which tab a row sits in is the staff's choice)
    "profiles": "profiles",
    "biblio profiles": "profiles",
    "pages": "pages",
    "presentation pages": "pages",
    "events": "events",
}
KEY_COLUMNS = {  # entity: column holding the key shown next to the id
    "profiles": "login",
    "pages": "urlname",
    "events": "title",
}
UPDATER_COLUMNS = {  # entity: the read-only columns on who and when, refreshed from the portal for the checked rows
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


def read_table(text_or_lines):
    """(docs, rows) of a sheet tab or report: the header is the first line with an id and a _request column, the
    docs row (column descriptions, only in sheet tabs) the line above it. Takes CSV text or a list of rows."""
    lines = list(csv.reader(io.StringIO(text_or_lines))) if isinstance(text_or_lines, str) else text_or_lines
    for index, line in enumerate(lines):
        if "id" in line and "_request" in line:
            pad = lambda values: list(values) + [""] * (len(line) - len(values))  # the API trims empty cells
            docs = dict(zip(line, pad(lines[index - 1]))) if index > 0 else {}
            return docs, [dict(zip(line, pad(values))) for values in lines[index + 1:]]
    sys.exit("no header row with 'id' and '_request' found")


def read_tabs_from_api():
    """{tab: rows} of the sheet tabs that exist, read with the read-only service account (GOOGLE_KEY, SHEET_ID_FILE)."""
    try:
        from google.auth.transport.requests import AuthorizedSession
        from google.oauth2 import service_account
    except ImportError:
        sys.exit("google-auth is missing: run this with the sysadmin-utils .venv python")

    sheet_id = SHEET_ID_FILE.read_text().strip()
    credentials = service_account.Credentials.from_service_account_file(
        str(GOOGLE_KEY), scopes=["https://www.googleapis.com/auth/spreadsheets.readonly"])
    session = AuthorizedSession(credentials)
    base = f"https://sheets.googleapis.com/v4/spreadsheets/{sheet_id}"

    response = session.get(base, params={"fields": "sheets.properties.title"})
    response.raise_for_status()
    titles = {sheet["properties"]["title"] for sheet in response.json()["sheets"]}
    tabs = [tab for tab in SHEET_TABS if tab in titles]
    if not tabs:
        return {}

    response = session.get(f"{base}/values:batchGet", params={"ranges": [f"'{tab}'" for tab in tabs]})
    response.raise_for_status()
    return {tab: block.get("values", []) for tab, block in zip(tabs, response.json()["valueRanges"])}


def read_rows(text):
    return read_table(text)[1]


def one_line(value):
    return " ".join((value or "").split())


def normalized(value):
    """What counts as a change: whitespace and the casing of booleans do not."""
    value = one_line(value)
    return value.lower() if value.lower() in ("true", "false") else value


TOKEN = re.compile(r"\w+|\s+|[^\w\s]")  # words like `git diff --word-diff-regex='\w+'`, every other character alone
CELL_LIMIT = 45000  # a Google Sheets cell holds 50000 characters


def word_diff(old, new, context=12):
    """Word diff of two values: [[--removed--]][[++added++]], with `context` tokens kept around each change and the
    unchanged stretches between changes collapsed to '…'."""
    a, b = TOKEN.findall(one_line(old)), TOKEN.findall(one_line(new))
    opcodes = difflib.SequenceMatcher(None, a, b, autojunk=False).get_opcodes()
    parts = []
    for index, (tag, i1, i2, j1, j2) in enumerate(opcodes):
        if tag == "equal":
            chunk = a[i1:i2]
            first, last = index == 0, index == len(opcodes) - 1
            keep = (0 if first else context) + (0 if last else context)
            if len(chunk) > keep and len(chunk) > context:
                head = "" if first else "".join(chunk[:context])
                tail = "" if last else "".join(chunk[-context:])
                parts.append(f"{head}…{tail}")
            else:
                parts.append("".join(chunk))
            continue
        if i2 > i1:
            parts.append(f"[[--{''.join(a[i1:i2])}--]]")
        if j2 > j1:
            parts.append(f"[[++{''.join(b[j1:j2])}++]]")
    return "".join(parts)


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

    # The tabs come from the Sheets API when the service account is set up, else from the CSV downloads.
    # A missing tab is skipped.
    sheet_tabs = {}  # tab: CSV text or list of rows
    if GOOGLE_KEY.exists() and SHEET_ID_FILE.exists():
        print("=> Reading the sheet (Sheets API, read-only)")
        sheet_tabs = read_tabs_from_api()
        source = "read"
    else:
        # Tab name from the download's file name: "portal data - biblio profiles(2).csv" -> biblio profiles;
        # of several downloads of one tab, the newest counts.
        print(f"=> Reading the CSV downloads in {SHEETS}")
        for path in sorted(SHEETS.glob("*.csv"), key=lambda p: p.stat().st_mtime):
            tab = re.sub(r"\(\d+\)$", "", re.sub(r"^portal data - ", "", path.stem)).strip().lower()
            if tab in SHEET_TABS:
                sheet_tabs[tab] = path.read_text(encoding="utf-8-sig")
        source = "downloaded"
    for tab in SHEET_TABS:
        print(f"   {tab}: {source if tab in sheet_tabs else 'missing, skipped'}")
    entities = {SHEET_TABS[tab] for tab in sheet_tabs}
    if not entities:
        sys.exit("no sheet tabs to compare")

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

    exports = {entity: {} for entity in KEY_COLUMNS}
    export_texts = {}  # the raw exports, kept in the results folder
    for entity in KEY_COLUMNS:
        if entity not in entities or not candidates.get(entity):
            continue
        print(f"=> Exporting {len(candidates[entity])} {entity}")
        if entity == "events":
            rails("events.rb", "info", f"{REMOTE_DIR}/events_get.csv")
            text = fetch_newest_and_remove("portal-tasks-reports/*_events_get_report.csv")
        else:
            rails(f"export_{entity}.rb", f"{REMOTE_DIR}/{entity}_ids.txt")
            text = fetch_newest_and_remove(f"portal-tasks-reports/*_{entity}_tasks_report.csv")
        exports[entity] = {row["id"].strip(): row for row in read_rows(text)}
        export_texts[entity] = text

    today = datetime.date.today().isoformat()
    out_dir = WORK / "results" / today
    out_dir.mkdir(parents=True, exist_ok=True)
    print(f"=> Results in {out_dir}")
    for entity, text in export_texts.items():
        (out_dir / f"{entity}_export.csv").write_text(text, encoding="utf-8")

    in_sheets = {entity: set() for entity in KEY_COLUMNS}  # ids found in any downloaded tab of the entity
    for tab, content in sheet_tabs.items():
        entity = SHEET_TABS[tab]
        key_column = KEY_COLUMNS[entity]
        docs, sheet_rows = read_table(content)
        sheet_rows = [row for row in sheet_rows if row["id"].strip()]
        # The sheet's docs row marks the columns the scripts never write: their changes are not content changes
        read_only = {column for column, doc in docs.items() if re.search(r"READ[- ]ONLY", doc)}
        in_sheets[entity] |= {row["id"].strip() for row in sheet_rows}
        found = candidates.get(entity, {})
        changed = 0
        result = []
        for row in sorted(sheet_rows, key=id_order):
            row_id = row["id"].strip()
            note, date = row.get("portal_changes", ""), row.get("portal_changes_date", "")
            portal = exports[entity].get(row_id)
            if row_id in found and portal:
                fields = [column for column in portal
                          if column in row and column not in NOT_COMPARED and column not in read_only
                          and not column.startswith("_") and normalized(portal[column]) != normalized(row[column])]
                if fields:
                    note = " ;;; ".join(f"{column}: {word_diff(row[column], portal[column])}" for column in fields)
                    if len(note) > CELL_LIMIT:
                        note = note[:CELL_LIMIT] + "…"
                    date = today
                    changed += 1
            source = portal if row_id in found and portal else row
            updaters = [source.get(column, "") for column in UPDATER_COLUMNS[entity]]
            result.append([row_id, row.get(key_column, ""), note, date, *updaters])
        write_csv(out_dir / f"{tab.replace(' ', '_')}_portal_changes.csv",
                  ["id", key_column, "portal_changes", "portal_changes_date", *UPDATER_COLUMNS[entity]], result)
        print(f"   {tab}: {changed} rows changed")

    for entity in sorted(entities):
        missing = [[c["id"], c["key"], c["by"], c["date"]]
                   for row_id, c in candidates.get(entity, {}).items() if row_id not in in_sheets[entity]]
        if missing:
            write_csv(out_dir / f"{entity}_not_in_sheet.csv", ["id", KEY_COLUMNS[entity], "by", "date"], missing)
        print(f"   {entity}: {len(missing)} not in any downloaded tab")

    LAST_RUN.write_text(today + "\n")


if __name__ == "__main__":
    main()
