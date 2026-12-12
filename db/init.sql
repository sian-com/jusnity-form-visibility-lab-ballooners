-- 教材用の架空データベース初期化スクリプト（実在の人物・団体・認証情報は一切含まない）

CREATE ROLE lab_form_app WITH LOGIN PASSWORD 'lab_form_app_demo_pass';

-- フォームの管理者（架空）。api_token は教材用の固定値
CREATE TABLE lab_admins (
    admin_id INTEGER PRIMARY KEY,
    display_name TEXT NOT NULL,
    api_token TEXT NOT NULL UNIQUE
);

INSERT INTO lab_admins (admin_id, display_name, api_token) VALUES
    (1, '架空事務局 担当A', 'tok_admin_alpha'),
    (2, '架空事務局 担当B', 'tok_admin_bravo');

-- 申込フォームと、その受付設定
CREATE TABLE lab_forms (
    form_id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    accepting_responses BOOLEAN NOT NULL DEFAULT TRUE,
    closes_at TIMESTAMPTZ,
    -- 回答者に、ほかの回答者の回答も表示するか（既定はオフ）
    respondent_view BOOLEAN NOT NULL DEFAULT FALSE,
    confirmation_message TEXT NOT NULL DEFAULT '送信しました。'
);

INSERT INTO lab_forms (form_id, title, accepting_responses, closes_at, respondent_view, confirmation_message) VALUES
    ('entry-adult', '架空イベント 初回参加者向け申込（大人）', TRUE, NULL, FALSE, 'お申し込みを受け付けました。確認のメールをお待ちください。'),
    ('entry-youth', '架空イベント 初回参加者向け申込（小中高生）', TRUE, NULL, FALSE, 'お申し込みを受け付けました。保護者の方にも確認のメールを送ります。'),
    ('entry-trial', '架空イベント 体験会の申込', TRUE, NULL, FALSE, '体験会のお申し込みを受け付けました。');

-- 申込の回答（すべて架空）
CREATE TABLE lab_responses (
    response_id BIGSERIAL PRIMARY KEY,
    form_id TEXT NOT NULL REFERENCES lab_forms(form_id),
    full_name TEXT NOT NULL,
    name_kana TEXT NOT NULL,
    email TEXT NOT NULL,
    phone TEXT NOT NULL,
    gender TEXT NOT NULL,
    age_band TEXT NOT NULL,
    address_area TEXT NOT NULL,
    first_visit BOOLEAN NOT NULL,
    submitted_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

INSERT INTO lab_responses (form_id, full_name, name_kana, email, phone, gender, age_band, address_area, first_visit) VALUES
    ('entry-adult', '山田 太郎', 'ヤマダ タロウ', 'taro.yamada@example.invalid', '090-0000-0011', '男性', '30代', '東京都サンプル区', TRUE),
    ('entry-adult', '佐藤 花子', 'サトウ ハナコ', 'hanako.sato@example.invalid', '090-0000-0012', '女性', '20代', '東京都サンプル市', TRUE),
    ('entry-adult', '鈴木 一郎', 'スズキ イチロウ', 'ichiro.suzuki@example.invalid', '090-0000-0013', '男性', '40代', '架空県サンプル町', TRUE),
    ('entry-youth', '高橋 次郎', 'タカハシ ジロウ', 'jiro.takahashi@example.invalid', '090-0000-0021', '男性', '10代', '東京都サンプル区', TRUE),
    ('entry-youth', '田中 美咲', 'タナカ ミサキ', 'misaki.tanaka@example.invalid', '090-0000-0022', '女性', '10代', '架空県サンプル市', TRUE),
    ('entry-trial', '伊藤 健太', 'イトウ ケンタ', 'kenta.ito@example.invalid', '090-0000-0031', '男性', '50代', '東京都サンプル区', TRUE);

-- 受付設定の変更履歴（申請・承認・変更前後・変更後の確認の結果）。個人情報は入れない
CREATE TABLE form_setting_changes (
    change_id BIGSERIAL PRIMARY KEY,
    form_id TEXT NOT NULL REFERENCES lab_forms(form_id),
    requested_by INTEGER NOT NULL REFERENCES lab_admins(admin_id),
    approved_by INTEGER REFERENCES lab_admins(admin_id),
    requested JSONB NOT NULL,
    before_settings JSONB NOT NULL,
    after_settings JSONB,
    widens_exposure BOOLEAN NOT NULL DEFAULT FALSE,
    status TEXT NOT NULL,
    post_check TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    decided_at TIMESTAMPTZ,
    -- 申請者が自分を承認者として記録することはできない
    CONSTRAINT approver_differs_from_requester CHECK (approved_by IS NULL OR approved_by <> requested_by)
);

-- 決定済み（pending_review 以外）の記録は書き換えられない。保留中の記録を決定するときの1回だけ UPDATE を許す。
-- 関数と表の所有者は postgres なので、アプリの接続ロールはトリガーを外したり差し替えたりできない
CREATE FUNCTION form_setting_changes_freeze_decided() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    IF OLD.status <> 'pending_review' THEN
        RAISE EXCEPTION 'form_setting_changes % is already decided (%) and cannot be modified', OLD.change_id, OLD.status
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION form_setting_changes_freeze_decided() FROM PUBLIC;

CREATE TRIGGER form_setting_changes_freeze_decided
    BEFORE UPDATE ON form_setting_changes
    FOR EACH ROW EXECUTE FUNCTION form_setting_changes_freeze_decided();

REVOKE ALL ON SCHEMA public FROM PUBLIC;
REVOKE ALL ON DATABASE demo_forms FROM PUBLIC;
GRANT CONNECT ON DATABASE demo_forms TO lab_form_app;
GRANT USAGE ON SCHEMA public TO lab_form_app;

-- アプリの接続ロールの残る権限（列と操作まで）
--   lab_admins           : SELECT（admin_id, display_name, api_token）
--   lab_forms            : SELECT（全列）、UPDATE（受付設定の4列だけ）。INSERT・DELETE なし
--   lab_responses        : SELECT・INSERT。UPDATE・DELETE なし
--   form_setting_changes : SELECT・INSERT、UPDATE（承認と結果の5列だけ。決定済みの行はトリガーで拒否）。DELETE・TRUNCATE なし（記録を消せない）
GRANT SELECT (admin_id, display_name, api_token) ON lab_admins TO lab_form_app;
GRANT SELECT ON lab_forms TO lab_form_app;
GRANT UPDATE (accepting_responses, closes_at, respondent_view, confirmation_message) ON lab_forms TO lab_form_app;
GRANT SELECT, INSERT ON lab_responses TO lab_form_app;
GRANT SELECT, INSERT ON form_setting_changes TO lab_form_app;
GRANT UPDATE (approved_by, after_settings, status, post_check, decided_at) ON form_setting_changes TO lab_form_app;
GRANT USAGE ON SEQUENCE lab_responses_response_id_seq, form_setting_changes_change_id_seq TO lab_form_app;
