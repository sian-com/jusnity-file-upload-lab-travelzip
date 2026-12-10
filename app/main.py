"""教材用の最小 CMS（修正版 solution）。

ファイルアップロードの脆弱性と関連する構造要因を多層で修正した解答。
- L1 受付：送られたファイル名の拡張子が許可一覧にあること、中身（マジックバイト）が画像で
  あること、拡張子と中身が食い違わないこと、サイズ上限を検査し、保存名はアプリ側で振り直す。
- L2 保存・実行：アプリのコードや公開領域とは別の、実行できない領域（noexec）に保存し、
  配信は固定の画像 Content-Type ＋ X-Content-Type-Options: nosniff で返す。拡張子による
  サーバー側処理の経路は持たない。
- L3/L4 は docker-compose.yml・db/init.sql 側で最小権限・非 root・データ無害化を行う。
"""
import hashlib
import os
import pathlib
import re

import psycopg
from fastapi import FastAPI, File, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse

app = FastAPI(title="lab_region_cms (hardened)", docs_url=None, redoc_url=None, openapi_url=None)

SERVICE_ID = "jusnity-region-cms-lab"
VARIANT = "hardened-solution"
BASE_DIR = pathlib.Path(__file__).resolve().parent
DATABASE_URL = os.environ["DATABASE_URL"]

MANAGE_TOKEN = "demo_manage_token_lab_b2_13"

# アプリのコード（/app）や公開領域の外にある、実行できない領域（compose で tmpfs noexec を
# マウントする）。
UPLOAD_DIR = pathlib.Path(os.environ.get("LAB_UPLOAD_DIR", "/var/lab-uploads"))
UPLOAD_DIR.mkdir(parents=True, exist_ok=True)

MAX_UPLOAD_BYTES = 2 * 1024 * 1024
# 送られたファイル名の拡張子の許可一覧（値は、その拡張子で受け付ける画像の種類）。
ALLOWED_EXTENSIONS = {"png": "png", "jpg": "jpg", "jpeg": "jpg", "gif": "gif", "webp": "webp"}
CONTENT_TYPES = {"png": "image/png", "jpg": "image/jpeg", "gif": "image/gif", "webp": "image/webp"}
STORED_NAME_RE = re.compile(r"^[0-9a-f]{16}\.(png|jpg|gif|webp)$")


def sha256_hex_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def current_manage_session(request: Request) -> bool:
    auth = request.headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        return auth[7:].strip() == MANAGE_TOKEN
    return False


def detect_image_kind(data: bytes) -> str | None:
    """マジックバイトで画像種別を判定する（Content-Type ヘッダは信用しない）。"""
    if data[:8] == b"\x89PNG\r\n\x1a\n":
        return "png"
    if data[:3] == b"\xff\xd8\xff":
        return "jpg"
    if data[:6] in (b"GIF87a", b"GIF89a"):
        return "gif"
    if data[:4] == b"RIFF" and data[8:12] == b"WEBP":
        return "webp"
    return None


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
    data = await file.read()
    if not data:
        return JSONResponse(status_code=422, content={"detail": "empty_file"})
    if len(data) > MAX_UPLOAD_BYTES:
        return JSONResponse(status_code=413, content={"detail": "file_too_large"})
    # L1：送られたファイル名の拡張子が許可一覧に無ければ拒否する。
    ext = pathlib.PurePosixPath(os.path.basename(file.filename or "")).suffix.lower().lstrip(".")
    expected_kind = ALLOWED_EXTENSIONS.get(ext)
    if expected_kind is None:
        return JSONResponse(status_code=415, content={"detail": "extension_not_allowed"})
    # L1：Content-Type ヘッダは信用せず、中身（マジックバイト）で画像かどうかを判定する。
    # 拡張子と中身が食い違うものも拒否する。保存名は送られた名前を使わずアプリ側で振り直す。
    kind = detect_image_kind(data)
    if kind is None:
        return JSONResponse(status_code=415, content={"detail": "unsupported_media_type"})
    if kind != expected_kind:
        return JSONResponse(status_code=415, content={"detail": "extension_content_mismatch"})
    new_name = f"{sha256_hex_bytes(data)[:16]}.{kind}"
    (UPLOAD_DIR / new_name).write_bytes(data)
    return {"status": "stored", "name": new_name, "url": f"/assets/{new_name}"}


@app.get("/assets/{name}")
def serve_asset(name: str):
    # L2：アプリが振り直した画像名だけを、固定の画像 Content-Type と nosniff で配信する。
    # サーバー側処理（実行）の経路は持たない。
    safe = os.path.basename(name)
    if not STORED_NAME_RE.match(safe):
        return JSONResponse(status_code=404, content={"error": "not_found"})
    path = UPLOAD_DIR / safe
    if not path.is_file():
        return JSONResponse(status_code=404, content={"error": "not_found"})
    ext = safe.rsplit(".", 1)[1]
    return FileResponse(
        path,
        media_type=CONTENT_TYPES[ext],
        headers={"X-Content-Type-Options": "nosniff", "Cache-Control": "no-store"},
    )
