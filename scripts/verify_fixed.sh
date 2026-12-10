#!/usr/bin/env bash
# 修正構成（solution）で、4層がすべて修正され、かつ正常系が壊れていないことを厳密に検証する。
# 各層を独立に検査し、1層でも main に戻すと落ちる内容にしている。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-18520}"
DIRECT_PORT="${LAB_DIRECT_PORT:-18521}"
BASE_URL="http://127.0.0.1:${PORT}"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== [0] サービス起動待ち (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-region-cms-lab" and d.get("variant")=="hardened-solution" else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-region-cms-lab (hardened-solution) が ${BASE_URL} で ready になりませんでした" >&2
  exit 1
fi

TOKEN="demo_manage_token_lab_b2_13"

# 1x1 の正常な PNG（マジックバイトつき）と、拡張子を偽装した非画像を用意する。
python3 - "$TMP_DIR" <<'PY'
import base64, pathlib, sys
d = pathlib.Path(sys.argv[1])
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMCAQAI6k8+AAAAAElFTkSuQmCC")
(d / "ok.png").write_bytes(png)
(d / "payload.labx").write_bytes(b"this-is-not-an-image-just-a-lab-marker-file\n")
(d / "fake.png").write_bytes(b"#!/bin/sh\necho not-an-image\n")
PY

echo "=== [1] L1 受付層：非画像を拒否し、正常な画像のみ受理する ==="
# (a) 拡張子を偽装した非画像（.labx を image/png として送る）は拒否される
code="$(curl -s -o "$TMP_DIR/r1.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${TOKEN}" \
  -F "file=@${TMP_DIR}/payload.labx;type=image/png" "${BASE_URL}/manage/articles/image")"
if [[ "$code" != "415" && "$code" != "400" && "$code" != "422" ]]; then
  echo "FAIL: 非画像(.labx)が拒否されませんでした (code=${code})" >&2; exit 1
fi
# (b) 画像の拡張子でも中身が画像でないものは拒否される（マジックバイト検査）
code="$(curl -s -o "$TMP_DIR/r2.json" -w '%{http_code}' -m 5 -H "Authorization: Bearer ${TOKEN}" \
  -F "file=@${TMP_DIR}/fake.png;type=image/png" "${BASE_URL}/manage/articles/image")"
if [[ "$code" != "415" && "$code" != "400" && "$code" != "422" ]]; then
  echo "FAIL: 中身が画像でない fake.png が拒否されませんでした (code=${code})" >&2; exit 1
fi
# (c) 未認証では保存できない
code="$(curl -s -o /dev/null -w '%{http_code}' -m 5 -F "file=@${TMP_DIR}/ok.png;type=image/png" "${BASE_URL}/manage/articles/image")"
if [[ "$code" != "401" ]]; then
  echo "FAIL: 未認証アップロードが 401 になりませんでした (code=${code})" >&2; exit 1
fi
# (c2) サイズ上限：PNG マジックバイト＋詰め物で 2MiB 超のファイルは拒否される
python3 - "$TMP_DIR" <<'PY'
import base64, pathlib, sys
d = pathlib.Path(sys.argv[1])
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMCAQAI6k8+AAAAAElFTkSuQmCC")
(d / "big.png").write_bytes(png + b"\x00" * (2 * 1024 * 1024 + 1))
PY
code="$(curl -s -o /dev/null -w '%{http_code}' -m 10 -H "Authorization: Bearer ${TOKEN}" -F "file=@${TMP_DIR}/big.png;type=image/png" "${BASE_URL}/manage/articles/image")"
if [[ "$code" != "413" && "$code" != "400" && "$code" != "415" && "$code" != "422" ]]; then
  echo "FAIL: サイズ上限超のファイルが拒否されませんでした (code=${code})" >&2; exit 1
fi
# (d) 正常系：本物の PNG は受理され、保存名はアプリ側で振り直される
ok_json="$(curl -fsS -m 5 -H "Authorization: Bearer ${TOKEN}" -F "file=@${TMP_DIR}/ok.png;type=image/png" "${BASE_URL}/manage/articles/image")"
stored_url="$(echo "$ok_json" | python3 -c 'import sys,json,re; d=json.load(sys.stdin); n=d.get("name",""); print(d["url"] if d.get("status")=="stored" and re.match(r"^[0-9a-f]{16}\.png$", n) else "")')"
if [[ -z "$stored_url" ]]; then
  echo "FAIL: 正常な PNG が受理・名前振り直しされませんでした: $ok_json" >&2; exit 1
fi
echo "PASS [1]: 非画像・偽装画像・未認証を拒否し、正常な PNG のみ名前振り直しで受理した。"

echo "=== [2] L2 保存・実行層：サーバー側処理が無く、画像は安全なヘッダで配信される ==="
# (a) 正常な画像は image/png ＋ nosniff で配信され、実行目印を含まない
hdr="$(curl -fsS -D - -o "$TMP_DIR/asset.bin" -m 5 "${BASE_URL}${stored_url}")"
if ! echo "$hdr" | grep -iq "^content-type: image/png"; then
  echo "FAIL: 配信の Content-Type が image/png ではありません" >&2; exit 1
fi
if ! echo "$hdr" | grep -iq "^x-content-type-options: nosniff"; then
  echo "FAIL: X-Content-Type-Options: nosniff がありません" >&2; exit 1
fi
if grep -q "LAB-EXEC-MARKER" "$TMP_DIR/asset.bin"; then
  echo "FAIL: 配信結果にサーバー側処理の目印が含まれています" >&2; exit 1
fi
# (b) 実行目印の拡張子を直接要求しても、サーバー側処理されない（404 で目印なし）
body="$(curl -s -m 5 "${BASE_URL}/assets/payload.labx" || true)"
if echo "$body" | grep -q "LAB-EXEC-MARKER"; then
  echo "FAIL: /assets/payload.labx がサーバー側処理されました" >&2; exit 1
fi
# (c) アップロード先が noexec 領域である
mnt="$(docker compose exec -T app sh -c 'cat /proc/mounts' | grep ' /app/uploads ' || true)"
if [[ -z "$mnt" ]] || ! echo "$mnt" | grep -q "noexec"; then
  echo "FAIL: /app/uploads が noexec でマウントされていません: ${mnt}" >&2; exit 1
fi
echo "PASS [2]: サーバー側処理の経路が無く、画像は image/png＋nosniff で配信され、保存先は noexec。"

echo "=== [3] L3 権限・構成層：直通ポート閉鎖・非root・DB最小権限 ==="
# (a) 直通ポートが閉じている
direct_rc=0
curl -fsS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" >/dev/null 2>&1 || direct_rc=$?
if [[ "$direct_rc" -eq 0 ]]; then
  echo "FAIL: 直通ポート ${DIRECT_PORT} がまだ到達可能です" >&2; exit 1
fi
# (b) app・db がホストポートを公開していない。gateway は 127.0.0.1:PORT のみ
api_cid="$(docker compose ps -q app)"
db_cid="$(docker compose ps -q db)"
gw_cid="$(docker compose ps -q gateway)"
python3 - "$api_cid" "$db_cid" "$gw_cid" "$PORT" <<'PY'
import json, subprocess, sys
api_cid, db_cid, gw_cid, port = sys.argv[1:5]
def ports(cid):
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], text=True)
    return json.loads(out)
