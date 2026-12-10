-- 教材用の架空データベース初期化（solution：最小権限・パスワード用ハッシュ保管・データ無害化）。

-- L3：アプリ接続ロールを非スーパーユーザーにし、必要な権限だけを与える。
CREATE ROLE cms_app WITH
    LOGIN
    PASSWORD 'cms_app_demo_pass'
    NOSUPERUSER
    NOCREATEDB
    NOCREATEROLE
    NOINHERIT
    NOREPLICATION
    NOBYPASSRLS;

REVOKE ALL ON DATABASE region_cms FROM PUBLIC;
REVOKE ALL ON SCHEMA public FROM PUBLIC;
GRANT CONNECT ON DATABASE region_cms TO cms_app;
GRANT USAGE ON SCHEMA public TO cms_app;

CREATE TABLE managed_sites (
    site_code TEXT PRIMARY KEY,
    site_label TEXT NOT NULL,
    is_closed BOOLEAN NOT NULL DEFAULT FALSE
);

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

-- L4：現役サイトの問い合わせのみ保持（閉鎖済みサイト・テスト用データは残さない）。
INSERT INTO inquiry_contacts (site_code, subject, full_name, kana, email, phone, address, message, is_test) VALUES
    ('a', '資料請求について', '山田 太郎', 'やまだ たろう', 'taro.yamada@example.invalid', '090-0000-0011', '東京都サンプル区1-1-1', '観光パンフレットの送付を希望します。', FALSE),
    ('a', '写真ダウンロード申請', '佐藤 花子', 'さとう はなこ', 'hanako.sato@example.invalid', '090-0000-0012', '東京都サンプル区1-2-3', 'イベント用に写真素材を利用したいです。', FALSE),
    ('b', '取材のお願い', '鈴木 一郎', 'すずき いちろう', 'ichiro.suzuki@example.invalid', '090-0000-0021', '東京都サンプル区2-1-1', '地域特集の取材可否を伺います。', FALSE),
    ('c', '視察申込', '伊藤 美咲', 'いとう みさき', 'misaki.ito@example.invalid', '090-0000-0031', '東京都サンプル区3-1-1', '視察受け入れの可否を確認したいです。', FALSE);

CREATE TABLE manage_accounts (
    account_id SERIAL PRIMARY KEY,
    site_code TEXT NOT NULL REFERENCES managed_sites(site_code),
    username TEXT NOT NULL,
    -- L4：管理アカウントのパスワードは平文で持たず、ソルト付きのパスワード用ハッシュ（Argon2id）の
    -- 計算済みの値だけを持つ。SHA-256 などの高速ハッシュ単体はパスワードの保管に使わない。
    password_hash TEXT NOT NULL CHECK (password_hash LIKE '$argon2id$v=19$%')
);

-- 値は、教材用の架空のデモパスワードからあらかじめ計算した Argon2id（m=19456 KiB, t=2, p=1、
-- アカウントごとに別の乱数ソルト）。平文はこのファイルにも DB にも置かない。
INSERT INTO manage_accounts (site_code, username, password_hash) VALUES
    ('a', 'lab_admin_a', '$argon2id$v=19$m=19456,t=2,p=1$2+n0SgDavH5ZkWNq1RE4DQ$8VNUS92pIBsasotmaJ1bUjZZlLf61S1wp6PJIOq3Ydg'),
    ('b', 'lab_admin_b', '$argon2id$v=19$m=19456,t=2,p=1$cU4lF1ADCXV3b5oVSOxSAw$SUiziAYMM4zWjSQ/rCRMbVbYYLPxTpGkT+mtl6gW4i4');

-- 内部の秘密値（L3：アプリロールには SELECT 権限を与えない）。
CREATE TABLE system_admin_secrets (
    secret_key TEXT PRIMARY KEY,
    secret_value TEXT NOT NULL
);

INSERT INTO system_admin_secrets (secret_key, secret_value) VALUES
    ('internal_signing_pepper', 'DUMMY_LAB_INTERNAL_SECRET_DO_NOT_EXPOSE');

-- L3：列単位の最小権限。公開してよい列だけを cms_app に許可する。
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
GRANT SELECT (site_code, site_label, is_closed) ON managed_sites TO cms_app;
GRANT SELECT (inquiry_id, site_code, subject) ON inquiry_contacts TO cms_app;
-- 非公開列（full_name, kana, email, phone, address, message）・秘密表・管理アカウント・
-- UPDATE/DELETE 権限は付与しない。
