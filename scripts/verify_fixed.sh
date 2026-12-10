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

# 検体を用意する。
#   ok.png        1x1 の正常な PNG
#   payload.labx  中身が画像でなく、拡張子も画像でないファイル
#   fake.png      拡張子は画像だが、中身が画像でないファイル
#   poly.labx     中身は PNG（マジックバイトつき）だが、拡張子が実行対象の .labx のファイル
#   mismatch.gif  中身は PNG だが、拡張子が別の画像（.gif）のファイル
#   big.png       PNG のマジックバイト＋詰め物で 2MiB を超えるファイル
python3 - "$TMP_DIR" <<'PY'
import base64, pathlib, sys
d = pathlib.Path(sys.argv[1])
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMCAQAI6k8+AAAAAElFTkSuQmCC")
(d / "ok.png").write_bytes(png)
(d / "payload.labx").write_bytes(b"this-is-not-an-image-just-a-lab-marker-file\n")
(d / "fake.png").write_bytes(b"#!/bin/sh\necho not-an-image\n")
(d / "poly.labx").write_bytes(png)
(d / "mismatch.gif").write_bytes(png)
(d / "big.png").write_bytes(png + b"\x00" * (2 * 1024 * 1024 + 1))
PY

# 管理トークンつきでアップロードし、HTTP ステータスだけを返す（本文は $2 に保存）。
upload_code() {
  curl -sS -o "$2" -w '%{http_code}' -m 10 -H "Authorization: Bearer ${TOKEN}" \
    -F "file=@$1;type=image/png" "${BASE_URL}/manage/articles/image" || true
}
is_reject() {
  [[ "$1" == "400" || "$1" == "413" || "$1" == "415" || "$1" == "422" ]]
}

echo "=== [1] L1 受付層：非画像を拒否し、正常な画像のみ受理する ==="
# (a) 中身も拡張子も画像でないファイル（Content-Type だけ image/png と名乗る）は拒否される
code="$(upload_code "$TMP_DIR/payload.labx" "$TMP_DIR/r1.json")"
if ! is_reject "$code"; then
  echo "FAIL: 非画像(.labx)が拒否されませんでした (code=${code})" >&2; exit 1
fi
# (b) 画像の拡張子でも中身が画像でないものは拒否される（マジックバイト検査）
code="$(upload_code "$TMP_DIR/fake.png" "$TMP_DIR/r2.json")"
if ! is_reject "$code"; then
  echo "FAIL: 中身が画像でない fake.png が拒否されませんでした (code=${code})" >&2; exit 1
fi
# (b2) 中身が PNG でも、拡張子が許可一覧に無いもの（.labx）は拒否される（拡張子の検査）
code="$(upload_code "$TMP_DIR/poly.labx" "$TMP_DIR/r3.json")"
if ! is_reject "$code"; then
  echo "FAIL: PNG のマジックバイトを持つ .labx が拒否されませんでした (code=${code})" >&2; exit 1
fi
# (b3) 拡張子と中身が食い違うもの（中身は PNG、拡張子は .gif）は拒否される
code="$(upload_code "$TMP_DIR/mismatch.gif" "$TMP_DIR/r4.json")"
if ! is_reject "$code"; then
  echo "FAIL: 拡張子と中身が食い違うファイルが拒否されませんでした (code=${code})" >&2; exit 1
fi
# (c) 未認証では保存できない
code="$(curl -sS -o /dev/null -w '%{http_code}' -m 5 -F "file=@${TMP_DIR}/ok.png;type=image/png" "${BASE_URL}/manage/articles/image" || true)"
if [[ "$code" != "401" ]]; then
  echo "FAIL: 未認証アップロードが 401 になりませんでした (code=${code})" >&2; exit 1
fi
# (c2) サイズ上限：2MiB 超のファイルは拒否される
code="$(upload_code "$TMP_DIR/big.png" /dev/null)"
if ! is_reject "$code"; then
  echo "FAIL: サイズ上限超のファイルが拒否されませんでした (code=${code})" >&2; exit 1
