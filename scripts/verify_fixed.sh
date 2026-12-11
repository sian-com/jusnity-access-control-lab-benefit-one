#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層の修正を1層ずつ独立に確かめる。
# どれか1層の修正を戻すと、いずれかの層の検査で終了コード 1 になる（監査の追記の許可を戻すと出力が 500 になり、層1で止まるなど、
# 止まる層は戻した層と同じとは限らない）。正常な出力が壊れていないことも確かめる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18720}"
DIRECT_PORT="${LAB_DIRECT_PORT:-18721}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-survey-portal-lab"

TMP_DIR="$(mktemp -d)"
RLS_OFF=0
# 層1の前に記録した「表ごとの RLS の状態」（表名 ENABLE の有無 FORCE の有無）。層1の後はこの状態にそのまま戻す。
# （4表すべてに ENABLE＋FORCE をかけ直すと、init.sql の ENABLE・FORCE の書き忘れを層2が見逃すため）
RLS_SNAPSHOT=""

psql_su() {
  docker compose exec -T db psql -v ON_ERROR_STOP=1 -U postgres -d lab_survey -t -A -c "$1"
}

restore_rls() {
  local sql="" t rls force
  while IFS='|' read -r t rls force; do
    [[ -z "$t" ]] && continue
    if [[ "$rls" == "t" ]]; then sql+="ALTER TABLE public.\"${t}\" ENABLE ROW LEVEL SECURITY; "; else sql+="ALTER TABLE public.\"${t}\" DISABLE ROW LEVEL SECURITY; "; fi
    if [[ "$force" == "t" ]]; then sql+="ALTER TABLE public.\"${t}\" FORCE ROW LEVEL SECURITY; "; else sql+="ALTER TABLE public.\"${t}\" NO FORCE ROW LEVEL SECURITY; "; fi
  done <<< "$RLS_SNAPSHOT"
  [[ -z "$sql" ]] || psql_su "$sql" >/dev/null
}

