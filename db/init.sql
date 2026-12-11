-- 架空の申込フォーム基盤（教材用）。データはすべて架空。
CREATE ROLE lab_app LOGIN PASSWORD 'lab_app_demo_pass';

CREATE TABLE lab_admins (
    admin_id     integer PRIMARY KEY,
    display_name text NOT NULL,
    api_token    text NOT NULL UNIQUE
);

CREATE TABLE lab_forms (
    form_id                     integer PRIMARY KEY,
    form_code                   text NOT NULL UNIQUE,
    title                       text NOT NULL,
    owner_admin_id              integer NOT NULL REFERENCES lab_admins (admin_id),
    status                      text NOT NULL CHECK (status IN ('draft', 'published')),
    -- 回答者に「前の回答を表示」（集計）を見せる設定
    show_summary_to_respondents boolean NOT NULL DEFAULT FALSE,
    updated_at                  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE lab_questions (
    question_id integer PRIMARY KEY,
    form_id     integer NOT NULL REFERENCES lab_forms (form_id),
    q_key       text NOT NULL,
    label       text NOT NULL,
    is_personal boolean NOT NULL,
    choices     text[],
    position    integer NOT NULL,
    UNIQUE (form_id, q_key)
);

CREATE TABLE lab_responses (
    response_id  serial PRIMARY KEY,
    form_id      integer NOT NULL REFERENCES lab_forms (form_id),
    receipt_hash text NOT NULL UNIQUE,
    submitted_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE lab_answers (
    response_id integer NOT NULL REFERENCES lab_responses (response_id) ON DELETE CASCADE,
    question_id integer NOT NULL REFERENCES lab_questions (question_id),
    value       text NOT NULL,
    PRIMARY KEY (response_id, question_id)
);

CREATE TABLE lab_publish_approvals (
    approval_id       serial PRIMARY KEY,
    form_id           integer NOT NULL REFERENCES lab_forms (form_id),
    approver_admin_id integer NOT NULL REFERENCES lab_admins (admin_id),
    approved_at       timestamptz NOT NULL DEFAULT now()
);

-- 集計ページの閲覧記録（アプリは追記だけができる）
CREATE TABLE lab_summary_view_logs (
    log_id           bigserial PRIMARY KEY,
    viewed_at        timestamptz NOT NULL DEFAULT now(),
    form_code        text NOT NULL,
    actor_kind       text NOT NULL,
    actor_ref        text,
    decision         text NOT NULL,
    returned_answers integer NOT NULL DEFAULT 0
);

-- 教材用の固定デモトークン（実在の認証情報ではない）
INSERT INTO lab_admins (admin_id, display_name, api_token) VALUES
    (1, '運営担当A（フォーム作成者）', 'tok_admin_alpha'),
    (2, '運営担当B（確認担当）', 'tok_admin_bravo');

-- [設定層] 個人情報を集める申込フォームでは、回答者に集計を見せる設定をオフにする
INSERT INTO lab_forms (form_id, form_code, title, owner_admin_id, status, show_summary_to_respondents) VALUES
    (1, 'F-APPLY',  '本のプレゼント申込フォーム（架空）', 1, 'published', FALSE),
    (2, 'F-SURVEY', 'イベント満足度アンケート（架空）',   1, 'published', FALSE),
    (3, 'F-DRAFT',  '冬の本のプレゼント申込フォーム（下書き・架空）', 1, 'draft', FALSE);

INSERT INTO lab_questions (question_id, form_id, q_key, label, is_personal, choices, position) VALUES
    (1, 1, 'full_name', '氏名',           TRUE,  NULL, 1),
    (2, 1, 'address',   '住所',           TRUE,  NULL, 2),
    (3, 1, 'phone',     '電話番号',       TRUE,  NULL, 3),
    (4, 1, 'email',     'メールアドレス', TRUE,  NULL, 4),
    (5, 1, 'genre',     '希望する本の種類', FALSE, ARRAY['絵本', '図鑑', '読み物', 'まんが'], 5),
    (6, 2, 'satisfaction', '満足度',               FALSE, ARRAY['とても満足', '満足', 'ふつう', '不満'], 1),
    (7, 2, 'heard_from',   'イベントを知ったきっかけ', FALSE, ARRAY['学校', '友人', 'ウェブ', 'その他'], 2),
    (8,  3, 'full_name', '氏名',           TRUE,  NULL, 1),
    (9,  3, 'address',   '住所',           TRUE,  NULL, 2),
    (10, 3, 'phone',     '電話番号',       TRUE,  NULL, 3),
    (11, 3, 'email',     'メールアドレス', TRUE,  NULL, 4),
    (12, 3, 'genre',     '希望する本の種類', FALSE, ARRAY['絵本', '図鑑', '読み物', 'まんが'], 5);

-- 受付番号（receipt）は本人にしか渡らない乱数。初期データは誰も知らない値のハッシュにする
INSERT INTO lab_responses (response_id, form_id, receipt_hash)
SELECT g, CASE WHEN g <= 6 THEN 1 ELSE 2 END, encode(sha256(convert_to('seed-' || gen_random_uuid()::text, 'UTF8')), 'hex')
FROM generate_series(1, 9) AS g;
SELECT setval('lab_responses_response_id_seq', 9);

INSERT INTO lab_answers (response_id, question_id, value) VALUES
    (1, 1, '山田 太郎'), (1, 2, '東京都サンプル区1-1-1'), (1, 3, '090-0000-0011'), (1, 4, 'taro.yamada@example.invalid'), (1, 5, '絵本'),
    (2, 1, '佐藤 花子'), (2, 2, '東京都サンプル区2-2-2'), (2, 3, '090-0000-0012'), (2, 4, 'hanako.sato@example.invalid'), (2, 5, '図鑑'),
    (3, 1, '鈴木 一郎'), (3, 2, '東京都サンプル区3-3-3'), (3, 3, '090-0000-0013'), (3, 4, 'ichiro.suzuki@example.invalid'), (3, 5, '読み物'),
    (4, 1, '高橋 美咲'), (4, 2, '東京都サンプル区4-4-4'), (4, 3, '090-0000-0014'), (4, 4, 'misaki.takahashi@example.invalid'), (4, 5, '絵本'),
    (5, 1, '田中 健太'), (5, 2, '東京都サンプル区5-5-5'), (5, 3, '090-0000-0015'), (5, 4, 'kenta.tanaka@example.invalid'), (5, 5, 'まんが'),
    (6, 1, '伊藤 彩'),   (6, 2, '東京都サンプル区6-6-6'), (6, 3, '090-0000-0016'), (6, 4, 'aya.ito@example.invalid'), (6, 5, '図鑑'),
    (7, 6, 'とても満足'), (7, 7, '学校'),
    (8, 6, '満足'),       (8, 7, 'ウェブ'),
    (9, 6, 'とても満足'), (9, 7, '友人');

GRANT USAGE ON SCHEMA public TO lab_app;
GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA public TO lab_app;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO lab_app;

-- [閲覧記録層] アプリは閲覧記録を追記できるだけ（読み取り・書き換え・削除はできない）
REVOKE ALL ON lab_summary_view_logs FROM lab_app;
REVOKE ALL ON lab_summary_view_logs FROM PUBLIC;
GRANT INSERT ON lab_summary_view_logs TO lab_app;
REVOKE ALL ON SEQUENCE lab_summary_view_logs_log_id_seq FROM lab_app;
GRANT USAGE ON SEQUENCE lab_summary_view_logs_log_id_seq TO lab_app;
