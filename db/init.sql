-- 教材用の架空データベース初期化（main：脆弱版）。実在の個人情報・企業名は含まない。

-- 脆弱性（L3 権限層）：アプリ接続ロールをスーパーユーザーにしている。
CREATE ROLE cms_app WITH LOGIN PASSWORD 'cms_app_demo_pass' SUPERUSER;

CREATE TABLE managed_sites (
    site_code TEXT PRIMARY KEY,
    site_label TEXT NOT NULL,
    is_closed BOOLEAN NOT NULL DEFAULT FALSE
);

-- 脆弱性（L4 データ保持層）：閉鎖済みサイト（d）の登録が残っている。
INSERT INTO managed_sites (site_code, site_label, is_closed) VALUES
    ('a', 'サンプル観光公式サイトA', FALSE),
    ('b', 'サンプル観光公式サイトB', FALSE),
    ('c', 'サンプル観光公式サイトC（視察申込）', FALSE),
    ('d', 'サンプル観光公式サイトD（閉鎖済み）', TRUE);

CREATE TABLE inquiry_contacts (
    inquiry_id SERIAL PRIMARY KEY,
    site_code TEXT NOT NULL REFERENCES managed_sites(site_code),
    subject TEXT NOT NULL,
    full_name TEXT NOT NULL,
    kana TEXT NOT NULL,
    email TEXT NOT NULL,
    phone TEXT NOT NULL,
    address TEXT NOT NULL,
    message TEXT NOT NULL,
    is_test BOOLEAN NOT NULL DEFAULT FALSE
);

-- 現役サイトの問い合わせ（架空）。
INSERT INTO inquiry_contacts (site_code, subject, full_name, kana, email, phone, address, message, is_test) VALUES
    ('a', '資料請求について', '山田 太郎', 'やまだ たろう', 'taro.yamada@example.invalid', '090-0000-0011', '東京都サンプル区1-1-1', '観光パンフレットの送付を希望します。', FALSE),
    ('a', '写真ダウンロード申請', '佐藤 花子', 'さとう はなこ', 'hanako.sato@example.invalid', '090-0000-0012', '東京都サンプル区1-2-3', 'イベント用に写真素材を利用したいです。', FALSE),
    ('b', '取材のお願い', '鈴木 一郎', 'すずき いちろう', 'ichiro.suzuki@example.invalid', '090-0000-0021', '東京都サンプル区2-1-1', '地域特集の取材可否を伺います。', FALSE),
    ('c', '視察申込', '伊藤 美咲', 'いとう みさき', 'misaki.ito@example.invalid', '090-0000-0031', '東京都サンプル区3-1-1', '視察受け入れの可否を確認したいです。', FALSE);

-- 脆弱性（L4 データ保持層）：閉鎖済みサイトの個人情報が物理削除されず残っている。
INSERT INTO inquiry_contacts (site_code, subject, full_name, kana, email, phone, address, message, is_test) VALUES
    ('d', '閉鎖前の問い合わせ', '渡辺 健太', 'わたなべ けんた', 'kenta.watanabe@example.invalid', '090-0000-0041', '東京都サンプル区4-1-1', '閉鎖済みサイトに残っていた問い合わせ。', FALSE);

-- 脆弱性（L4 データ保持層）：開発・テスト用の個人情報が本番データに混ざって残っている。
INSERT INTO inquiry_contacts (site_code, subject, full_name, kana, email, phone, address, message, is_test) VALUES
    ('a', 'テスト投稿', 'テスト 次郎', 'てすと じろう', 'test.jiro@example.invalid', '090-0000-0099', '東京都サンプル区9-9-9', '開発時の動作確認用データ。', TRUE);

CREATE TABLE manage_accounts (
    account_id SERIAL PRIMARY KEY,
    site_code TEXT NOT NULL REFERENCES managed_sites(site_code),
    username TEXT NOT NULL,
    -- 脆弱性（L4 データ保持層）：管理画面のアカウント情報をパスワード平文のまま保持。
    -- 教材用に創作した設定（題材にした公式発表は、アカウント情報の中身や保管の形を公表していない）。
    password_plain TEXT NOT NULL
);

INSERT INTO manage_accounts (site_code, username, password_plain) VALUES
    ('a', 'lab_admin_a', 'LABPLAINPW-alpha-0001'),
    ('b', 'lab_admin_b', 'LABPLAINPW-bravo-0002');

-- 内部の秘密値（L3：スーパーユーザーのアプリロールからも読めてしまう）。
CREATE TABLE system_admin_secrets (
    secret_key TEXT PRIMARY KEY,
    secret_value TEXT NOT NULL
);

INSERT INTO system_admin_secrets (secret_key, secret_value) VALUES
    ('internal_signing_pepper', 'DUMMY_LAB_INTERNAL_SECRET_DO_NOT_EXPOSE');