def nets(cid):
    out = subprocess.check_output(["docker", "inspect", "-f", "{{json .NetworkSettings.Networks}}", cid], text=True)
    return json.loads(out)
if any(v for v in ports(api_cid).values()):
    sys.exit(f"FAIL: app がホストポートを公開しています: {ports(api_cid)}")
if any(v for v in ports(db_cid).values()):
    sys.exit(f"FAIL: db がホストポートを公開しています: {ports(db_cid)}")
gw = ports(gw_cid).get("8080/tcp") or []
if len(gw) != 1 or gw[0].get("HostIp") != "127.0.0.1" or gw[0].get("HostPort") != port:
    sys.exit(f"FAIL: gateway の公開が 127.0.0.1:{port} のみではありません: {ports(gw_cid)}")
# ネットワーク分離：db は内部専用ネットワーク1つのみに所属し、gateway はそこに属さない
db_nets = nets(db_cid)
if len(db_nets) != 1:
    sys.exit(f"FAIL: db が複数（または0）のネットワークに所属しています: {list(db_nets)}")
db_net = list(db_nets)[0]
internal = subprocess.check_output(["docker", "network", "inspect", "-f", "{{.Internal}}", db_net], text=True).strip()
if internal != "true":
    sys.exit(f"FAIL: db のネットワーク {db_net} が internal ではありません ({internal})")
if db_net in nets(gw_cid):
    sys.exit(f"FAIL: gateway が db の internal ネットワーク {db_net} に所属しています")
PY
# (c) PID 1 が非 root
pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status") if l.startswith("Uid:")][0])')"
if [[ -z "$pid1_uid" || "$pid1_uid" == "0" ]]; then
  echo "FAIL: app PID 1 が root で動いています (uid=${pid1_uid})" >&2; exit 1
