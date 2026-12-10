"""教材用の最小 CMS（脆弱版 main）。

公式発表（画像アップロード機能の脆弱性を悪用し、不正なプログラムをサーバー上に
設置して実行した、という構造）を、架空データだけのローカル環境で安全に再現する
ための最小アプリ。実在のプログラムやウェブシェルは一切含まず、アップロードされた
ファイルの中身は決して解釈・実行しない。「サーバーに置けたファイルが処理対象に
なってしまう」構造（CWE-434 の環境内自動処理）だけを、固定の無害な目印で示す。
"""
import hashlib
import os
import pathlib

import psycopg
from fastapi import FastAPI, File, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, PlainTextResponse

app = FastAPI(title="lab_region_cms (vulnerable)", docs_url=None, redoc_url=None, openapi_url=None)

SERVICE_ID = "jusnity-region-cms-lab"
VARIANT = "vulnerable-main"
BASE_DIR = pathlib.Path(__file__).resolve().parent
DATABASE_URL = os.environ["DATABASE_URL"]

# 教材用の固定デモ管理トークン（記事編集機能のログイン済み状態を表す。侵入経緯は
# 公式未公表のため、ラボはログイン済みを前提にした設定にしている）。
MANAGE_TOKEN = "demo_manage_token_lab_b2_13"

# 脆弱性（L2 保存・実行層）：アップロード先を、アプリが配信する公開領域の中に置き、
# さらにコードと同じ /app の内側に置いている。
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", str(BASE_DIR / "public" / "assets")))
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)

# 全サイト分のバックアップが、アプリから読める同じ場所にまとめて置かれている（L4）。
BACKUP_DIR = pathlib.Path(os.environ.get("LAB_BACKUP_DIR", str(BASE_DIR / "data" / "backups")))

# サーバーが「実行対象」とみなす拡張子（教材用の目印。実在の言語処理系では実行しない）。
EXECUTABLE_SUFFIX = ".labx"


def sha256_hex_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def current_manage_session(request: Request) -> bool:
    auth = request.headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip() == MANAGE_TOKEN
    return False


def run_server_side_marker(path: pathlib.Path) -> str:
    """教材用の無害な実行の目印。

    ファイルの中身は解釈しない（バイト長と SHA-256 を計算するためだけに読む）。サーバー上の
    処理対象になったことを示すため、固定の文言とファイルのバイト長・SHA-256 だけを返す。OS コマンド実行・eval・
    中身からの分岐は一切行わない。
    """
    data = path.read_bytes()
    return f"LAB-EXEC-MARKER server-side-processed size={len(data)} sha256={sha256_hex_bytes(data)}"


@app.get("/health")
def health():
    return {"status": "ok", "service": SERVICE_ID, "variant": VARIANT}


@app.get("/ready")
def ready():
    sites = 0
    try:
        with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
            with conn.cursor() as cur:
                cur.execute("SELECT count(*) FROM managed_sites")
                sites = cur.fetchone()[0]
    except Exception:
        return JSONResponse(status_code=503, content={"status": "starting", "service": SERVICE_ID})
    return {"status": "ready", "service": SERVICE_ID, "variant": VARIANT, "sites_seeded": sites}


@app.get("/", response_class=HTMLResponse)
def index():
    return (
        "<h1>lab_region_cms</h1>"
        "<p>fictional multi-site tourism CMS (local teaching lab, fictional data only).</p>"
    )


@app.get("/sites/inquiries")
def public_inquiries(site: str = "a"):
    # 公開画面の正常系：公開してよい件名だけを返す（氏名・電話などは返さない想定）。
    with psycopg.connect(DATABASE_URL, autocommit=True) as conn:
        with conn.cursor() as cur:
            cur.execute(
                "SELECT inquiry_id, subject FROM inquiry_contacts WHERE site_code = %s ORDER BY inquiry_id",
                (site,),
            )
            items = [{"inquiry_id": r[0], "subject": r[1]} for r in cur.fetchall()]
    return {"site": site, "items": items}


@app.post("/manage/articles/image")
async def upload_article_image(request: Request, file: UploadFile = File(...)):
    if not current_manage_session(request):
        return JSONResponse(status_code=401, content={"detail": "authentication_required"})
    # 脆弱性（L1 受付層）：拡張子・Content-Type・マジックバイト・サイズを一切検査せず、
    # 送られたファイル名のまま公開領域へ保存する（CWE-434 に当たる構造）。
    data = await file.read()
    name = os.path.basename(file.filename or "")
    if name in ("", ".", ".."):
        name = "upload.bin"
    (UPLOAD_DIR / name).write_bytes(data)
    return {"status": "stored", "name": name, "url": f"/assets/{name}"}


@app.get("/assets/{name}")
def serve_asset(name: str):
    # 脆弱性（L2 保存・実行層）：公開領域に置かれたファイルを配信する際、実行対象の
    # 拡張子であればサーバー側処理（教材用の無害な目印）を走らせてしまう。
    path = UPLOAD_DIR / os.path.basename(name)
    if not path.is_file():
        return JSONResponse(status_code=404, content={"error": "not_found"})
    if path.suffix == EXECUTABLE_SUFFIX:
        return PlainTextResponse(run_server_side_marker(path))
    return FileResponse(path)