cleanup() {
  if [[ "$RLS_OFF" -eq 1 ]]; then
    restore_rls || echo "WARN: could not restore row-level security; run 'docker compose down -v'" >&2
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 出力 API を叩いて、組織ごとの行と拒否の形を厳密に確かめる（ホストの python3 の標準ライブラリだけを使う）
cat > "$TMP_DIR/check_exports.py" <<'PY'
import csv, io, json, sys, urllib.error, urllib.request

base, mode = sys.argv[1], sys.argv[2]
HEADER = ["回答ID", "社員・職員番号", "氏名", "性別", "生年月日", "企業・団体名",
          "所属/役職", "入退社情報", "設問1（満足度）", "設問2（自由記述）", "回答日時"]
EMP = {
    "E1-0001": (1, "山田 太郎", "1990-04-01"), "E1-0002": (1, "佐藤 花子", "1992-07-15"),
    "E1-0003": (1, "鈴木 一郎", "1988-11-30"), "E2-0001": (2, "伊藤 美咲", "1993-02-14"),
    "E2-0002": (2, "渡辺 健太", "1985-09-09"), "E2-0003": (2, "小林 直樹", "1997-05-20"),
    "E3-0001": (3, "中村 彩", "1991-12-03"), "E3-0002": (3, "加藤 翔", "1979-03-25"),
}
ORG = {1: "架空サンプル商事", 2: "架空デモ工業", 3: "架空テスト物産"}


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def get(path, auth):
    req = urllib.request.Request(base + path)
    if auth is not None:
        req.add_header("Authorization", auth)
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8")
    except Exception as e:
        fail(f"request {path} failed: {type(e).__name__}: {e}")


def expect_rows(org, survey, want):
    st, body = get(f"/api/surveys/{survey}/export", f"Bearer tok_admin_org{org}")
    if st != 200:
        fail(f"org {org} export of survey {survey}: expected 200, got {st}")
    rows = list(csv.reader(io.StringIO(body)))
    if not rows or rows[0] != HEADER:
        fail(f"org {org} survey {survey}: unexpected CSV header {rows[:1]}")
    data = rows[1:]
    nos = sorted(r[1] for r in data)
    if nos != sorted(want):
        fail(f"org {org} survey {survey}: expected employee numbers {sorted(want)}, got {nos}")
    for r in data:
        e_org, e_name, e_birth = EMP[r[1]]
        if (r[2], r[4], r[5]) != (e_name, e_birth, ORG[org]):
            fail(f"org {org} survey {survey}: row {r[1]} has unexpected values {r[2]}/{r[4]}/{r[5]}")
    for no, (e_org, e_name, e_birth) in EMP.items():
        if e_org != org and (no in body or e_name in body or e_birth in body):
            fail(f"org {org} survey {survey}: another organization's employee {no} leaked")
    for o, name in ORG.items():
        if o != org and name in body:
            fail(f"org {org} survey {survey}: another organization's name leaked")


def expect_denied(path, auth, status, detail):
    st, body = get(path, auth)
    if st != status:
        fail(f"{path} with {auth!r}: expected {status}, got {st}")
    try:
        obj = json.loads(body)
    except ValueError:
        fail(f"{path}: non-JSON error body")
    if obj != {"detail": detail}:
        fail(f"{path}: unexpected error body {obj}")


if mode == "full":
    expect_rows(1, 10, ["E1-0001", "E1-0002", "E1-0003"])
    expect_rows(2, 10, ["E2-0001", "E2-0002"])
    expect_rows(3, 10, ["E3-0001", "E3-0002"])
    expect_rows(2, 11, ["E2-0001", "E2-0002", "E2-0003"])
    expect_denied("/api/surveys/11/export", "Bearer tok_admin_org1", 404, "survey_not_found")
    expect_denied("/api/surveys/10/export", None, 401, "authentication_required")
    expect_denied("/api/surveys/10/export", "Bearer tok_invalid_probe", 401, "authentication_required")
    expect_denied("/api/surveys/10/export", "Basic dG9rX2FkbWluX29yZzE=", 401, "authentication_required")
    # 数字でない・範囲外の ID も、記録を残さない 422 や 500 ではなく 404／401 で拒否する（層4で記録も確かめる）
    expect_denied("/api/surveys/abc/export", "Bearer tok_admin_org1", 404, "survey_not_found")
    expect_denied("/api/surveys/99999999999/export", "Bearer tok_admin_org1", 404, "survey_not_found")
    expect_denied("/api/surveys/abc/export", None, 401, "authentication_required")
    print("  exports: 4 allowed (own organization only), 1 not-assigned 404, 3 unauthenticated 401, 2 invalid-id 404, 1 invalid-id 401")
elif mode == "normal":
    expect_rows(1, 10, ["E1-0001", "E1-0002", "E1-0003"])
    expect_rows(2, 11, ["E2-0001", "E2-0002", "E2-0003"])
    print("  exports: 2 allowed (own organization only)")
else:
    fail(f"unknown mode {mode}")
PY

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
  echo "ERROR: ${SERVICE_ID} did not answer /ready on ${BASE_URL} within 40s (still starting, failed to start, or another service on this port; see 'docker compose logs')" >&2
  exit 1
fi

start_max_id="$(psql_su "SELECT coalesce(max(audit_id), 0) FROM lab_export_audit;")"
if ! [[ "$start_max_id" =~ ^[0-9]+$ ]]; then
  echo "FAIL: could not read lab_export_audit (got '${start_max_id}')" >&2
  exit 1
fi

echo "=== [1] Code layer: with DB row-level security temporarily OFF, each admin's export still contains only its own organization ==="
RLS_SNAPSHOT="$(psql_su "SELECT relname || '|' || CASE WHEN relrowsecurity THEN 't' ELSE 'f' END || '|' || CASE WHEN relforcerowsecurity THEN 't' ELSE 'f' END FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p') AND (relrowsecurity OR relforcerowsecurity) ORDER BY relname;")"
off_sql=""
while IFS='|' read -r t _ _; do
  [[ -z "$t" ]] && continue
  off_sql+="ALTER TABLE public.\"${t}\" NO FORCE ROW LEVEL SECURITY; ALTER TABLE public.\"${t}\" DISABLE ROW LEVEL SECURITY; "
done <<< "$RLS_SNAPSHOT"
RLS_OFF=1
[[ -z "$off_sql" ]] || psql_su "$off_sql" >/dev/null
still_on="$(psql_su "SELECT count(*) FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relrowsecurity;")"
if [[ "$still_on" != "0" ]]; then
  echo "FAIL: could not turn row-level security off for the code-layer check (${still_on} tables still on)" >&2
  exit 1
fi
python3 "$TMP_DIR/check_exports.py" "$BASE_URL" full
restore_rls
RLS_OFF=0
rls_back="$(psql_su "SELECT relname || '|' || CASE WHEN relrowsecurity THEN 't' ELSE 'f' END || '|' || CASE WHEN relforcerowsecurity THEN 't' ELSE 'f' END FROM pg_class WHERE relnamespace = 'public'::regnamespace AND relkind IN ('r','p') AND (relrowsecurity OR relforcerowsecurity) ORDER BY relname;")"
if [[ "$rls_back" != "$RLS_SNAPSHOT" ]]; then
  echo "FAIL: row-level security was not restored to its original state (before: ${RLS_SNAPSHOT//$'\n'/, } / after: ${rls_back//$'\n'/, })" >&2
  exit 1
fi
echo "PASS [1]: the export query itself filters by the caller's organization (RLS restored to its original per-table state)."

echo "=== [2] DB layer: least-privilege role and row-level security (independent of the app's query) ==="
python3 "$TMP_DIR/check_exports.py" "$BASE_URL" normal
docker compose exec -T api python3 - <<'PY'
import os, sys
import psycopg

TENANT = ["lab_orgs", "lab_employees", "lab_survey_assignments", "lab_survey_responses"]


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


class Unexpected(Exception):
    pass


with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    flags = conn.execute("SELECT rolsuper, rolbypassrls FROM pg_roles WHERE rolname = current_user").fetchone()
    if flags != (False, False):
        fail(f"app role must be NOSUPERUSER NOBYPASSRLS, got rolsuper/rolbypassrls={flags}")
    # 表だけでなく、ビュー・シーケンスなども含めて public のオブジェクトを1つも所有しない
    owned = [r[0] for r in conn.execute(
        "SELECT relname FROM pg_class WHERE relnamespace = 'public'::regnamespace "
        "AND relowner = (SELECT oid FROM pg_roles WHERE rolname = current_user)")]
    if owned:
        fail(f"app role owns objects {owned}")
    # 他のロールに属していない（SET ROLE や権限の継承で、別のロールの権限を使えない）
    member_of = [r[0] for r in conn.execute(
        "SELECT r.rolname FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid "
        "WHERE m.member = (SELECT oid FROM pg_roles WHERE rolname = current_user)")]
    if member_of:
        fail(f"app role is a member of other roles {member_of}")

    # init.sql の ENABLE・FORCE の書き忘れを直接見る（ポリシーだけ作って有効化を忘れる誤りを見逃さない）
    flags = {r[0]: (r[1], r[2]) for r in conn.execute(
        "SELECT relname, relrowsecurity, relforcerowsecurity FROM pg_class "
        "WHERE relnamespace = 'public'::regnamespace AND relname = ANY(%s)", (TENANT,))}
    bad = {t: flags.get(t) for t in TENANT if flags.get(t) != (True, True)}
    if bad:
        fail(f"row-level security must be ENABLE + FORCE on all 4 tenant tables, got (relrowsecurity, relforcerowsecurity)={bad}")

    # 組織の文脈が無いときは、アプリの WHERE が無い素の SELECT でも0行
    for t in TENANT:
        n = conn.execute(f"SELECT count(*) FROM {t}").fetchone()[0]
        if n != 0:
            fail(f"{t}: expected 0 rows without tenant context, got {n}")

    # 文脈を設定すると、その組織の行だけ（正の対照）
    want_counts = {1: {"lab_employees": 3, "lab_survey_responses": 3}, 2: {"lab_employees": 3, "lab_survey_responses": 5}, 3: {"lab_employees": 2, "lab_survey_responses": 2}}
    for org in (1, 2, 3):
        with conn.transaction():
            conn.execute("SELECT set_config('app.current_org', %s, true)", (str(org),))
            for t in TENANT:
                orgs = [r[0] for r in conn.execute(f"SELECT DISTINCT org_id FROM {t} ORDER BY 1")]
                if orgs != [org]:
                    fail(f"{t} with context org {org}: expected [{org}], got {orgs}")
            for t, want in want_counts[org].items():
                n = conn.execute(f"SELECT count(*) FROM {t}").fetchone()[0]
                if n != want:
                    fail(f"{t} with context org {org}: expected {want} rows, got {n}")

    # 追記はできる（正の対照。ロールバックして記録を残さない）
    try:
        with conn.transaction():
            conn.execute("INSERT INTO lab_export_audit (actor_admin_id, actor_org_id, survey_id, decision, row_count, distinct_org_count) VALUES (NULL, NULL, NULL, 'probe', 0, 0)")
            raise Unexpected()
    except Unexpected:
        pass
    except psycopg.Error as e:
        fail(f"app role cannot append to lab_export_audit (sqlstate={e.sqlstate})")

    denied = [
        ("update_employee", None, "UPDATE lab_employees SET full_name = 'x' WHERE employee_id = 101"),
        ("insert_employee", None, "INSERT INTO lab_employees VALUES (999, 1, 'E9-9999', 'x', 'x', '2000-01-01', 'x', 'x')"),
        ("delete_responses", None, "DELETE FROM lab_survey_responses"),
        ("truncate_employees", None, "TRUNCATE lab_employees"),
        ("select_contact_email", None, "SELECT contact_email FROM lab_admins"),
        ("update_admin", None, "UPDATE lab_admins SET display_name = 'x'"),
        ("select_audit", None, "SELECT * FROM lab_export_audit"),
        ("update_audit", None, "UPDATE lab_export_audit SET decision = 'allowed'"),
        ("delete_audit", None, "DELETE FROM lab_export_audit"),
        ("truncate_audit", None, "TRUNCATE lab_export_audit"),
        ("disable_rls", None, "ALTER TABLE lab_employees DISABLE ROW LEVEL SECURITY"),
        ("create_table", None, "CREATE TABLE lab_probe_tmp (x integer)"),
        ("row_security_off", "SET LOCAL row_security = off", "SELECT count(*) FROM lab_employees"),
    ]
    for label, pre, sql in denied:
        try:
            with conn.transaction():
                if pre:
                    conn.execute(pre)
                conn.execute(sql)
                raise Unexpected()
        except Unexpected:
            fail(f"{label} unexpectedly succeeded")
        except psycopg.Error as e:
            if e.sqlstate != "42501":
                fail(f"{label} failed with unexpected sqlstate={e.sqlstate}")

# アプリのロールは lab_survey 以外のデータベース（postgres・template1）に接続できない
info = psycopg.conninfo.conninfo_to_dict(os.environ["DATABASE_URL"])
for other_db in ("postgres", "template1"):
    try:
        with psycopg.connect(**{**info, "dbname": other_db}, connect_timeout=5):
            pass
    except psycopg.OperationalError as e:
        if "permission denied" not in str(e):
            fail(f"connecting to database {other_db} as the app role failed for an unexpected reason: {e}")
    else:
        fail(f"app role can connect to database {other_db}")
print(f"PASS [2]: non-superuser/non-bypassrls/non-owner role with no role memberships, ENABLE+FORCE RLS on 4 tables, 0 rows without tenant context, own-org rows only with context, append-only audit, {len(denied)} forbidden operations denied with 42501, no access to other databases.")
PY

echo "=== [3] Config layer: only the gateway is published (127.0.0.1), api/db are on internal networks only ==="
api_cid="$(docker compose ps -q api)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
if [[ -z "$api_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: could not find running api/db/gateway containers for this project" >&2
  exit 1
fi
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys

api_cid, db_cid, gw_cid, port = sys.argv[1:5]


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def inspect(cid, fmt):
    p = subprocess.run(["docker", "inspect", "-f", fmt, cid], capture_output=True, text=True)
    if p.returncode != 0:
        fail(f"docker inspect {cid[:12]} failed: {p.stderr.strip()}")
    return json.loads(p.stdout)


def internal(net):
    p = subprocess.run(["docker", "network", "inspect", "-f", "{{.Internal}}", net], capture_output=True, text=True)
    if p.returncode != 0:
        fail(f"docker network inspect {net} failed: {p.stderr.strip()}")
    return p.stdout.strip() == "true"


for name, cid in (("api", api_cid), ("db", db_cid)):
    ports = inspect(cid, "{{json .NetworkSettings.Ports}}") or {}
    if any(v for v in ports.values()):
        fail(f"{name} has published host ports: {ports}")
    nets = list((inspect(cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
    if not nets or not all(internal(n) for n in nets):
        fail(f"{name} must be attached only to internal networks, got {[(n, internal(n)) for n in nets]}")

gw_ports = inspect(gw_cid, "{{json .NetworkSettings.Ports}}") or {}
published = {k: v for k, v in gw_ports.items() if v}
binding = published.get("8080/tcp") or []
if list(published) != ["8080/tcp"] or len(binding) != 1 or binding[0].get("HostIp") != "127.0.0.1" or binding[0].get("HostPort") != port:
    fail(f"gateway must publish only 127.0.0.1:{port}->8080, got {gw_ports}")
gw_nets = list((inspect(gw_cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
if not any(internal(n) for n in gw_nets):
    fail(f"gateway is not attached to any internal network shared with api: {gw_nets}")
db_nets = list((inspect(db_cid, "{{json .NetworkSettings.Networks}}") or {}).keys())
shared = sorted(set(gw_nets) & set(db_nets))
if shared:
    fail(f"gateway and db share networks {shared}; the gateway must not be able to reach db:5432")
print("  ports and networks: api/db unpublished and internal-only, gateway 127.0.0.1 only, gateway and db on separate networks")
PY

# ゲートウェイのコンテナからは db の名前も引けず、5432 に届かない
# （nc が無いと「届かない」と見誤るので、先に nc があることを確かめる。api が引けることも対照として確かめる）
set +e
docker compose exec -T gateway sh -c 'command -v nc >/dev/null 2>&1 || exit 99; nc -z -w 3 api 8000' >/dev/null 2>&1
gw_api_rc=$?
docker compose exec -T gateway sh -c 'command -v nc >/dev/null 2>&1 || exit 99; nc -z -w 3 db 5432' >/dev/null 2>&1
gw_db_rc=$?
set -e
if [[ "$gw_api_rc" -ne 0 ]]; then
  echo "FAIL: could not run the reachability probe from the gateway (nc missing or api:8000 unreachable, rc=${gw_api_rc})" >&2
  exit 1
fi
if [[ "$gw_db_rc" -eq 0 ]]; then
  echo "FAIL: the gateway container can reach db:5432" >&2
  exit 1
fi

# スーパーユーザー postgres はネットワーク越しにログインできない（api のコンテナから公開済みのデモ用パスワードで試す）
docker compose exec -T api python3 - <<'PY'
import sys
import psycopg

try:
    with psycopg.connect("postgresql://postgres:demo_pg_root_pass_change_me@db:5432/lab_survey", connect_timeout=5):
        pass
except psycopg.OperationalError as e:
    if "pg_hba.conf rejects" not in str(e):
        print(f"FAIL: superuser network login failed for an unexpected reason: {e}", file=sys.stderr)
        sys.exit(1)
else:
    print("FAIL: superuser 'postgres' can log in over the network", file=sys.stderr)
    sys.exit(1)
print("  superuser network login: rejected by pg_hba.conf")
PY

set +e
curl -sS -m 3 -o /dev/null "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null
direct_rc=$?
set -e
if [[ "$direct_rc" -ne 7 ]]; then
  echo "FAIL: expected connection refused (curl exit 7) on direct port ${DIRECT_PORT}, got curl exit ${direct_rc}" >&2
  exit 1
fi

pid1_uid="$(docker compose exec -T api python3 -c 'print([l.split()[1] for l in open("/proc/1/status").read().splitlines() if l.startswith("Uid:")][0])')"
if ! [[ "$pid1_uid" =~ ^[0-9]+$ ]] || [[ "$pid1_uid" == "0" ]]; then
  echo "FAIL: api PID 1 must not run as root (uid='${pid1_uid}')" >&2
  exit 1
fi

gw_hdr="$(curl -fsS -m 3 -D - -o /dev/null "${BASE_URL}/ready" | tr -d '\r' | tr 'A-Z' 'a-z')"
if ! printf '%s\n' "$gw_hdr" | grep -q '^cache-control: no-store$'; then
  echo "FAIL: gateway response is missing Cache-Control: no-store" >&2
  exit 1
fi
echo "PASS [3]: direct port ${DIRECT_PORT} refused, api/db internal-only, gateway 127.0.0.1:${PORT} only and cannot reach db, superuser network login rejected, api PID 1 uid=${pid1_uid}, no-store via gateway."

echo "=== [4] Audit layer: every export request in this run is recorded 1-to-1 without personal data or tokens ==="
psql_su "SELECT coalesce(json_agg(t ORDER BY t.audit_id)::text, '[]') FROM (SELECT audit_id, actor_admin_id, actor_org_id, survey_id, decision, row_count, distinct_org_count FROM lab_export_audit WHERE audit_id > ${start_max_id}) t;" > "$TMP_DIR/audit.json"
python3 - "$TMP_DIR/audit.json" <<'PY'
import json, pathlib, sys

raw = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
try:
    rows = json.loads(raw)
except ValueError:
    print(f"FAIL: could not parse audit rows: {raw[:200]}", file=sys.stderr)
    sys.exit(1)

expected = [
    (1, 1, 10, "allowed", 3, 1),
    (2, 2, 10, "allowed", 2, 1),
    (3, 3, 10, "allowed", 2, 1),
    (2, 2, 11, "allowed", 3, 1),
    (1, 1, 11, "denied_not_assigned", 0, 0),
    (None, None, 10, "denied_unauthenticated", 0, 0),
    (None, None, 10, "denied_unauthenticated", 0, 0),
    (None, None, 10, "denied_unauthenticated", 0, 0),
    (1, 1, None, "denied_invalid_survey_id", 0, 0),
    (1, 1, None, "denied_invalid_survey_id", 0, 0),
    (None, None, None, "denied_unauthenticated", 0, 0),
    (1, 1, 10, "allowed", 3, 1),
    (2, 2, 11, "allowed", 3, 1),
]
actual = [(r["actor_admin_id"], r["actor_org_id"], r["survey_id"], r["decision"], r["row_count"], r["distinct_org_count"]) for r in rows]
if actual != expected:
    print(f"FAIL: audit rows mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}", file=sys.stderr)
    sys.exit(1)
for secret in ("山田 太郎", "佐藤 花子", "伊藤 美咲", "中村 彩", "E1-0001", "E2-0001", "1990-04-01", "tok_", "架空"):
    if secret in raw:
        print(f"FAIL: sensitive value '{secret}' found in lab_export_audit", file=sys.stderr)
        sys.exit(1)
print(f"PASS [4]: all {len(actual)} export requests matched 1-to-1 in lab_export_audit with no personal data or tokens.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
