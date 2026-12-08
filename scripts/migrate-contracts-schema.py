#!/usr/bin/env python3
"""Idempotent schema migration for the persisted `contracts` SQLite table.

Why this exists (change `scraw-contracts-schema-fix`):
  The running `scraw-law-contracts` image (`sha-b9a72ee`) writes a
  `download_pdf_url` column, but the persisted PVC `scraw.db` was created by an
  older image without it. Every crawl then logs
  `sqlite3.OperationalError: table contracts has no column named download_pdf_url`.

Behaviour (safe to run every Job, exit 0 in all non-fatal paths):
  * DB file absent            -> no-op exit 0 (first runner run creates the table).
  * `contracts` table absent  -> no-op exit 0 (first runner run creates it).
  * column already present      -> no-op exit 0 (idempotent).
  * table present, column absent-> `ALTER TABLE contracts ADD COLUMN download_pdf_url TEXT`
                                   and print before/after `PRAGMA table_info`.

NOTE: This file is the local, testable source of truth. The CronJob
`initContainer` in `templates/scraw-law-contracts-cronjob.yaml` embeds an
identical copy inline (the runner image cannot carry this file without a
rebuild). Keep the two in lockstep.

Limitations (not verifiable from this host; see design.md):
  * `python3` on PATH inside the real image is assumed, not confirmed on-image.
  * Only `download_pdf_url` is handled here; other drifted columns (if any)
    cannot be enumerated without reading the live PVC DB, which is unreachable.
"""

import os
import sqlite3
import sys

COLUMN = "download_pdf_url"
TABLE = "contracts"


def log(msg):
    print("[schema-migrate] " + msg, flush=True)


def main():
    db = os.environ.get("SQLITE_PATH", "data/scraw.db")
    # The initContainer mounts the PVC `data` subPath at /app/data; a relative
    # SQLITE_PATH mirrors the runner's working directory (/app).
    if not os.path.isabs(db):
        db = os.path.join("/app", db)

    if not os.path.exists(db):
        log("DB not found at %s; first runner run will create it. exit 0" % db)
        sys.exit(0)

    con = sqlite3.connect(db)
    cur = con.cursor()
    tables = {r[0] for r in cur.execute(
        "SELECT name FROM sqlite_master WHERE type='table'")}
    if TABLE not in tables:
        log("%s table absent in %s; first runner run will create it. exit 0"
            % (TABLE, db))
        con.close()
        sys.exit(0)

    before = cur.execute("PRAGMA table_info(%s)" % TABLE).fetchall()
    cols = {r[1] for r in before}
    log("BEFORE PRAGMA table_info(%s): %s" % (TABLE, before))

    if COLUMN in cols:
        log("column %s already present; no-op. exit 0" % COLUMN)
        con.close()
        sys.exit(0)

    cur.execute("ALTER TABLE %s ADD COLUMN %s TEXT" % (TABLE, COLUMN))
    con.commit()
    after = cur.execute("PRAGMA table_info(%s)" % TABLE).fetchall()
    log("AFTER  PRAGMA table_info(%s): %s" % (TABLE, after))
    con.close()
    log("migration applied: added column %s" % COLUMN)


if __name__ == "__main__":
    main()
