-- 教材用の架空データベース初期化スクリプト（solution：最小権限ロール・行レベルのセキュリティ・追記専用の出力記録）
-- 複数の組織（企業・団体）が同じ仕組みを使うアンケート集計ポータル。データはすべて架空。
-- 表はすべて postgres（初期化の実行者）が所有する。アプリ接続ロール lab_app は所有者にしない。

CREATE ROLE lab_app WITH
    LOGIN
    PASSWORD 'lab_app_demo_pass'
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOINHERIT
    NOREPLICATION
    NOBYPASSRLS;

REVOKE ALL ON DATABASE lab_survey FROM PUBLIC;
-- 既定で PUBLIC に許されている、他のデータベース（postgres・template1）への接続も外す
REVOKE CONNECT, TEMPORARY ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT, TEMPORARY ON DATABASE template1 FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE lab_survey TO lab_app;
GRANT USAGE ON SCHEMA public TO lab_app;

CREATE TABLE lab_orgs (
    org_id INTEGER PRIMARY KEY,
    org_name TEXT NOT NULL
);

INSERT INTO lab_orgs (org_id, org_name) VALUES
    (1, '架空サンプル商事'),
    (2, '架空デモ工業'),
    (3, '架空テスト物産');

-- 各組織の担当者（トークンは SHA-256 で保管。教材用の固定トークン）
CREATE TABLE lab_admins (
    admin_id INTEGER PRIMARY KEY,
    org_id INTEGER NOT NULL REFERENCES lab_orgs(org_id),
    token_sha256 TEXT NOT NULL UNIQUE CHECK (char_length(token_sha256) = 64),
    display_name TEXT NOT NULL,
    contact_email TEXT NOT NULL
);

INSERT INTO lab_admins (admin_id, org_id, token_sha256, display_name, contact_email) VALUES
    (1, 1, encode(sha256('tok_admin_org1'::bytea), 'hex'), '田中 誠', 'admin-org1@example.invalid'),
    (2, 2, encode(sha256('tok_admin_org2'::bytea), 'hex'), '木村 優子', 'admin-org2@example.invalid'),
    (3, 3, encode(sha256('tok_admin_org3'::bytea), 'hex'), '林 大輔', 'admin-org3@example.invalid');

-- 各組織の従業員（架空）
CREATE TABLE lab_employees (
    employee_id INTEGER PRIMARY KEY,
    org_id INTEGER NOT NULL REFERENCES lab_orgs(org_id),
    employee_no TEXT NOT NULL UNIQUE,
    full_name TEXT NOT NULL,
    gender TEXT NOT NULL,
    birth_date DATE NOT NULL,
    dept_title TEXT NOT NULL,
    employment_info TEXT NOT NULL
);

INSERT INTO lab_employees (employee_id, org_id, employee_no, full_name, gender, birth_date, dept_title, employment_info) VALUES
    (101, 1, 'E1-0001', '山田 太郎', '男性', '1990-04-01', '営業部/主任',     '入社 2015-04-01'),
    (102, 1, 'E1-0002', '佐藤 花子', '女性', '1992-07-15', '人事部/課長',     '入社 2014-04-01'),
    (103, 1, 'E1-0003', '鈴木 一郎', '男性', '1988-11-30', '開発部/担当',     '入社 2020-10-01'),
    (201, 2, 'E2-0001', '伊藤 美咲', '女性', '1993-02-14', '経理部/担当',     '入社 2018-04-01'),
    (202, 2, 'E2-0002', '渡辺 健太', '男性', '1985-09-09', '製造部/係長',     '入社 2010-04-01'),
    (203, 2, 'E2-0003', '小林 直樹', '男性', '1997-05-20', '品質管理部/担当', '入社 2022-04-01'),
    (301, 3, 'E3-0001', '中村 彩',   '女性', '1991-12-03', '企画部/主任',     '入社 2016-04-01'),
    (302, 3, 'E3-0002', '加藤 翔',   '男性', '1979-03-25', '総務部/部長',     '入社 2001-04-01 退社 2026-03-31');

-- アンケート（設問の定義）。survey 10 は複数の組織に配信する共通設問、survey 11 は1組織だけの個別設問
CREATE TABLE lab_surveys (
    survey_id INTEGER PRIMARY KEY,
    title TEXT NOT NULL
);

INSERT INTO lab_surveys (survey_id, title) VALUES
    (10, '2026年度 働き方アンケート（共通設問）'),
    (11, '研修満足度アンケート（個別設問）');

-- どの組織に配信したアンケートか（担当者は自分の組織に配信されたアンケートだけを出力できる）
CREATE TABLE lab_survey_assignments (
    survey_id INTEGER NOT NULL REFERENCES lab_surveys(survey_id),
    org_id INTEGER NOT NULL REFERENCES lab_orgs(org_id),
    PRIMARY KEY (survey_id, org_id)
);

INSERT INTO lab_survey_assignments (survey_id, org_id) VALUES
    (10, 1), (10, 2), (10, 3),
    (11, 2);

