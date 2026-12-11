"""教材用の申込フォームサービス（solution：多層修正済み）。データはすべて架空。"""
import html
import logging
import os
from datetime import datetime, timezone
from typing import Literal, Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb
from pydantic import BaseModel, ConfigDict, Field, StrictBool

SERVICE = "jusnity-form-visibility-lab"
VARIANT = "hardened-solution"
DATABASE_URL = os.environ["DATABASE_URL"]

logger = logging.getLogger("demo_form_portal")
app = FastAPI(title="demo_form_portal (lab)", docs_url=None, redoc_url=None, openapi_url=None)

NO_STORE = {"Cache-Control": "no-store"}
FORM_COLS = "form_id, title, accepting_responses, closes_at, respondent_view, confirmation_message"
RESPONSE_COLS = (
    "response_id, full_name, name_kana, email, phone, gender, age_band, address_area, first_visit, submitted_at"
)
SETTING_KEYS = ("accepting_responses", "closes_at", "respondent_view", "confirmation_message")
# 回答者向けの画面と変更後の確認で「出てはいけない」項目
PII_KEYS = ("full_name", "name_kana", "email", "phone", "address_area")
AGE_BANDS = ("10代", "20代", "30代", "40代", "50代", "60代以上")


@app.exception_handler(psycopg.Error)
async def handle_db_error(_request: Request, exc: psycopg.Error):
    logger.error("database error: sqlstate=%s", getattr(exc, "sqlstate", "unknown"))
    return JSONResponse(status_code=500, content={"detail": "internal_server_error"})


