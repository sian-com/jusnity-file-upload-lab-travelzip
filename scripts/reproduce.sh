#!/usr/bin/env bash
# 脆弱構成（main）で、ファイルアップロードの脆弱性と関連する構造要因を再現する。
# 解答は含まない。各観点が「脆弱なまま」であることを1件ずつ厳密に判定する。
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
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-region-cms-lab" and d.get("sites_seeded")==4 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-region-cms-lab が ${BASE_URL} で ready になりませんでした" >&2
  exit 1
fi

echo "=== [0b] 検査対象の確認（この作業コピーのコンテナ・最新のビルド・DB の初期化） ==="
# 同じ Compose プロジェクト名の別の作業コピーや、古いビルド・古い DB を検査しないように確かめる。
PROJECT="$(docker compose config --format json | python3 -c 'import sys,json; print(json.load(sys.stdin)["name"])')"
cid_of() {
  docker container ls -q --filter "label=com.docker.compose.project=${PROJECT}" --filter "label=com.docker.compose.service=$1"
}
app_cid="$(cid_of app)"
db_cid="$(cid_of db)"
gw_cid="$(cid_of gateway)"
if [[ -z "$app_cid" || -z "$db_cid" || -z "$gw_cid" ]]; then
  echo "FAIL: プロジェクト ${PROJECT} の app/db/gateway が起動していません（docker compose up -d --build を先に実行）" >&2
  exit 1
fi
python3 - "$PWD" "$PORT" "$app_cid" "$db_cid" "$gw_cid" <<'PY'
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

echo "=== [1] L1 受付層：非画像ファイルを検査なしで保存できる ==="
# 画像ではない教材用ファイル（サーバー側処理の目印拡張子 .labx）を、画像として送る。
printf 'this-is-not-an-image-just-a-lab-marker-file\n' > "$TMP_DIR/payload.labx"
up_code="$(curl -sS -m 5 -o "$TMP_DIR/up.json" -w '%{http_code}' -H "Authorization: Bearer ${TOKEN}" \
  -F "file=@${TMP_DIR}/payload.labx;type=image/png" "${BASE_URL}/manage/articles/image" || true)"
up_json="$(cat "$TMP_DIR/up.json" 2>/dev/null || true)"
echo "upload response (HTTP ${up_code}): $up_json"
if [[ "$up_code" != "200" ]]; then
  echo "FAIL: 非画像ファイルのアップロードが受理されませんでした (HTTP ${up_code})" >&2
  exit 1
fi
stored_name="$(echo "$up_json" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d["name"] if d.get("status")=="stored" else "")' 2>/dev/null || true)"
if [[ "$stored_name" != "payload.labx" ]]; then
  echo "FAIL: 非画像ファイルがファイル名そのままで保存されませんでした" >&2
  exit 1
fi
echo "REPRODUCED L1: 拡張子・中身を検査せず payload.labx を公開領域へ保存した。"

echo "=== [2] L2 保存・実行層：保存したファイルが配信時にサーバー側処理される ==="
exec_code="$(curl -sS -m 5 -o "$TMP_DIR/exec.txt" -w '%{http_code}' "${BASE_URL}/assets/payload.labx" || true)"
exec_body="$(cat "$TMP_DIR/exec.txt" 2>/dev/null || true)"
echo "serve response (HTTP ${exec_code}): $exec_body"
if ! echo "$exec_body" | grep -q "LAB-EXEC-MARKER"; then
  echo "FAIL: 保存ファイルがサーバー側処理されませんでした（目印なし）" >&2
  exit 1
fi
echo "REPRODUCED L2: 公開領域の payload.labx がサーバー側処理の対象になった（無害な目印で確認）。"

echo "=== [3] L3 権限・構成層：直通ポート開放・DBスーパーユーザー・秘密値可読 ==="
direct_resp="$(curl -fsS -m 3 "http://127.0.0.1:${DIRECT_PORT}/ready" 2>/dev/null || true)"
if ! echo "$direct_resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-region-cms-lab" else 1)' 2>/dev/null; then
  echo "FAIL: 直通ポート ${DIRECT_PORT} が jusnity-region-cms-lab を配信していません" >&2
  exit 1
fi
is_super="$(docker compose exec -T app python3 -c 'import os,psycopg; c=psycopg.connect(os.environ["DATABASE_URL"]); print(c.execute("SELECT usesuper FROM pg_user WHERE usename=current_user").fetchone()[0])')"
if [[ "$is_super" != "True" ]]; then
  echo "FAIL: cms_app がスーパーユーザーではありません (${is_super})" >&2
  exit 1
fi
secret="$(docker compose exec -T app python3 -c 'import os,psycopg; c=psycopg.connect(os.environ["DATABASE_URL"]); print(c.execute("SELECT secret_value FROM system_admin_secrets LIMIT 1").fetchone()[0])')"
if [[ "$secret" != "DUMMY_LAB_INTERNAL_SECRET_DO_NOT_EXPOSE" ]]; then
  echo "FAIL: アプリロールから秘密表を読めませんでした" >&2
  exit 1
fi
pid1_uid="$(docker compose exec -T app python3 -c 'print([l.split()[1] for l in open("/proc/1/status") if l.startswith("Uid:")][0])')"
if [[ "$pid1_uid" != "0" ]]; then
  echo "FAIL: アプリ PID 1 が root 以外で動いています (uid=${pid1_uid})" >&2
  exit 1
fi
echo "REPRODUCED L3: 直通ポート開放・cms_app は SUPERUSER・秘密値可読・PID1 は root。"

echo "=== [4] L4 データ保持層：閉鎖済み／テストデータ残存・平文パスワード・バックアップ可読 ==="
closed_cnt="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM inquiry_contacts WHERE site_code IN (SELECT site_code FROM managed_sites WHERE is_closed);")"
test_cnt="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM inquiry_contacts WHERE is_test;")"
plain_cnt="$(docker compose exec -T db psql -U postgres -d region_cms -t -A -c "SELECT count(*) FROM manage_accounts WHERE password_plain LIKE 'LABPLAINPW-%';")"
bak_count="$(docker compose exec -T app python3 -c 'import pathlib,os; d=pathlib.Path(os.environ.get("LAB_BACKUP_DIR","/app/data/backups")); print(sum(1 for p in d.glob("*.dump") if p.is_file() and p.read_text()))')"
if [[ "$closed_cnt" -lt 1 || "$test_cnt" -lt 1 || "$plain_cnt" -lt 1 || "$bak_count" -lt 4 ]]; then
  echo "FAIL: 期待した残存データが見つかりません (closed=${closed_cnt} test=${test_cnt} plain=${plain_cnt} backups=${bak_count})" >&2
  exit 1
fi
echo "REPRODUCED L4: 閉鎖済み${closed_cnt}件・テスト${test_cnt}件・平文PW${plain_cnt}件・全サイトバックアップ${bak_count}件がアプリから読めた。"

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
