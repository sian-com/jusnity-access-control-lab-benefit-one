"""教材用の架空アンケート集計ポータル（main：脆弱性のある構成）。

複数の組織（企業・団体）の担当者が、自分の組織に配信したアンケートの結果を CSV で出力する。
このファイルの実装は教材用の創作で、実在のシステムの再現・推定ではない。
"""
import csv
import hashlib
import io
import os

import psycopg
from psycopg.rows import dict_row
from fastapi import FastAPI, Header
from fastapi.responses import JSONResponse, Response

SERVICE_ID = "jusnity-survey-portal-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="Lab Survey Portal (fictional)", docs_url=None, redoc_url=None, openapi_url=None)

CSV_HEADER = [
    "回答ID", "社員・職員番号", "氏名", "性別", "生年月日", "企業・団体名",
    "所属/役職", "入退社情報", "設問1（満足度）", "設問2（自由記述）", "回答日時",
]

# 共通設問（複数の組織に同じ survey_id で配信する設問）に対応した改修で、
# 抽出の条件を survey_id だけにした、という想定の教材用コード。
# [コード層の穴] 呼び出した担当者の組織で回答を絞り込む条件が抜けている。
EXPORT_SQL = """
SELECT r.response_id, e.employee_no, e.full_name, e.gender, e.birth_date,
       o.org_name, e.dept_title, e.employment_info, r.q1_score, r.q2_comment,
       r.submitted_at, r.org_id
FROM lab_survey_responses r
JOIN lab_employees e ON e.employee_id = r.employee_id
JOIN lab_orgs o ON o.org_id = e.org_id
WHERE r.survey_id = %(survey_id)s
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
        cur.execute(
            "SELECT s.survey_id, s.title FROM lab_survey_assignments a "
            "JOIN lab_surveys s ON s.survey_id = a.survey_id WHERE a.org_id = %s ORDER BY s.survey_id",
            (admin["org_id"],),
        )
        return {"surveys": cur.fetchall()}


@app.get("/api/surveys/{survey_id}/export")
def export_results(survey_id: int, authorization: str | None = Header(default=None)):
    with psycopg.connect(DATABASE_URL) as conn, conn.cursor(row_factory=dict_row) as cur:
        admin = _lookup_admin(cur, authorization)
        if admin is None:
            return _error(401, "authentication_required")

        # 自分の組織に配信されたアンケートかどうかは確かめている（識別子の書き換えでは他組織のアンケートに届かない）
        cur.execute(
            "SELECT 1 FROM lab_survey_assignments WHERE survey_id = %s AND org_id = %s",
            (survey_id, admin["org_id"]),
        )
        if cur.fetchone() is None:
            return _error(404, "survey_not_found")

        cur.execute(EXPORT_SQL, {"survey_id": survey_id})
        rows = cur.fetchall()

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
        headers={"Content-Disposition": f'attachment; filename="survey_{survey_id}_results.csv"'},
    )