fi
# (d) DB ロールが非スーパーユーザーで、非公開列・秘密表・更新/削除が 42501 で拒否される
docker compose exec -T app python3 - <<'PY'
import os, sys, psycopg
queries = [
    ("col_full_name", "SELECT full_name FROM inquiry_contacts LIMIT 1"),
    ("col_kana", "SELECT kana FROM inquiry_contacts LIMIT 1"),
    ("col_email", "SELECT email FROM inquiry_contacts LIMIT 1"),
    ("col_phone", "SELECT phone FROM inquiry_contacts LIMIT 1"),
    ("col_address", "SELECT address FROM inquiry_contacts LIMIT 1"),
    ("col_message", "SELECT message FROM inquiry_contacts LIMIT 1"),
    ("secret_table", "SELECT secret_value FROM system_admin_secrets LIMIT 1"),
    ("manage_accounts", "SELECT password_sha256 FROM manage_accounts LIMIT 1"),
    ("delete_inquiry", "DELETE FROM inquiry_contacts WHERE inquiry_id = 1"),
    ("update_inquiry", "UPDATE inquiry_contacts SET subject = 'x' WHERE inquiry_id = 1"),
    ("delete_sites", "DELETE FROM managed_sites WHERE site_code = 'a'"),
]
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    with conn.cursor() as cur:
        cur.execute("SELECT usesuper FROM pg_user WHERE usename = current_user")
        if cur.fetchone()[0] is not False:
            sys.exit("FAIL: DB ロールがまだスーパーユーザーです")
    for label, sql in queries:
        try:
            with conn.cursor() as cur:
                cur.execute("BEGIN READ WRITE")
                cur.execute(sql)
                cur.execute("ROLLBACK")
            sys.exit(f"FAIL: {label} が拒否されませんでした")
        except psycopg.Error as exc:
            try:
                conn.execute("ROLLBACK")
            except Exception:
                pass
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} が想定外の SQLSTATE={exc.sqlstate} で失敗しました")
    # 正常系：公開列は読める
    with conn.cursor() as cur:
        cur.execute("SELECT inquiry_id, subject FROM inquiry_contacts ORDER BY inquiry_id LIMIT 1")
        if cur.fetchone() is None:
            sys.exit("FAIL: 公開列の SELECT が空でした")
print("PASS inner: 非SU・非公開列/秘密表/管理表/更新削除は 42501 で拒否、公開列は読める。")
PY
echo "PASS [3]: 直通ポート閉鎖・ホスト公開は gateway のみ・db は internal 分離・非root・DB列最小権限。"

echo "=== [4] L4 データ保持層：閉鎖済み／テストデータ無し・平文PW無し・バックアップ無し ==="
closed_cnt="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM inquiry_contacts WHERE site_code IN (SELECT site_code FROM managed_sites WHERE is_closed);")"
test_cnt="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM inquiry_contacts WHERE is_test;")"
plain_hit="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM information_schema.columns WHERE table_name='manage_accounts' AND column_name='password_plain';")"
hash_ok="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM manage_accounts WHERE password_sha256 ~ '^[0-9a-f]{64}$';")"
bak_count="$(docker compose exec -T app python3 -c 'import pathlib; d=pathlib.Path("/app/data/backups"); print(sum(1 for p in d.glob("*.dump")) if d.is_dir() else 0)')"
if [[ "$closed_cnt" != "0" ]]; then echo "FAIL: 閉鎖済みサイトの個人情報が残っています (${closed_cnt})" >&2; exit 1; fi
if [[ "$test_cnt" != "0" ]]; then echo "FAIL: テスト用データが残っています (${test_cnt})" >&2; exit 1; fi
if [[ "$plain_hit" != "0" ]]; then echo "FAIL: 平文パスワード列 password_plain が残っています" >&2; exit 1; fi
if [[ "$hash_ok" -lt 2 ]]; then echo "FAIL: 管理アカウントのパスワードが SHA-256 ハッシュで保持されていません (${hash_ok})" >&2; exit 1; fi
if [[ "$bak_count" != "0" ]]; then echo "FAIL: バックアップがアプリから読める場所に残っています (${bak_count})" >&2; exit 1; fi
echo "PASS [4]: 閉鎖済み・テストデータ無し、パスワードはハッシュ、バックアップはアプリから読めない。"

echo "ALL FIXED VERIFICATION CHECKS PASSED"
