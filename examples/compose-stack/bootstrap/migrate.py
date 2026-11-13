"""Apply pending SQL migrations once.

The service command runs this script and then the dev server, like
``migrate && runserver``, and the dev server runs it again whenever Compose
Watch syncs a ``.sql`` file. Only what ``schema_migrations`` does not already
record is applied. Each migration and its record commit in one transaction
under a session advisory lock.

Files must be named ``NNNN_lowercase_name.sql``; anything else is reported and
skipped. Service DNS can still be converging when the container starts, so the
first connection is retried for up to a minute.
"""

import json
import os
import re
import sys
import time

from stackdb import PostgresError, connect_postgres

MIGRATIONS = os.path.join(os.environ.get("APP_ROOT", "/tmp/app"), "migrations")
NAME = re.compile(r"^([0-9]{4}_[a-z0-9_]+)\.sql$")
LOCK_KEY = 727001
CONNECT_SECONDS = 60


def available():
    found = []
    for entry in sorted(os.listdir(MIGRATIONS)):
        match = NAME.match(entry)
        if match is None:
            print(json.dumps({"skipped": entry}), flush=True)
            continue
        found.append((match.group(1), os.path.join(MIGRATIONS, entry)))
    return found


def connect():
    deadline = time.monotonic() + CONNECT_SECONDS
    while True:
        try:
            return connect_postgres()
        except (OSError, PostgresError):
            if time.monotonic() >= deadline:
                raise
            time.sleep(1)


def main():
    with connect() as db:
        db.execute("SELECT pg_advisory_lock($1)", [LOCK_KEY])
        db.script(
            "CREATE TABLE IF NOT EXISTS schema_migrations ("
            "version text PRIMARY KEY, applied_at timestamptz NOT NULL DEFAULT clock_timestamp())"
        )
        applied = {row[0] for row in db.execute("SELECT version FROM schema_migrations")}
        for version, path in available():
            if version in applied:
                continue
            with open(path, encoding="utf-8") as handle:
                sql = handle.read()
            db.script("BEGIN")
            try:
                db.script(sql)
                db.execute("INSERT INTO schema_migrations (version) VALUES ($1)", [version])
                db.script("COMMIT")
            except BaseException:
                try:
                    db.script("ROLLBACK")
                except (OSError, PostgresError):
                    pass
                raise
            print(json.dumps({"migrated": version}), flush=True)
        db.execute("SELECT pg_advisory_unlock($1)", [LOCK_KEY])


if __name__ == "__main__":
    try:
        main()
    except (OSError, PostgresError) as error:
        print(json.dumps({"migrationError": type(error).__name__, "detail": str(error)}), file=sys.stderr, flush=True)
        sys.exit(1)
