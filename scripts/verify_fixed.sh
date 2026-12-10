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

echo "=== [0b] 検査対象の確認（この作業コピーのコンテナ・最新のビルド・DB の初期化） ==="
# 同じ Compose プロジェクト名の別の作業コピーや、古いビルド・古い DB を検査しないように確かめる。
PROJECT="$(docker compose config --format json | python3 -c 'import sys,json; print(json.load(sys.stdin)["name"])')"
cid_of() {
  docker container ls -q --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.service=$1"
}
api_cid="$(cid_of app)"
db_cid="$(cid_of db)"
gw_cid="$(cid_of gateway)"
if [[ -z "$api_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: プロジェクト ${PROJECT} の app/db/gateway が起動していません（docker compose up -d --build を先に実行）" >&2
  exit 1
fi
python3 - "$PWD" "$PORT" "$api_cid" "$db_cid" "$gw_cid" <<'PY'
import datetime, json, os, subprocess, sys
here, port, app, db, gw = sys.argv[1:6]
def inspect(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", cid], text=True))[0]
for cid in (app, db, gw):
    wd = (inspect(cid)["Config"]["Labels"] or {}).get("com.docker.compose.project.working_dir", "")
    if os.path.realpath(wd) != os.path.realpath(here):
        sys.exit(f"FAIL: 起動中のコンテナは別の作業コピー（{wd}）のものです。そちらで docker compose down -v を実行してから、ここで起動し直してください")
binds = (inspect(gw)["NetworkSettings"]["Ports"] or {}).get("8080/tcp") or []
if not any(b.get("HostIp") == "127.0.0.1" and b.get("HostPort") == port for b in binds):
    sys.exit(f"FAIL: 127.0.0.1:{port} はこのプロジェクトの gateway ではありません: {binds}")
vol = [m for m in inspect(db)["Mounts"] if m.get("Destination") == "/var/lib/postgresql/data"]
if vol and vol[0].get("Name"):
    created = subprocess.check_output(["docker", "volume", "inspect", "-f", "{{.CreatedAt}}", vol[0]["Name"]], text=True).strip()
    created_ts = datetime.datetime.fromisoformat(created.replace("Z", "+00:00")).timestamp()
    if os.path.getmtime("db/init.sql") > created_ts + 2:
        sys.exit("FAIL: DB のデータは db/init.sql を変更する前に作られています（init.sql は新しいボリュームにしか適用されません）。"
                 "docker compose down -v（DB のデータを消します）→ docker compose up -d --build の順にやり直してください")
PY
if ! docker compose exec -T app cat /app/main.py | cmp -s - app/main.py; then
  echo "FAIL: app コンテナの main.py が手元の app/main.py と違います（docker compose up -d --build で作り直してください）" >&2
  exit 1
fi

TOKEN="demo_manage_token_lab_b2_13"

# 検体を用意する。
#   ok.png        1x1 の正常な PNG
#   payload.labx  中身が画像でなく、拡張子も画像でないファイル
#   fake.png      拡張子は画像だが、中身が画像でないファイル
#   poly.labx     中身は PNG（マジックバイトつき）だが、拡張子が実行対象の .labx のファイル
#   mismatch.gif  中身は PNG だが、拡張子が別の画像（.gif）のファイル
#   big.png       構造の正しい PNG（1000x1000 の RGB、約 3MB）で 2MiB を超えるファイル
#                 （壊れた画像としての拒否と、サイズ上限による拒否を取り違えないため）
python3 - "$TMP_DIR" <<'PY'
import base64, os, pathlib, struct, sys, zlib
d = pathlib.Path(sys.argv[1])
def chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
def big_png(side):
    row = 3 * side
    px = os.urandom(row * side)
    raw = b"".join(b"\x00" + px[y * row:(y + 1) * row] for y in range(side))
    ihdr = struct.pack(">IIBBBBB", side, side, 8, 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 0)) + chunk(b"IEND", b"")
png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+M8AAAMCAQAI6k8+AAAAAElFTkSuQmCC")
(d / "ok.png").write_bytes(png)
(d / "payload.labx").write_bytes(b"this-is-not-an-image-just-a-lab-marker-file\n")
(d / "fake.png").write_bytes(b"#!/bin/sh\necho not-an-image\n")
(d / "poly.labx").write_bytes(png)
(d / "mismatch.gif").write_bytes(png)
big = big_png(1000)
if len(big) <= 2 * 1024 * 1024 + 64 * 1024:
    sys.exit("FAIL: 検体 big.png が上限より大きくなりませんでした")
(d / "big.png").write_bytes(big)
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
# (c2) サイズ上限：構造の正しい PNG でも 2MiB 超のものは拒否される
code="$(upload_code "$TMP_DIR/big.png" /dev/null)"
if ! is_reject "$code"; then
  echo "FAIL: サイズ上限超のファイルが拒否されませんでした (code=${code})" >&2; exit 1
fi
# (c3) 受信の段階の上限：ゲートウェイを通らずアプリへ直接送っても、上限を超える本文は読み込まれずに 413 で拒否される
#      （Content-Length で大きさを名乗る送信と、Content-Length の無い chunked の送信の両方）
docker compose exec -T app python3 - <<'PY'
import http.client, sys
def post(declared):
    c = http.client.HTTPConnection("127.0.0.1", 8000, timeout=15)
    c.putrequest("POST", "/manage/articles/image")
    c.putheader("Authorization", "Bearer demo_manage_token_lab_b2_13")
    c.putheader("Content-Type", "multipart/form-data; boundary=labbnd")
    if declared:
        c.putheader("Content-Length", str(64 * 1024 * 1024))
        c.endheaders()  # 本文は送らない：上限を超える大きさを名乗っただけで、読む前に拒否されること
    else:
        c.putheader("Transfer-Encoding", "chunked")
        c.endheaders()
        pre = b'--labbnd\r\nContent-Disposition: form-data; name="file"; filename="big.png"\r\nContent-Type: image/png\r\n\r\n\x89PNG\r\n\x1a\n'
        try:
            c.send(b"%x\r\n%s\r\n" % (len(pre), pre))
            block = b"\x00" * (256 * 1024)
            for _ in range(32):  # 8MiB まで送る（上限を超えた時点で打ち切られてよい）
                c.send(b"%x\r\n%s\r\n" % (len(block), block))
            c.send(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            pass
    try:
        return c.getresponse().status
    except Exception as e:
        return f"error: {e}"
for label, declared in (("content-length", True), ("chunked", False)):
    st = post(declared)
    if st != 413:
        sys.exit(f"FAIL: アプリへ直接送った上限超過の本文（{label}）が受信の段階で 413 になりませんでした: {st}")
print("PASS inner: アプリ直結でも上限超過の本文は受信の段階で 413（content-length・chunked）。")
PY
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
echo "PASS [1]: 非画像・偽装画像・画像の中身を持つ .labx・拡張子と中身の食い違い・サイズ超過（アプリ直結の受信も）・未認証を拒否し、正常な PNG のみ名前振り直しで受理した。"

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

# 実行ユーザーが書ける場所が、アップロード先と /tmp（どちらも noexec）だけであること（ルートは読み取り専用）。
writable = []
for root, dirs, files in os.walk("/"):
    dirs[:] = [d for d in dirs if os.path.join(root, d) not in SKIP]
    if os.access(root, os.W_OK):
        writable.append(root)
allowed = [str(updir), "/tmp"]
extra = [w for w in writable if not any(w == a or w.startswith(a + "/") for a in allowed)]
if extra:
    sys.exit(f"FAIL: 実行ユーザーがアップロード先と /tmp 以外にも書けます: {extra[:10]}")
tmp_opts = None
with open("/proc/mounts", encoding="utf-8") as fh:
    for line in fh:
        parts = line.split()
        if parts[1] == "/tmp":
            tmp_opts = parts[3].split(",")
if not tmp_opts or "noexec" not in tmp_opts:
    sys.exit(f"FAIL: /tmp が noexec の専用マウントではありません: {tmp_opts}")

# 画像のマジックバイトで始まる .labx と、HTML の .html を、アップロード先へ直接置く（受付検査を通らずに置かれた想定）。
probe = updir / f"labprobe-{secrets.token_hex(4)}.labx"
probe.write_bytes(b"\x89PNG\r\n\x1a\n" + b"lab-probe-not-an-executable\n")
probe_html = updir / f"labprobe-{secrets.token_hex(4)}.html"
probe_html.write_bytes(b"<html><body>lab-probe-html</body></html>\n")
print(f"SHA256={hashlib.sha256(path.read_bytes()).hexdigest()}")
print(f"UPLOAD_DIR={updir}")
print(f"PROBE={probe.name}")
print(f"PROBE_HTML={probe_html.name}")
PY
)"
stored_sha="$(echo "$probe_out" | sed -n 's/^SHA256=//p')"
upload_dir="$(echo "$probe_out" | sed -n 's/^UPLOAD_DIR=//p')"
probe_name="$(echo "$probe_out" | sed -n 's/^PROBE=//p')"
probe_html="$(echo "$probe_out" | sed -n 's/^PROBE_HTML=//p')"
local_sha="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMP_DIR/ok.png")"
if [[ -z "$stored_sha" || -z "$upload_dir" || -z "$probe_name" || -z "$probe_html" ]]; then
  echo "FAIL: コンテナ内の保存先を確認できませんでした: ${probe_out}" >&2; exit 1
fi
if [[ "$stored_sha" != "$local_sha" ]]; then
  echo "FAIL: 保存されたファイルの中身が、送った PNG と一致しません" >&2; exit 1
fi
# (c) アップロード先に .labx・.html があっても、配信の要求でサーバー側処理も配信もされない（目印なし・404）
probe_code="$(curl -sS -o "$TMP_DIR/probe.txt" -w '%{http_code}' -m 5 "${BASE_URL}/assets/${probe_name}" || true)"
html_code="$(curl -sS -o "$TMP_DIR/probe_html.txt" -w '%{http_code}' -m 5 "${BASE_URL}/assets/${probe_html}" || true)"
docker compose exec -T app rm -f "${upload_dir}/${probe_name}" "${upload_dir}/${probe_html}"
if grep -q "LAB-EXEC-MARKER" "$TMP_DIR/probe.txt"; then
  echo "FAIL: アップロード先に置いた ${probe_name} がサーバー側処理されました" >&2; exit 1
fi
if [[ "$probe_code" != "404" ]]; then
  echo "FAIL: アップロード先に置いた ${probe_name} が配信されました (code=${probe_code})" >&2; exit 1
fi
if [[ "$html_code" != "404" ]]; then
  echo "FAIL: アップロード先に置いた ${probe_html} が配信されました (code=${html_code})" >&2; exit 1
fi
echo "PASS [2]: 保存先はコード領域の外の noexec 領域（実行不可を実測）、実行ユーザーが書けるのはそこと /tmp（noexec）だけ、そこに置いた .labx・.html も処理・配信されず、画像は image/png＋nosniff で元と同じ中身を配信した。"

echo "=== [3] L3 権限・構成層：直通ポート閉鎖・非root・DB最小権限 ==="
# (a) 直通ポート：接続を拒否されること。応答があった場合は、このラボか別のサービスかを分けて扱う
direct_rc=0
direct_body="$(curl -sS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null)" || direct_rc=$?
if [[ "$direct_rc" -ne 7 ]]; then
  if echo "$direct_body" | grep -q "jusnity-region-cms-lab"; then
    echo "FAIL: 直通ポート ${DIRECT_PORT} でこのラボのアプリに届きます" >&2; exit 1
  fi
  echo "注意: 直通ポート ${DIRECT_PORT} に、このラボではない何かが応答しました（curl rc=${direct_rc}）。このラボのコンテナがそのポートを公開していないことは (b) で確かめます。"
fi
# (b) ホストへの公開は、プロジェクトの全コンテナを通じて gateway の 127.0.0.1:PORT の1つだけ
python3 - "$PROJECT" "$api_cid" "$db_cid" "$gw_cid" "$PORT" "$DIRECT_PORT" <<'PY'
import json, subprocess, sys
project, api_cid, db_cid, gw_cid, port, direct_port = sys.argv[1:7]
def inspect(cid):
    return json.loads(subprocess.check_output(["docker", "inspect", cid], text=True))[0]
def nets(cid):
    return inspect(cid)["NetworkSettings"]["Networks"]
ids = subprocess.check_output(["docker", "container", "ls", "-a", "-q", "--filter", f"label=com.docker.compose.project={project}"], text=True).split()
binds = []
for cid in ids:
    c = inspect(cid)
    svc = c["Config"]["Labels"].get("com.docker.compose.service")
    for cport, bl in (c["NetworkSettings"]["Ports"] or {}).items():
        for b in bl or []:
            binds.append((svc, cport, b.get("HostIp"), b.get("HostPort")))
if binds != [("gateway", "8080/tcp", "127.0.0.1", port)]:
    sys.exit(f"FAIL: ホストへの公開が gateway の 127.0.0.1:{port} の1つだけではありません: {binds}")
if any(b[3] == direct_port for b in binds):
    sys.exit(f"FAIL: 直通ポート {direct_port} がこのプロジェクトから公開されています")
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
    # どの表・ビューにも UPDATE/DELETE/TRUNCATE の権限が無く、実際に試しても 42501 で拒否される
    with conn.cursor() as cur:
        cur.execute(
            "SELECT n.nspname, c.relname, c.relkind, has_table_privilege(c.oid, 'UPDATE'), has_any_column_privilege(c.oid, 'UPDATE'), "
            "has_table_privilege(c.oid, 'DELETE'), has_table_privilege(c.oid, 'TRUNCATE'), "
            "(SELECT attname FROM pg_attribute WHERE attrelid = c.oid AND attnum > 0 AND NOT attisdropped ORDER BY attnum LIMIT 1) "
            "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
            "WHERE c.relkind IN ('r','p','v','f') AND n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname !~ '^pg_'"
        )
        rels = cur.fetchall()
    if not rels:
        sys.exit("FAIL: 権限を確かめる表が見つかりません")
    for ns, rel, kind, p_upd, p_colupd, p_del, p_trunc, firstcol in rels:
        if p_upd or p_colupd or p_del or p_trunc:
            sys.exit(f"FAIL: {ns}.{rel} に更新・削除の権限があります (update={p_upd} col_update={p_colupd} delete={p_del} truncate={p_trunc})")
        stmts = [f'DELETE FROM "{ns}"."{rel}"']
        if firstcol:
            stmts.append(f'UPDATE "{ns}"."{rel}" SET "{firstcol}" = "{firstcol}"')
        for stmt in stmts:
            try:
                with conn.cursor() as cur:
                    cur.execute("BEGIN READ WRITE")
                    cur.execute(stmt)
                    cur.execute("ROLLBACK")
                sys.exit(f"FAIL: {stmt} が拒否されませんでした")
            except psycopg.Error as exc:
                try:
                    conn.execute("ROLLBACK")
                except Exception:
                    pass
                if exc.sqlstate != "42501":
                    sys.exit(f"FAIL: {stmt} が想定外の SQLSTATE={exc.sqlstate} で失敗しました")
    # 正常系：公開列は読める
    with conn.cursor() as cur:
        cur.execute("SELECT inquiry_id, subject FROM inquiry_contacts ORDER BY inquiry_id LIMIT 1")
        if cur.fetchone() is None:
            sys.exit("FAIL: 公開列の SELECT が空でした")
print("PASS inner: 非SU・非公開列/秘密表/管理表は 42501 で拒否、全表で更新・削除の権限なし（実試行も 42501）、公開列は読める。")
PY
# (e) 正常系：公開画面の API が、公開してよい項目（番号と件名）だけを返す
inq_json="$(curl -sS -m 5 "${BASE_URL}/sites/inquiries?site=a" || true)"
if ! echo "$inq_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); items=d.get("items") or []; sys.exit(0 if len(items)==2 and all(set(i)=={"inquiry_id","subject"} for i in items) else 1)' 2>/dev/null; then
  echo "FAIL: 公開画面 /sites/inquiries が番号と件名だけの2件を返しません: ${inq_json}" >&2; exit 1
fi
echo "PASS [3]: 直通ポート閉鎖・ホスト公開は gateway の1ポートのみ・db は internal 分離・非root・DB列最小権限（全表で更新削除不可）・公開画面は正常。"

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
# 管理アカウントは2件残っており、どれも Argon2id の有効なパラメータ・十分な計算コスト・正しい符号化で、
# ソルトがアカウントごとに違い、同じ行に弱いハッシュや古い値（パスワード・ハッシュらしい別の列、ハッシュらしい値）が無いこと
accounts_json="$(psql_q "SELECT coalesce(json_agg(to_jsonb(t)), '[]'::json) FROM manage_accounts t;")"
acct_err="$(echo "$accounts_json" | python3 -c '
import base64, json, re, sys
rows = json.load(sys.stdin)
def b64(s):
    if not re.fullmatch(r"[A-Za-z0-9+/]+", s) or len(s) % 4 == 1:
        return None
    raw = base64.b64decode(s + "=" * (-len(s) % 4))
    return raw if base64.b64encode(raw).decode().rstrip("=") == s else None
HASHLIKE = re.compile(r"^(\$[a-z0-9-]+\$|(argon2|bcrypt|scrypt|pbkdf2|md5|sha1|sha256|sha512)[$:_]|[0-9a-fA-F]{32,128}$)", re.I)
PWCOL = re.compile(r"pass|pwd|(^|_)pw($|_)|hash|digest|crypt", re.I)
errs, salts = [], set()
if len(rows) != 2:
    errs.append("管理アカウントが2件ではありません (%d)" % len(rows))
for r in rows:
    user = r.get("username")
    m = re.fullmatch(r"\$argon2id\$v=19\$m=(\d+),t=(\d+),p=(\d+)\$([^$]+)\$([^$]+)", str(r.get("password_hash") or ""))
    if not m:
        errs.append("%s: Argon2id（v=19）の形式ではありません" % user)
        continue
    mem, t, p = int(m.group(1)), int(m.group(2)), int(m.group(3))
    salt, digest = b64(m.group(4)), b64(m.group(5))
    if not (1 <= p <= 0xFFFFFF and t >= 1 and 8 * p <= mem <= 0xFFFFFFFF):
        errs.append("%s: Argon2id のパラメータが仕様の範囲外です (m=%d,t=%d,p=%d)" % (user, mem, t, p))
    if mem < 7168 or mem * t < 35840:
        errs.append("%s: Argon2id の計算コストが下限未満です (m=%d,t=%d)" % (user, mem, t))
    if salt is None or len(salt) < 8 or digest is None or len(digest) < 16:
        errs.append("%s: ソルトまたはハッシュの符号化・長さが正しくありません" % user)
    salts.add(m.group(4))
    for k, v in r.items():
        if k == "password_hash":
            continue
        if PWCOL.search(k):
            errs.append("%s: パスワード・ハッシュらしい別の列 %s があります" % (user, k))
        elif isinstance(v, str) and HASHLIKE.match(v.strip()):
            errs.append("%s: 列 %s にハッシュらしい値があります" % (user, k))
if rows and len(salts) != len(rows):
    errs.append("ソルトがアカウント間で共通です")
print("; ".join(errs))
')"
# 初期化 SQL にも平文パスワードを置いていないこと
if grep -q "LABPLAINPW-" db/init.sql; then
  echo "FAIL: db/init.sql に平文パスワードが残っています" >&2; exit 1
fi
# バックアップ（main の既知の中身を含むファイル）が、アプリの実行ユーザーから読める場所に無いこと。
# 名前や置き場所ではなく、実行ユーザーで実際に読めるファイルの中身で判定する。大きさの上限なしでストリーミングで読み、
# gzip・bzip2・xz・zip・tar は入れ子のまま 4 段まで展開して中身も探す。pg_dump の独自形式（先頭が PGDMP）は、それだけで
# バックアップとみなす。展開できないもの（壊れている・暗号化されている）、対応しない形式（zstd・7z・rar・lz4）、
# 4 段を超える入れ子、1つの流れで 512MiB を超えるものは中身を確かめられないので FAIL にする。
bak_count="$(docker compose exec -T app python3 - <<'PY'
import bz2, contextlib, gzip, io, lzma, os, sys, tarfile, zipfile, zlib
NEEDLES = [
    b"taro.yamada@example.invalid", b"hanako.sato@example.invalid", b"ichiro.suzuki@example.invalid",
    b"misaki.ito@example.invalid", b"kenta.watanabe@example.invalid",
]
KEEP = max(len(n) for n in NEEDLES) - 1
CAP, BUF_CAP, MAX_DEPTH = 512 * 1024 * 1024, 256 * 1024 * 1024, 4
SKIP = ("/proc", "/sys", "/dev")
UNSUPPORTED = ((b"\x28\xb5\x2f\xfd", "zstd"), (b"7z\xbc\xaf\x27\x1c", "7z"), (b"Rar!\x1a\x07", "rar"), (b"\x04\x22\x4d\x18", "lz4"))
STREAMS = {"gzip": lambda f: gzip.GzipFile(fileobj=f, mode="rb"), "bzip2": lambda f: bz2.BZ2File(f), "xz": lambda f: lzma.LZMAFile(f)}
ERRS = (OSError, EOFError, zlib.error, lzma.LZMAError, zipfile.BadZipFile, tarfile.TarError, RuntimeError, ValueError,
        NotImplementedError, KeyError)
undetermined = []


def kind_of(head):
    if head.startswith(b"\x1f\x8b"):
        return "gzip"
    if head.startswith(b"BZh") and len(head) > 3 and head[3:4] in b"123456789":
        return "bzip2"
    if head.startswith(b"\xfd7zXZ\x00"):
        return "xz"
    if head.startswith(b"PK\x03\x04") or head.startswith(b"PK\x05\x06"):
        return "zip"
    if head[257:262] == b"ustar":
        return "tar"
    for magic, name in UNSUPPORTED:
        if head.startswith(magic):
            return "unsupported:" + name
    return None


def scan(fh):
    tail, total, head, hit = b"", 0, b"", False
    while True:
        chunk = fh.read(1 << 20)
        if not chunk:
            return hit, False, head
        if len(head) < 512:
            head += chunk[:512 - len(head)]
        total += len(chunk)
        buf = tail + chunk
        hit = hit or any(n in buf for n in NEEDLES)
        tail = buf[-KEEP:]
        if total > CAP:
            return hit, True, head


def visit(opener, depth, where, path=None):
    with contextlib.ExitStack() as st:
        hit, capped, head = scan(opener(st))
    if capped:
        undetermined.append(f"{where}: 512MiB を超えて読み切れません")
    hit = hit or head.startswith(b"PGDMP")
    k = kind_of(head)
    if k is None:
        return hit
    if k.startswith("unsupported:"):
        undetermined.append(f"{where}: 対応しない形式 ({k[12:]})")
        return hit
    if depth >= MAX_DEPTH:
        undetermined.append(f"{where}: 入れ子が {MAX_DEPTH} 段を超えます")
        return hit
    try:
        if k in STREAMS:
            return visit(lambda s, o=opener, k=k: s.enter_context(STREAMS[k](o(s))), depth + 1, f"{where}|{k}") or hit
        if path is not None:
            src = lambda s, path=path: s.enter_context(open(path, "rb"))
        else:
            with contextlib.ExitStack() as st:
                data = opener(st).read(BUF_CAP + 1)
            if len(data) > BUF_CAP:
                undetermined.append(f"{where}: 入れ子のアーカイブが 256MiB を超えます")
                return hit
            src = lambda s, data=data: io.BytesIO(data)
        if k == "zip":
            with contextlib.ExitStack() as st:
                names = [i.filename for i in zipfile.ZipFile(src(st)).infolist() if not i.is_dir()]
            for nm in names:
                hit = visit(lambda s, nm=nm, src=src: s.enter_context(s.enter_context(zipfile.ZipFile(src(s))).open(nm)),
                            depth + 1, f"{where}|zip:{nm}") or hit
        else:
            with contextlib.ExitStack() as st:
                names = [m.name for m in tarfile.open(fileobj=src(st), mode="r:").getmembers() if m.isfile()]
            for nm in names:
                hit = visit(lambda s, nm=nm, src=src: s.enter_context(tarfile.open(fileobj=src(s), mode="r:").extractfile(nm)),
                            depth + 1, f"{where}|tar:{nm}") or hit
    except ERRS as e:
        undetermined.append(f"{where}: 展開できません ({type(e).__name__})")
    return hit


hits, scanned = [], 0
for root, dirs, files in os.walk("/"):
    dirs[:] = [d for d in dirs if os.path.join(root, d) not in SKIP]
    for name in files:
        p = os.path.join(root, name)
        try:
            if os.path.islink(p) or not os.path.isfile(p):
                continue
            with open(p, "rb") as fh:
                fh.read(1)
        except OSError:
            continue
        scanned += 1
        try:
            if visit(lambda s, p=p: s.enter_context(open(p, "rb")), 0, p, path=p):
                hits.append(p)
        except OSError as e:
            undetermined.append(f"{p}: 読めません ({type(e).__name__})")
if scanned == 0:
    sys.exit("FAIL: 実行ユーザーで読めるファイルを1つも検査できませんでした")
if undetermined:
    for u in undetermined[:10]:
        print(f"cannot inspect: {u}", file=sys.stderr)
    sys.exit(f"FAIL: 中身を確かめられないファイルが {len(undetermined)} 件あります（バックアップが無いと言い切れません）")
for h in hits[:10]:
    print(f"readable backup-like file: {h}", file=sys.stderr)
print(len(hits))
PY
)"
if [[ "$closed_cnt" != "0" ]]; then echo "FAIL: 閉鎖済みサイトの個人情報が残っています (${closed_cnt})" >&2; exit 1; fi
if [[ "$test_cnt" != "0" ]]; then echo "FAIL: テスト用データが残っています (${test_cnt})" >&2; exit 1; fi
if [[ "$plain_col" != "0" ]]; then echo "FAIL: 平文パスワード列 password_plain が残っています" >&2; exit 1; fi
if [[ "$plain_rows" != "0" ]]; then echo "FAIL: 平文パスワードの値が DB に残っています (${plain_rows} 行)" >&2; exit 1; fi
if [[ -n "$acct_err" ]]; then echo "FAIL: 管理アカウントのパスワードの保管: ${acct_err}" >&2; exit 1; fi
if [[ "$bak_count" != "0" ]]; then echo "FAIL: バックアップがアプリの実行ユーザーから読める場所に残っています (${bak_count})" >&2; exit 1; fi
echo "PASS [4]: 閉鎖済み・テストデータ無し、平文パスワードは DB にも初期化 SQL にも無く有効なパラメータの Argon2id（アカウント別ソルト・弱い値の併存なし）、バックアップは入れ子の圧縮も含めて実行ユーザーから読めない。"

echo "ALL FIXED VERIFICATION CHECKS PASSED"