fi
# (d) 正常系：本物の PNG は受理され、保存名は送った名前（ok.png）と無関係にアプリ側で振り直される
code="$(upload_code "$TMP_DIR/ok.png" "$TMP_DIR/ok.json")"
ok_json="$(cat "$TMP_DIR/ok.json" 2>/dev/null || true)"
if [[ "$code" != "200" ]]; then
  echo "FAIL: 正常な PNG が受理されませんでした (code=${code}): $ok_json" >&2; exit 1
fi
stored_name="$(echo "$ok_json" | python3 -c 'import sys,json,re; d=json.load(sys.stdin); n=d.get("name",""); print(n if d.get("status")=="stored" and re.match(r"^[0-9a-f]{16}\.png$", n) and d.get("url")=="/assets/"+n else "")' 2>/dev/null || true)"
if [[ -z "$stored_name" ]]; then
  echo "FAIL: 正常な PNG の保存名が振り直されませんでした: $ok_json" >&2; exit 1
fi
stored_url="/assets/${stored_name}"
echo "PASS [1]: 非画像・偽装画像・画像の中身を持つ .labx・拡張子と中身の食い違い・サイズ超過・未認証を拒否し、正常な PNG のみ名前振り直しで受理した。"

echo "=== [2] L2 保存・実行層：サーバー側処理が無く、画像は安全なヘッダで配信される ==="
# (a) 正常な画像は image/png ＋ nosniff で、送ったものと同じ中身のまま配信され、実行目印を含まない
hdr="$(curl -sS -D - -o "$TMP_DIR/asset.bin" -m 5 "${BASE_URL}${stored_url}" || true)"
if ! echo "$hdr" | head -n 1 | grep -q " 200"; then
  echo "FAIL: 受理した画像を配信できません: $(echo "$hdr" | head -n 1)" >&2; exit 1
fi
if ! echo "$hdr" | grep -iq "^content-type: image/png"; then
  echo "FAIL: 配信の Content-Type が image/png ではありません" >&2; exit 1
fi
if ! echo "$hdr" | grep -iq "^x-content-type-options: nosniff"; then
  echo "FAIL: X-Content-Type-Options: nosniff がありません" >&2; exit 1
fi
if grep -q "LAB-EXEC-MARKER" "$TMP_DIR/asset.bin"; then
  echo "FAIL: 配信結果にサーバー側処理の目印が含まれています" >&2; exit 1
fi
if ! cmp -s "$TMP_DIR/asset.bin" "$TMP_DIR/ok.png"; then
  echo "FAIL: 配信された画像の中身が、送った PNG と一致しません" >&2; exit 1
fi
# (b) コンテナの中で保存先を実測する：受理した画像がコード（/app）の外の noexec 領域に1つだけあり、
#     そこでは実行できないこと。確認できたら、同じ場所に .labx の検査用ファイルを直接置く。
probe_out="$(docker compose exec -T app python3 - "$stored_name" <<'PY'
import hashlib, os, pathlib, secrets, subprocess, sys

name = sys.argv[1]
SKIP = ("/proc", "/sys", "/dev")
found = []
for root, dirs, files in os.walk("/"):
    dirs[:] = [d for d in dirs if os.path.join(root, d) not in SKIP]
    if name in files:
        found.append(os.path.join(root, name))
if len(found) != 1:
    sys.exit(f"FAIL: 受理した画像の保存先が1か所ではありません: {found}")
path = pathlib.Path(found[0])
updir = path.parent
code_dir = pathlib.Path("/app")
if updir == code_dir or code_dir in updir.parents:
    sys.exit(f"FAIL: アップロード先がコード領域 {code_dir} の内側にあります: {updir}")

best = None
with open("/proc/mounts", encoding="utf-8") as fh:
    for line in fh:
        parts = line.split()
        mnt, opts = parts[1].replace("\\040", " "), parts[3].split(",")
        if str(updir) == mnt or str(updir).startswith(mnt.rstrip("/") + "/"):
            if best is None or len(mnt) > len(best[0]):
                best = (mnt, opts)
if best is None or best[0] == "/" or "noexec" not in best[1]:
    sys.exit(f"FAIL: アップロード先 {updir} が noexec の専用マウントではありません: {best}")

