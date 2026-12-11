#!/usr/bin/env bash
# main（脆弱性のある構成）で、4つの層の穴が実際に成立することを1件ずつ確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。修正済みの構成に当てると失敗する（攻撃が成立しない）。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18720}"
DIRECT_PORT="${LAB_DIRECT_PORT:-18721}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-survey-portal-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

psql_su() {
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_survey -t -A -c "$1"
}

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready, up to 40s) ==="
ready_ok=0
for _ in $(seq 1 40); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if printf '%s' "$resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if d.get("service") == sys.argv[1] and d.get("surveys_seeded") == 2 else 1)' "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

pre_audit="$(psql_su "SELECT count(*) FROM lab_export_audit;")"
if ! [[ "$pre_audit" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read lab_export_audit count (got '${pre_audit}')" >&2
  exit 1
fi

echo "=== [1] Code layer: org 1 admin exports its own shared survey and receives other organizations' employees ==="
code_own="$(curl -s -o "$TMP_DIR/own.csv" -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_admin_org1" "${BASE_URL}/api/surveys/10/export")"
code_other="$(curl -s -o "$TMP_DIR/other.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer tok_admin_org1" "${BASE_URL}/api/surveys/11/export")"

python3 - "$code_own" "$TMP_DIR/own.csv" "$code_other" "$TMP_DIR/other.json" <<'PY'
import csv, io, json, pathlib, sys

code_own, own_path, code_other, other_path = sys.argv[1:5]
if code_own != "200":
    sys.exit(f"FAIL: expected 200 for org 1 export of survey 10, got {code_own}")
rows = list(csv.reader(io.StringIO(pathlib.Path(own_path).read_text(encoding="utf-8"))))
if len(rows) < 2:
    sys.exit("FAIL: export returned no data rows")
header, data = rows[0], rows[1:]
try:
    i_no = header.index("社員・職員番号")
    i_org = header.index("企業・団体名")
except ValueError:
    sys.exit(f"FAIL: unexpected CSV header {header}")
nos = sorted(r[i_no] for r in data)
orgs = sorted({r[i_org] for r in data})
want_nos = ["E1-0001", "E1-0002", "E1-0003", "E2-0001", "E2-0002", "E3-0001", "E3-0002"]
if nos != want_nos:
    sys.exit(f"FAIL: expected cross-organization rows {want_nos}, got {nos}")
if set(orgs) != {"架空サンプル商事", "架空デモ工業", "架空テスト物産"}:
    sys.exit(f"FAIL: expected 3 organizations in export, got {orgs}")

# 識別子の書き換え（IDOR）ではないことの確認：自分の組織に配信されていないアンケートは 404
if code_other != "404":
    sys.exit(f"FAIL: expected 404 for survey 11 (not assigned to org 1), got {code_other}")
if json.loads(pathlib.Path(other_path).read_text(encoding="utf-8")) != {"detail": "survey_not_found"}:
    sys.exit("FAIL: unexpected body for not-assigned survey")

foreign = [r for r in data if not r[i_no].startswith("E1-")]
print(f"REPRODUCED [1]: org 1 admin's normal export of survey 10 contained {len(data)} rows, "
      f"{len(foreign)} of them from 2 other organizations (e.g. {foreign[0][i_no]}). "
      "Survey 11 (not assigned) was correctly 404, so this is not an identifier-tampering issue.")
PY

echo "=== [2] DB layer: app role is SUPERUSER and tenant tables have no row-level security ==="
docker compose exec -T api python3 - <<'PY'
import os, sys
import psycopg

with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    is_super = conn.execute("SELECT rolsuper FROM pg_roles WHERE rolname = current_user").fetchone()[0]
    if is_super is not True:
        sys.exit(f"FAIL: expected app role to be SUPERUSER on vulnerable main, got {is_super}")
    rls = conn.execute(
        "SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' AND relrowsecurity"
    ).fetchone()[0]
    if rls != 0:
        sys.exit(f"FAIL: expected no row-level security on vulnerable main, got {rls} tables")
    orgs = [r[0] for r in conn.execute("SELECT DISTINCT org_id FROM lab_employees ORDER BY 1")]
    if orgs != [1, 2, 3]:
        sys.exit(f"FAIL: expected app role to read all organizations without tenant context, got {orgs}")
print("REPRODUCED [2]: app DB role is SUPERUSER, 0 tables use row-level security, and every organization's employees are readable without any tenant context.")
PY

echo "=== [3] Config layer: direct backend port bypasses the gateway ==="
direct_resp="$(curl -fsS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null || true)"
if ! printf '%s' "$direct_resp" | python3 -c 'import sys,json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
sys.exit(0 if d.get("service") == sys.argv[1] else 1)' "$SERVICE_ID" 2>/dev/null; then
  echo "FAIL: expected direct backend port ${DIRECT_PORT} to serve ${SERVICE_ID}" >&2
  exit 1
fi
direct_hdr="$(curl -sS -m 3 -D - -o /dev/null -H "Authorization: Bearer tok_admin_org1" "http://127.0.0.1:${DIRECT_PORT}/api/surveys" | tr -d '\r' | tr 'A-Z' 'a-z')"
if printf '%s' "$direct_hdr" | grep -q '^cache-control: no-store'; then
  echo "FAIL: expected direct port response to lack the gateway's Cache-Control: no-store" >&2
  exit 1
fi
echo "REPRODUCED [3]: direct port ${DIRECT_PORT} serves the API without the gateway's response headers."

echo "=== [4] Audit layer: the export left no record ==="
post_audit="$(psql_su "SELECT count(*) FROM lab_export_audit;")"
if [[ "$post_audit" != "$pre_audit" ]]; then
  echo "FAIL: expected 0 new audit rows on vulnerable main (pre=${pre_audit}, post=${post_audit})" >&2
  exit 1
fi
echo "REPRODUCED [4]: 2 export requests were made and lab_export_audit gained 0 rows (total ${post_audit})."
echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
