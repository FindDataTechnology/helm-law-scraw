#!/usr/bin/env bash
# 红绿仿真：验证 contracts 表缺 download_pdf_url 列时迁移逻辑幂等补列、保行。
#
# 为什么要有这条脚本（change scraw-contracts-schema-fix）：
#   真机 PVC 库当前不可达（宿主机 chengsi 离线、kube API timeout），无法在真实
#   scraw.db 上跑迁移。本脚本在本机 sqlite3 上复刻故障：
#     红：旧 schema（无该列）+ 521 行样本，写入含 download_pdf_url 的 INSERT，
#         必须真红，报 OperationalError: table contracts has no column named
#         download_pdf_url（原样）。
#     绿：跑 migrate-contracts-schema.py 后列出现、521 行一行不少、再写入成功；
#         二次运行幂等 exit 0；DB 不存在 / 表不存在时 exit 0 且不建表。
#
# 注意：这里的表结构与 521 行均为**合成样本**，不是真机库的 schema / 行数；
# 真机 `.schema contracts` 与实际行数在解除 BLOCKED 后另核。
#
# 只依赖本机 python3（sqlite3 模块）+ POSIX shell。可重复跑。
set -uo pipefail

CHART_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MIGRATE_PY="$CHART_DIR/scripts/migrate-contracts-schema.py"
PYTHON="${PYTHON:-python3}"

TB="$(mktemp -d -t contracts-schema-verify.XXXXXX)"
trap 'rm -rf "$TB"' EXIT

PASS=0
fail() { echo "FAIL: $*" >&2; exit 1; }

echo "=== scratch: $TB ==="
echo "=== migrate script: $MIGRATE_PY ==="

# ---------- 1. 构造旧 schema（缺列）+ 521 行样本 ----------
DB="$TB/scraw.db"
"$PYTHON" - "$DB" <<'PY'
import sqlite3, sys
db = sys.argv[1]
con = sqlite3.connect(db)
cur = con.cursor()
# 合成旧表：列名未知（真机不可读），仅取最小可复现结构用于红绿。
cur.execute("CREATE TABLE contracts (id INTEGER PRIMARY KEY, title TEXT, body TEXT)")
rows = [(i, "contract-%d" % i, "body-%d" % i) for i in range(521)]
cur.executemany("INSERT INTO contracts (id, title, body) VALUES (?,?,?)", rows)
con.commit()
print("setup: inserted %d rows (synthetic sample)" % cur.execute("SELECT COUNT(*) FROM contracts").fetchone()[0])
con.close()
PY

# ---------- 2. 红：含 download_pdf_url 的 INSERT 必须真红 ----------
echo
echo "=== RED: INSERT with download_pdf_url against old schema ==="
RED_OUT="$(mktemp)"
"$PYTHON" - "$DB" <<'PY' 2>"$RED_OUT"
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("INSERT INTO contracts (id, title, body, download_pdf_url) VALUES (?,?,?,?)",
            (999999, "red", "body", "https://example.com/x.pdf"))
con.commit()
PY
RED_RC=$?
echo "red exit code: $RED_RC"
echo "red stderr:"; sed 's/^/  /' "$RED_OUT"
[ "$RED_RC" -ne 0 ] || fail "expected INSERT to fail, but it succeeded"
grep -q "table contracts has no column named download_pdf_url" "$RED_OUT" \
  || fail "red error message does not match the live OperationalError text"
echo "RED OK: reproduced the exact OperationalError text"
PASS=1

# ---------- 3. 跑迁移 ----------
echo
echo "=== GREEN: run migration ==="
SQLITE_PATH="$DB" "$PYTHON" "$MIGRATE_PY" || fail "migration exited non-zero"

# ---------- 4. 校验：列在、行数仍 521、再写入成功 ----------
echo
echo "=== verify after migration ==="
"$PYTHON" - "$DB" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
cur = con.cursor()
cols = {r[1] for r in cur.execute("PRAGMA table_info(contracts)")}
assert "download_pdf_url" in cols, "column still missing after migration"
n = cur.execute("SELECT COUNT(*) FROM contracts").fetchone()[0]
assert n == 521, "row count drifted: %d != 521" % n
cur.execute("INSERT INTO contracts (id, title, body, download_pdf_url) VALUES (?,?,?,?)",
            (999999, "green", "body", "https://example.com/y.pdf"))
con.commit()
n2 = cur.execute("SELECT COUNT(*) FROM contracts").fetchone()[0]
assert n2 == 522, "post-insert count unexpected: %d" % n2
print("verify: column present, preserved 521 rows, post-migration INSERT ok -> %d rows" % n2)
con.close()
PY

# ---------- 5. 幂等：二次迁移 exit 0 且 no-op ----------
echo
echo "=== idempotent: re-run migration ==="
SECOND="$(mktemp)"
SQLITE_PATH="$DB" "$PYTHON" "$MIGRATE_PY" >"$SECOND" 2>&1 || fail "second migration exited non-zero"
cat "$SECOND" | sed 's/^/  /'
grep -q "already present; no-op" "$SECOND" || fail "second run was not a no-op"
echo "IDEMPOTENT OK: second run exit 0, no-op"

# ---------- 6. DB 不存在：exit 0 且不建表 ----------
echo
echo "=== absent DB: exit 0, no table created ==="
DB_ABSENT="$TB/nonexistent/scraw.db"
SQLITE_PATH="$DB_ABSENT" "$PYTHON" "$MIGRATE_PY" || fail "absent-DB migration exited non-zero"
[ ! -e "$DB_ABSENT" ] || fail "absent-DB path unexpectedly created a file"
echo "ABSENT-DB OK: exit 0, file not created"

# ---------- 7. 表不存在（DB 在）：exit 0 且不建表 ----------
echo
echo "=== absent table: exit 0, contracts not created ==="
DB_NOTABLE="$TB/notable.db"
"$PYTHON" -c "import sqlite3; sqlite3.connect('$DB_NOTABLE').close()"
SQLITE_PATH="$DB_NOTABLE" "$PYTHON" "$MIGRATE_PY" || fail "absent-table migration exited non-zero"
"$PYTHON" - "$DB_NOTABLE" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
t = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
assert "contracts" not in t, "contracts table was created by migration"
print("ABSENT-TABLE OK: exit 0, contracts not created")
con.close()
PY

echo
echo "ALL CHECKS PASSED"