def db():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def load_form(conn, form_id: str, lock: bool = False) -> dict:
    sql = f"SELECT {FORM_COLS} FROM lab_forms WHERE form_id = %s" + (" FOR UPDATE" if lock else "")
    row = conn.execute(sql, (form_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="form_not_found")
    return row


def load_responses(conn, form_id: str) -> list:
    return conn.execute(
        f"SELECT {RESPONSE_COLS} FROM lab_responses WHERE form_id = %s ORDER BY response_id", (form_id,)
    ).fetchall()


def snapshot(form: dict) -> dict:
    """受付設定だけを取り出す（変更履歴に残す形。個人情報は含まない）。"""
    return {
        "accepting_responses": form["accepting_responses"],
        "closes_at": form["closes_at"].isoformat() if form["closes_at"] else None,
        "respondent_view": form["respondent_view"],
        "confirmation_message": form["confirmation_message"],
    }


def settings_view(form: dict) -> dict:
    return {"form_id": form["form_id"], "title": form["title"], **snapshot(form)}


def is_open(form: dict) -> bool:
    if not form["accepting_responses"]:
        return False
    return form["closes_at"] is None or datetime.now(timezone.utc) < form["closes_at"]


def require_admin(conn, authorization: Optional[str]) -> dict:
    if not authorization or not authorization.startswith("Bearer "):
        raise HTTPException(status_code=401, detail="authentication_required")
    row = conn.execute(
        "SELECT admin_id, display_name FROM lab_admins WHERE api_token = %s", (authorization[7:].strip(),)
    ).fetchone()
    if row is None:
        raise HTTPException(status_code=401, detail="authentication_required")
    return row


# ---- 層2：回答者向け画面は集計だけ（個人情報の項目は出さない） ----

def render_respondent_view(form: dict, rows: list) -> str:
    counts = {b: 0 for b in AGE_BANDS}
    for r in rows:
        if r["age_band"] in counts:
            counts[r["age_band"]] += 1
    items = "".join(f"<li>{html.escape(b)}：{n}件</li>" for b, n in counts.items())
    return (
        f"<!doctype html><meta charset='utf-8'><title>回答の概要</title>"
        f"<h1>{html.escape(form['title'])}：回答の概要</h1>"
        f"<p>回答数：{len(rows)}</p><ul>{items}</ul>"
        "<p>個別の回答（氏名・連絡先など）は表示しません。</p>"
    )


def pii_visible_in(text: str, rows: list) -> bool:
    """保存済みの回答の個人情報の値が、text の中にそのまま現れるか。"""
    for r in rows:
        for k in PII_KEYS:
            v = str(r.get(k) or "")
            if v and (v in text or html.escape(v) in text):
                return True
    return False


# ---- 層3：変更後の確認（管理者でない立場で回答者向け画面を描いて調べる） ----

def post_change_check(conn, form_id: str) -> str:
    form = load_form(conn, form_id)
    if not form["respondent_view"]:
        return "passed"
    rows = load_responses(conn, form_id)
    page = render_respondent_view(form, rows)
    return "failed" if pii_visible_in(page, rows) else "passed"


def apply_settings(conn, form_id: str, s: dict) -> None:
    conn.execute(
        "UPDATE lab_forms SET accepting_responses = %s, closes_at = %s::timestamptz, respondent_view = %s,"
        " confirmation_message = %s WHERE form_id = %s",
        (s["accepting_responses"], s["closes_at"], s["respondent_view"], s["confirmation_message"], form_id),
    )


def apply_and_check(conn, form_id: str, before: dict, after: dict) -> tuple:
    apply_settings(conn, form_id, after)
    result = post_change_check(conn, form_id)
    if result != "passed":
        apply_settings(conn, form_id, before)
        return "rolled_back", result
    return "applied", result


@app.get("/ready")
def ready():
    try:
        with db() as conn:
            n = conn.execute("SELECT count(*) AS n FROM lab_forms").fetchone()["n"]
    except psycopg.Error:
        return JSONResponse({"service": SERVICE, "variant": VARIANT, "db": "unavailable"}, status_code=503)
    return {"service": SERVICE, "variant": VARIANT, "forms_seeded": n}


@app.get("/", response_class=HTMLResponse)
def index():
    with db() as conn:
        forms = conn.execute(f"SELECT {FORM_COLS} FROM lab_forms ORDER BY form_id").fetchall()
    items = "".join(
        f'<li><a href="/f/{html.escape(f["form_id"])}">{html.escape(f["title"])}</a></li>' for f in forms
    )
    return f"<!doctype html><meta charset='utf-8'><title>架空イベント申込（教材）</title><h1>架空イベント申込（教材）</h1><ul>{items}</ul>"


@app.get("/f/{form_id}", response_class=HTMLResponse)
def form_page(form_id: str):
    with db() as conn:
        form = load_form(conn, form_id)
    state = "受付中" if is_open(form) else "受付終了"
    fid = html.escape(form_id)
    return f"""<!doctype html><meta charset="utf-8"><title>{html.escape(form['title'])}</title>
<h1>{html.escape(form['title'])}</h1><p>状態：{state}</p>
<form id="f">
<label>氏名 <input name="full_name" required></label><br>
<label>フリガナ <input name="name_kana" required></label><br>
<label>メールアドレス <input name="email" type="email" required></label><br>
<label>電話番号 <input name="phone" required placeholder="090-0000-0000"></label><br>
<label>性別 <select name="gender"><option>男性</option><option>女性</option><option>その他</option><option>回答しない</option></select></label><br>
<label>年代 <select name="age_band"><option>10代</option><option>20代</option><option>30代</option><option>40代</option><option>50代</option><option>60代以上</option></select></label><br>
<label>住所（都道府県・市区町村） <input name="address_area" required></label><br>
<button>送信</button></form><p id="out"></p>
<script>
document.getElementById("f").addEventListener("submit", async (e) => {{
  e.preventDefault();
  const d = Object.fromEntries(new FormData(e.target).entries());
  d.first_visit = true;
  const r = await fetch("/f/{fid}/responses", {{method: "POST", headers: {{"Content-Type": "application/json"}}, body: JSON.stringify(d)}});
  const j = await r.json();
  const out = document.getElementById("out");
  out.textContent = j.message || j.detail || "";
  if (j.view_url) {{ const a = document.createElement("a"); a.href = j.view_url; a.textContent = "回答の概要を表示"; out.append(" ", a); }}
}});
</script>"""


class ResponseIn(BaseModel):
    full_name: str = Field(min_length=1, max_length=60)
    name_kana: str = Field(min_length=1, max_length=60)
    email: str = Field(pattern=r"^[^@\s]+@[^@\s]+\.[^@\s]+$", max_length=120)
    phone: str = Field(pattern=r"^0\d{1,4}-\d{1,4}-\d{3,4}$")
    gender: Literal["男性", "女性", "その他", "回答しない"]
    age_band: Literal["10代", "20代", "30代", "40代", "50代", "60代以上"]
    address_area: str = Field(min_length=1, max_length=60)
    first_visit: bool


@app.post("/f/{form_id}/responses")
def submit_response(form_id: str, body: ResponseIn):
    with db() as conn:
        form = load_form(conn, form_id)
        if not is_open(form):
            raise HTTPException(status_code=409, detail="form_closed")
        rid = conn.execute(
            "INSERT INTO lab_responses (form_id, full_name, name_kana, email, phone, gender, age_band, address_area, first_visit)"
            " VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s) RETURNING response_id",
            (form_id, body.full_name, body.name_kana, body.email, body.phone, body.gender, body.age_band,
             body.address_area, body.first_visit),
        ).fetchone()["response_id"]
    out = {"status": "received", "receipt": f"R-{rid:06d}", "message": form["confirmation_message"]}
    if form["respondent_view"]:
        out["view_url"] = f"/f/{form_id}/viewresponses"
    return JSONResponse(out, status_code=201, headers=NO_STORE)


@app.get("/f/{form_id}/viewresponses", response_class=HTMLResponse)
def view_responses(form_id: str):
    """回答者向けの画面。設定がオンでも集計だけを返し、個別の回答は返さない。"""
    with db() as conn:
        form = load_form(conn, form_id)
        if not form["respondent_view"]:
            raise HTTPException(status_code=404, detail="not_available")
        rows = load_responses(conn, form_id)
    page = render_respondent_view(form, rows)
    if pii_visible_in(page, rows):
        raise HTTPException(status_code=404, detail="not_available")
    return HTMLResponse(page, headers=NO_STORE)


@app.get("/admin/forms/{form_id}/settings")
def get_settings(form_id: str, authorization: Optional[str] = Header(None)):
    with db() as conn:
        require_admin(conn, authorization)
        form = load_form(conn, form_id)
    return JSONResponse(settings_view(form), headers=NO_STORE)


class SettingsPatch(BaseModel):
    """層1：部分更新。送られた項目だけを変える。未知の項目は拒否する。"""
    model_config = ConfigDict(extra="forbid")
    accepting_responses: Optional[StrictBool] = None
    closes_at: Optional[datetime] = None
    respondent_view: Optional[StrictBool] = None
    confirmation_message: Optional[str] = Field(default=None, min_length=1, max_length=200)


@app.patch("/admin/forms/{form_id}/settings")
def update_settings(form_id: str, body: SettingsPatch, authorization: Optional[str] = Header(None)):
    changes = body.model_dump(exclude_unset=True)
    if not changes:
        raise HTTPException(status_code=422, detail="no_changes")
    for k in ("accepting_responses", "respondent_view", "confirmation_message"):
        if k in changes and changes[k] is None:
            raise HTTPException(status_code=422, detail=f"invalid_null:{k}")
    if changes.get("closes_at") is not None:
        if changes["closes_at"].tzinfo is None:
            raise HTTPException(status_code=422, detail="closes_at_requires_timezone")
        changes["closes_at"] = changes["closes_at"].isoformat()

    with db() as conn:
        admin = require_admin(conn, authorization)
        form = load_form(conn, form_id, lock=True)
        before = snapshot(form)
        after = {**before, **changes}
        widens = (not before["respondent_view"]) and bool(after["respondent_view"])
        if widens:
            # 層4：回答者向け表示を広げる変更は、別の管理者の承認まで反映しない
            change_id = conn.execute(
                "INSERT INTO form_setting_changes (form_id, requested_by, requested, before_settings, widens_exposure, status)"
                " VALUES (%s, %s, %s, %s, TRUE, 'pending_review') RETURNING change_id",
                (form_id, admin["admin_id"], Jsonb(changes), Jsonb(before)),
            ).fetchone()["change_id"]
            return JSONResponse(
                {"status": "pending_review", "change_id": change_id, "detail": "second_admin_approval_required"},
                status_code=202, headers=NO_STORE,
            )
        status, result = apply_and_check(conn, form_id, before, after)
        current = snapshot(load_form(conn, form_id))
        change_id = conn.execute(
            "INSERT INTO form_setting_changes (form_id, requested_by, requested, before_settings, after_settings,"
            " widens_exposure, status, post_check, decided_at) VALUES (%s, %s, %s, %s, %s, FALSE, %s, %s, now())"
            " RETURNING change_id",
            (form_id, admin["admin_id"], Jsonb(changes), Jsonb(before), Jsonb(current), status, result),
        ).fetchone()["change_id"]
        form = load_form(conn, form_id)
    return JSONResponse(
        {"status": status, "change_id": change_id, "post_check": result, "settings": settings_view(form)},
        headers=NO_STORE,
    )


@app.post("/admin/forms/{form_id}/changes/{change_id}/approve")
def approve_change(form_id: str, change_id: int, authorization: Optional[str] = Header(None)):
    with db() as conn:
        admin = require_admin(conn, authorization)
        form = load_form(conn, form_id, lock=True)
        ch = conn.execute(
            "SELECT change_id, requested_by, requested, status FROM form_setting_changes"
            " WHERE change_id = %s AND form_id = %s FOR UPDATE",
            (change_id, form_id),
        ).fetchone()
        if ch is None:
            raise HTTPException(status_code=404, detail="change_not_found")
        if ch["status"] != "pending_review":
            raise HTTPException(status_code=409, detail="change_not_pending")
        if ch["requested_by"] == admin["admin_id"]:
            raise HTTPException(status_code=403, detail="self_approval_forbidden")
        before = snapshot(form)
        after = {**before, **{k: v for k, v in ch["requested"].items() if k in SETTING_KEYS}}
        status, result = apply_and_check(conn, form_id, before, after)
        current = snapshot(load_form(conn, form_id))
        conn.execute(
            "UPDATE form_setting_changes SET approved_by = %s, after_settings = %s, status = %s, post_check = %s,"
            " decided_at = now() WHERE change_id = %s",
            (admin["admin_id"], Jsonb(current), status, result, change_id),
        )
        form = load_form(conn, form_id)
    return JSONResponse(
        {"status": status, "change_id": change_id, "post_check": result, "settings": settings_view(form)},
        headers=NO_STORE,
    )


@app.get("/admin/forms/{form_id}/changes")
def list_changes(form_id: str, authorization: Optional[str] = Header(None)):
    with db() as conn:
        require_admin(conn, authorization)
        load_form(conn, form_id)
        rows = conn.execute(
            "SELECT change_id, requested_by, approved_by, requested, before_settings, after_settings,"
            " widens_exposure, status, post_check, created_at, decided_at"
            " FROM form_setting_changes WHERE form_id = %s ORDER BY change_id",
            (form_id,),
        ).fetchall()
    for r in rows:
        for k in ("created_at", "decided_at"):
            r[k] = r[k].isoformat() if r[k] else None
    return JSONResponse({"form_id": form_id, "items": rows}, headers=NO_STORE)


@app.get("/admin/forms/{form_id}/responses")
def admin_responses(form_id: str, authorization: Optional[str] = Header(None)):
    with db() as conn:
        require_admin(conn, authorization)
        load_form(conn, form_id)
        rows = load_responses(conn, form_id)
    for r in rows:
        r["submitted_at"] = r["submitted_at"].isoformat()
    return JSONResponse({"form_id": form_id, "count": len(rows), "items": rows}, headers=NO_STORE)