-- 回答（共通設問の回答は、すべての組織の分が同じ survey_id で入る）
CREATE TABLE lab_survey_responses (
    response_id INTEGER PRIMARY KEY,
    survey_id INTEGER NOT NULL REFERENCES lab_surveys(survey_id),
    org_id INTEGER NOT NULL REFERENCES lab_orgs(org_id),
    employee_id INTEGER NOT NULL REFERENCES lab_employees(employee_id),
    q1_score INTEGER NOT NULL CHECK (q1_score BETWEEN 1 AND 5),
    q2_comment TEXT NOT NULL,
    submitted_at TIMESTAMPTZ NOT NULL
);

INSERT INTO lab_survey_responses (response_id, survey_id, org_id, employee_id, q1_score, q2_comment, submitted_at) VALUES
    (1001, 10, 1, 101, 4, '在宅勤務の日を増やしたい（架空の回答）',         '2026-06-01 10:00:00+09'),
    (1002, 10, 1, 102, 3, '会議の数を減らしたい（架空の回答）',             '2026-06-01 11:00:00+09'),
    (1003, 10, 1, 103, 5, '今の働き方に満足している（架空の回答）',         '2026-06-02 09:30:00+09'),
    (1004, 10, 2, 201, 2, '繁忙期の残業を減らしたい（架空の回答）',         '2026-06-03 14:00:00+09'),
    (1005, 10, 2, 202, 4, '設備の更新を早めてほしい（架空の回答）',         '2026-06-03 15:00:00+09'),
    (1006, 10, 3, 301, 3, '部署間の連絡を増やしたい（架空の回答）',         '2026-06-04 10:00:00+09'),
    (1007, 10, 3, 302, 4, '引き継ぎの資料を整えたい（架空の回答）',         '2026-06-04 16:00:00+09'),
    (1101, 11, 2, 201, 5, '演習の時間が役に立った（架空の回答）',           '2026-07-01 10:00:00+09'),
    (1102, 11, 2, 202, 4, '資料を事前に配ってほしい（架空の回答）',         '2026-07-01 10:30:00+09'),
    (1103, 11, 2, 203, 3, '開催の時間帯を選びたい（架空の回答）',           '2026-07-01 11:00:00+09');

-- 出力の記録（担当者・組織・アンケート・判定・行数・出力に含まれた組織の数。個人情報とトークンは入れない）
CREATE TABLE lab_export_audit (
    audit_id BIGSERIAL PRIMARY KEY,
    logged_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_admin_id INTEGER,
    actor_org_id INTEGER,
    survey_id INTEGER,
    decision TEXT NOT NULL,
    row_count INTEGER NOT NULL DEFAULT 0,
    distinct_org_count INTEGER NOT NULL DEFAULT 0
);

-- ============================================================
-- 行レベルのセキュリティ（組織の境界を DB でも守る）
-- アプリはトランザクションごとに set_config('app.current_org', <担当者の組織>, true) を設定する。
-- 文脈が無い（未設定・空）ときは NULL との比較になり、0行になる。
-- ============================================================
ALTER TABLE lab_orgs ENABLE ROW LEVEL SECURITY;
ALTER TABLE lab_orgs FORCE ROW LEVEL SECURITY;
ALTER TABLE lab_employees ENABLE ROW LEVEL SECURITY;
ALTER TABLE lab_employees FORCE ROW LEVEL SECURITY;
ALTER TABLE lab_survey_assignments ENABLE ROW LEVEL SECURITY;
ALTER TABLE lab_survey_assignments FORCE ROW LEVEL SECURITY;
ALTER TABLE lab_survey_responses ENABLE ROW LEVEL SECURITY;
ALTER TABLE lab_survey_responses FORCE ROW LEVEL SECURITY;

CREATE POLICY org_isolation ON lab_orgs FOR SELECT TO lab_app
    USING (org_id = NULLIF(current_setting('app.current_org', true), '')::integer);
CREATE POLICY org_isolation ON lab_employees FOR SELECT TO lab_app
    USING (org_id = NULLIF(current_setting('app.current_org', true), '')::integer);
CREATE POLICY org_isolation ON lab_survey_assignments FOR SELECT TO lab_app
    USING (org_id = NULLIF(current_setting('app.current_org', true), '')::integer);
CREATE POLICY org_isolation ON lab_survey_responses FOR SELECT TO lab_app
    USING (org_id = NULLIF(current_setting('app.current_org', true), '')::integer);

-- ============================================================
-- 最小権限（表と列と操作の単位）
-- ============================================================
GRANT SELECT ON lab_orgs, lab_employees, lab_survey_assignments, lab_survey_responses, lab_surveys TO lab_app;
-- ログインの照合に要る列だけ（contact_email は読めない）
GRANT SELECT (admin_id, org_id, token_sha256, display_name) ON lab_admins TO lab_app;
-- 出力の記録は追記だけ（読み取り・更新・削除はできない）
GRANT INSERT (actor_admin_id, actor_org_id, survey_id, decision, row_count, distinct_org_count) ON lab_export_audit TO lab_app;
GRANT USAGE ON SEQUENCE lab_export_audit_audit_id_seq TO lab_app;