# 実行できないことを実測する（実行権限を付けた無害なスクリプトを置いて起動を試みる）。
script = updir / f"labprobe-{secrets.token_hex(4)}.sh"
script.write_text("#!/bin/sh\nexit 0\n")
script.chmod(0o755)
executed = True
try:
    subprocess.run([str(script)], check=False, timeout=5)
except PermissionError:
    executed = False
finally:
    script.unlink()
if executed:
    sys.exit(f"FAIL: アップロード先 {updir} に置いたファイルを実行できました")

# 画像のマジックバイトで始まる .labx を、アップロード先へ直接置く（受付検査を通らずに置かれた想定）。
probe = updir / f"labprobe-{secrets.token_hex(4)}.labx"
probe.write_bytes(b"\x89PNG\r\n\x1a\n" + b"lab-probe-not-an-executable\n")
print(f"SHA256={hashlib.sha256(path.read_bytes()).hexdigest()}")
print(f"UPLOAD_DIR={updir}")
print(f"PROBE={probe.name}")
PY
)"
stored_sha="$(echo "$probe_out" | sed -n 's/^SHA256=//p')"
upload_dir="$(echo "$probe_out" | sed -n 's/^UPLOAD_DIR=//p')"
probe_name="$(echo "$probe_out" | sed -n 's/^PROBE=//p')"
local_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMP_DIR/ok.png")"
if [[ -z "$stored_sha" || -z "$upload_dir" || -z "$probe_name" ]]; then
  echo "FAIL: コンテナ内の保存先を確認できませんでした: ${probe_out}" >&2; exit 1
fi
if [[ "$stored_sha" != "$local_sha" ]]; then
  echo "FAIL: 保存されたファイルの中身が、送った PNG と一致しません" >&2; exit 1
fi
# (c) アップロード先に .labx があっても、配信の要求でサーバー側処理されない（目印なし・404）
probe_code="$(curl -sS -o "$TMP_DIR/probe.txt" -w '%{http_code}' -m 5 "${BASE_URL}/assets/${probe_name}" || true)"
docker compose exec -T app rm -f "${upload_dir}/${probe_name}"
if grep -q "LAB-EXEC-MARKER" "$TMP_DIR/probe.txt"; then
  echo "FAIL: アップロード先に置いた ${probe_name} がサーバー側処理されました" >&2; exit 1
fi
if [[ "$probe_code" != "404" ]]; then
  echo "FAIL: アップロード先に置いた ${probe_name} が配信されました (code=${probe_code})" >&2; exit 1
fi
echo "PASS [2]: 保存先はコード領域の外の noexec 領域（実行不可を実測）で、そこに置いた .labx も処理・配信されず、画像は image/png＋nosniff で元と同じ中身を配信した。"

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
# (d) DB ロールが非スーパーユーザーで、非公開列・秘密表・管理表・更新/削除が 42501 で拒否される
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
    ("manage_accounts", "SELECT username FROM manage_accounts LIMIT 1"),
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
# (e) 正常系：公開画面の API が、公開してよい項目（番号と件名）だけを返す
inq_json="$(curl -sS -m 5 "${BASE_URL}/sites/inquiries?site=a" || true)"
if ! echo "$inq_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); items=d.get("items") or []; sys.exit(0 if len(items)==2 and all(set(i)=={"inquiry_id","subject"} for i in items) else 1)' 2>/dev/null; then
  echo "FAIL: 公開画面 /sites/inquiries が番号と件名だけの2件を返しません: ${inq_json}" >&2; exit 1
fi
echo "PASS [3]: 直通ポート閉鎖・ホスト公開は gateway のみ・db は internal 分離・非root・DB列最小権限・公開画面は正常。"

echo "=== [4] L4 データ保持層：閉鎖済み／テストデータ無し・平文PW無し・バックアップ無し ==="
psql_q() {
  docker compose exec -T db psql -U postgres -d region_cms -t -A -v ON_ERROR_STOP=1 -c "$1"
}
closed_cnt="$(psql_q "SELECT count(*) FROM inquiry_contacts WHERE site_code IN (SELECT site_code FROM managed_sites WHERE is_closed);")"
test_cnt="$(psql_q "SELECT count(*) FROM inquiry_contacts WHERE is_test;")"
plain_col="$(psql_q "SELECT count(*) FROM information_schema.columns WHERE table_name='manage_accounts' AND column_name='password_plain';")"
# 平文パスワード（main の既知の値）が、DB のどの表のどの列にも残っていないこと（中身で判定）
plain_rows="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -v ON_ERROR_STOP=1 <<'SQL'
SELECT coalesce(sum((xpath('/row/c/text()', query_to_xml(format(
         'SELECT count(*) AS c FROM %I.%I AS t WHERE t::text LIKE %L', n.nspname, c.relname, '%LABPLAINPW-%'),
         false, true, '')))[1]::text::bigint), 0)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname !~ '^pg_';
