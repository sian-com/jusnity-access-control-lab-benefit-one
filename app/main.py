"""教材用の架空アンケート集計ポータル（solution：多層修正済みの構成）。

複数の組織（企業・団体）の担当者が、自分の組織に配信したアンケートの結果を CSV で出力する。
このファイルの実装は教材用の創作で、実在のシステムの再現・推定ではない。

修正の層:
  1. コード層：出力の SQL が、呼び出した担当者の組織で回答と従業員を絞り込む。
  2. DB層：トランザクションごとに担当者の組織を app.current_org に設定し、行レベルのセキュリティでも絞る。
  4. 監査層：出力の要求（許可・未認証・未配信・無効なID・途中の失敗）を1件ずつ lab_export_audit に記録する
     （個人情報とトークンは記録しない）。
  （3. 構成層は docker-compose.yml）
"""
import csv
import hashlib
import io
import logging
import os
import re

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header
from fastapi.responses import JSONResponse, Response

logger = logging.getLogger("lab.export")

SERVICE_ID = "jusnity-survey-portal-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="Lab Survey Portal (fictional)", docs_url=None, redoc_url=None, openapi_url=None)

CSV_HEADER = [
    "回答ID", "社員・職員番号", "氏名", "性別", "生年月日", "企業・団体名",
    "所属/役職", "入退社情報", "設問1（満足度）", "設問2（自由記述）", "回答日時",
]

# survey_id として受け付ける値（lab_surveys.survey_id は INTEGER。範囲外や数字以外は「無効なID」として記録して拒否する）
SURVEY_ID_RE = re.compile(r"[0-9]{1,10}")
SURVEY_ID_MAX = 2**31 - 1

# [コード層の修正] 回答・従業員・組織のすべてを、呼び出した担当者の組織で絞り込む。
EXPORT_SQL = """
SELECT r.response_id, e.employee_no, e.full_name, e.gender, e.birth_date,
       o.org_name, e.dept_title, e.employment_info, r.q1_score, r.q2_comment,
       r.submitted_at, r.org_id
FROM lab_survey_responses r
JOIN lab_employees e ON e.employee_id = r.employee_id AND e.org_id = r.org_id
JOIN lab_orgs o ON o.org_id = e.org_id
WHERE r.survey_id = %(survey_id)s
  AND r.org_id = %(org_id)s
ORDER BY r.response_id
"""


def _error(status: int, detail: str) -> JSONResponse:
    return JSONResponse(status_code=status, content={"detail": detail})


def _token_sha256(authorization: str | None) -> str | None:
    if not authorization or not authorization.startswith("Bearer "):
        return None
    token = authorization[len("Bearer "):].strip()
    if not token:
        return None
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


def _lookup_admin(cur, authorization: str | None):
    digest = _token_sha256(authorization)
    if digest is None:
        return None
    cur.execute(
        "SELECT admin_id, org_id, display_name FROM lab_admins WHERE token_sha256 = %s",
        (digest,),
    )
    return cur.fetchone()


def _set_tenant(cur, org_id: int) -> None:
    # [DB層の修正] トランザクションの中だけ有効な組織の文脈（RLS のポリシーが参照する）
    cur.execute("SELECT set_config('app.current_org', %s, true)", (str(int(org_id)),))


def _parse_survey_id(raw: str) -> int | None:
    if not SURVEY_ID_RE.fullmatch(raw):
        return None
    value = int(raw)
    return value if 1 <= value <= SURVEY_ID_MAX else None


def _audit(cur, admin, survey_id: int | None, decision: str, row_count: int, distinct_org_count: int) -> None:
    # [監査層の修正] 誰が・どの組織として・どのアンケートを・どう判定され・何行（何組織分）出したか
    cur.execute(
        "INSERT INTO lab_export_audit (actor_admin_id, actor_org_id, survey_id, decision, row_count, distinct_org_count) "
        "VALUES (%s, %s, %s, %s, %s, %s)",
        (
            admin["admin_id"] if admin else None,
            admin["org_id"] if admin else None,
            survey_id,
            decision,
            row_count,
            distinct_org_count,
        ),
    )