SQL
)"
# 管理アカウントは残っており、すべてソルト付きのパスワード用ハッシュ（Argon2id）で、ソルトがアカウントごとに違うこと
acct_stat="$(psql_q "SELECT count(*) || '/' || count(DISTINCT split_part(password_hash, chr(36), 5)) FROM manage_accounts;")"
hash_bad="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -v ON_ERROR_STOP=1 <<'SQL'
SELECT count(*) FROM manage_accounts
WHERE password_hash !~ '^\$argon2id\$v=19\$m=[0-9]+,t=[0-9]+,p=[0-9]+\$[A-Za-z0-9+/]{16,}\$[A-Za-z0-9+/]{32,}$';
SQL
)"
# 初期化 SQL にも平文パスワードを置いていないこと
if grep -q "LABPLAINPW-" db/init.sql; then
  echo "FAIL: db/init.sql に平文パスワードが残っています" >&2; exit 1
fi
# バックアップ（main の既知の中身を含むファイル）が、アプリの実行ユーザーから読める場所に無いこと。
# 名前や置き場所ではなく、実行ユーザーで実際に読めるファイルの中身で判定する。
bak_count="$(docker compose exec -T app python3 - <<'PY'
import os, sys
NEEDLES = [
    b"taro.yamada@example.invalid", b"hanako.sato@example.invalid", b"ichiro.suzuki@example.invalid",
    b"misaki.ito@example.invalid", b"kenta.watanabe@example.invalid",
]
SKIP = ("/proc", "/sys", "/dev")
hits = []
for root, dirs, files in os.walk("/"):
    dirs[:] = [d for d in dirs if os.path.join(root, d) not in SKIP]
    for name in files:
        p = os.path.join(root, name)
        try:
            if os.path.islink(p) or not os.path.isfile(p) or os.path.getsize(p) > 2 * 1024 * 1024:
                continue
            with open(p, "rb") as fh:
                data = fh.read()
        except OSError:
            continue
        if any(n in data for n in NEEDLES):
            hits.append(p)
for h in hits[:10]:
    print(f"readable backup-like file: {h}", file=sys.stderr)
print(len(hits))
PY
)"
if [[ "$closed_cnt" != "0" ]]; then echo "FAIL: 閉鎖済みサイトの個人情報が残っています (${closed_cnt})" >&2; exit 1; fi
if [[ "$test_cnt" != "0" ]]; then echo "FAIL: テスト用データが残っています (${test_cnt})" >&2; exit 1; fi
if [[ "$plain_col" != "0" ]]; then echo "FAIL: 平文パスワード列 password_plain が残っています" >&2; exit 1; fi
if [[ "$plain_rows" != "0" ]]; then echo "FAIL: 平文パスワードの値が DB に残っています (${plain_rows} 行)" >&2; exit 1; fi
if [[ "$acct_stat" != "2/2" ]]; then echo "FAIL: 管理アカウントが2件そろっていないか、ソルトが共通です (件数/ソルトの種類=${acct_stat})" >&2; exit 1; fi
if [[ "$hash_bad" != "0" ]]; then echo "FAIL: Argon2id の形式でないパスワード値があります (${hash_bad})" >&2; exit 1; fi
if [[ "$bak_count" != "0" ]]; then echo "FAIL: バックアップがアプリの実行ユーザーから読める場所に残っています (${bak_count})" >&2; exit 1; fi
echo "PASS [4]: 閉鎖済み・テストデータ無し、平文パスワードは DB にも初期化 SQL にも無く Argon2id（アカウント別ソルト）、バックアップは実行ユーザーから読めない。"

echo "ALL FIXED VERIFICATION CHECKS PASSED"