@app.get("/ready")
def ready():
    with psycopg.connect(DATABASE_URL) as conn:
        surveys = conn.execute("SELECT count(*) FROM lab_surveys").fetchone()[0]
    return {"service": SERVICE_ID, "variant": VARIANT, "surveys_seeded": surveys}


@app.get("/api/me")
def me(authorization: str | None = Header(default=None)):
    with psycopg.connect(DATABASE_URL) as conn, conn.cursor(row_factory=dict_row) as cur:
        admin = _lookup_admin(cur, authorization)
        if admin is None:
            return _error(401, "authentication_required")
        return {"admin_id": admin["admin_id"], "org_id": admin["org_id"], "display_name": admin["display_name"]}


@app.get("/api/surveys")
def list_surveys(authorization: str | None = Header(default=None)):
    with psycopg.connect(DATABASE_URL) as conn, conn.cursor(row_factory=dict_row) as cur:
        admin = _lookup_admin(cur, authorization)
        if admin is None:
            return _error(401, "authentication_required")
        _set_tenant(cur, admin["org_id"])
        cur.execute(
            "SELECT s.survey_id, s.title FROM lab_survey_assignments a "
            "JOIN lab_surveys s ON s.survey_id = a.survey_id WHERE a.org_id = %s ORDER BY s.survey_id",
            (admin["org_id"],),
        )
        return {"surveys": cur.fetchall()}


@app.get("/api/surveys/{survey_id}/export")
def export_results(survey_id: str, authorization: str | None = Header(default=None)):
    # 数字でない・範囲外の ID でも 422 や 500 で記録を残さずに終わらないよう、文字列で受けて自分で確かめる
    sid = _parse_survey_id(survey_id)
    admin = None
    try:
        with psycopg.connect(DATABASE_URL) as conn, conn.cursor(row_factory=dict_row) as cur:
            admin = _lookup_admin(cur, authorization)
            if admin is None:
                _audit(cur, None, sid, "denied_unauthenticated", 0, 0)
                conn.commit()
                return _error(401, "authentication_required")

            if sid is None:
                _audit(cur, admin, None, "denied_invalid_survey_id", 0, 0)
                conn.commit()
                return _error(404, "survey_not_found")

            _set_tenant(cur, admin["org_id"])
            cur.execute(
                "SELECT 1 FROM lab_survey_assignments WHERE survey_id = %s AND org_id = %s",
                (sid, admin["org_id"]),
            )
            if cur.fetchone() is None:
                _audit(cur, admin, sid, "denied_not_assigned", 0, 0)
                conn.commit()
                return _error(404, "survey_not_found")

            cur.execute(EXPORT_SQL, {"survey_id": sid, "org_id": admin["org_id"]})
            rows = cur.fetchall()
            _audit(cur, admin, sid, "allowed", len(rows), len({r["org_id"] for r in rows}))
            conn.commit()
    except Exception:
        # 途中で失敗した要求も、別の接続で「error」として記録してから 500 を返す（記録も失敗したらログに残す）
        logger.exception("export failed")
        try:
            with psycopg.connect(DATABASE_URL) as conn, conn.cursor() as cur:
                _audit(cur, admin, sid, "error", 0, 0)
                conn.commit()
        except Exception:
            logger.exception("could not record the failed export in lab_export_audit")
        return _error(500, "internal_error")

    buf = io.StringIO()
    writer = csv.writer(buf, lineterminator="\r\n")
    writer.writerow(CSV_HEADER)
    for r in rows:
        writer.writerow([
            r["response_id"], r["employee_no"], r["full_name"], r["gender"], r["birth_date"].isoformat(),
            r["org_name"], r["dept_title"], r["employment_info"], r["q1_score"], r["q2_comment"],
            r["submitted_at"].isoformat(),
        ])
    return Response(
        content=buf.getvalue(),
        media_type="text/csv; charset=utf-8",
        headers={"Content-Disposition": f'attachment; filename="survey_{sid}_results.csv"'},
    )
