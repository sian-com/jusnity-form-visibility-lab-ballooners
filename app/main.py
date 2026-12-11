"""教材用の申込フォームサービス（main：脆弱性のある構成）。データはすべて架空。"""
import html
import os
from datetime import datetime, timezone
from typing import Literal, Optional

import psycopg
from fastapi import FastAPI, Header, HTTPException
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row
from pydantic import BaseModel, Field

SERVICE = "jusnity-form-visibility-lab"
VARIANT = "vulnerable-main"
DATABASE_URL = os.environ["DATABASE_URL"]

app = FastAPI(title="demo_form_portal (lab)")

FORM_COLS = "form_id, title, accepting_responses, closes_at, respondent_view, confirmation_message"
RESPONSE_COLS = (
    "response_id, full_name, name_kana, email, phone, gender, age_band, address_area, first_visit, submitted_at"
)


def db():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row)


def load_form(conn, form_id: str) -> dict:
    row = conn.execute(f"SELECT {FORM_COLS} FROM lab_forms WHERE form_id = %s", (form_id,)).fetchone()
    if row is None:
        raise HTTPException(status_code=404, detail="form_not_found")
    return row


def settings_view(form: dict) -> dict:
    return {
        "form_id": form["form_id"],
        "title": form["title"],
        "accepting_responses": form["accepting_responses"],
        "closes_at": form["closes_at"].isoformat() if form["closes_at"] else None,
        "respondent_view": form["respondent_view"],
        "confirmation_message": form["confirmation_message"],
    }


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
  if (j.view_url) {{ const a = document.createElement("a"); a.href = j.view_url; a.textContent = "前の回答を表示"; out.append(" ", a); }}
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
    return JSONResponse(out, status_code=201)


@app.get("/f/{form_id}/viewresponses", response_class=HTMLResponse)
def view_responses(form_id: str):
    """回答者向けの「前の回答を表示」画面。設定がオンなら誰でも開ける。"""
    with db() as conn:
        form = load_form(conn, form_id)
        if not form["respondent_view"]:
            raise HTTPException(status_code=404, detail="not_available")
        rows = conn.execute(
            f"SELECT {RESPONSE_COLS} FROM lab_responses WHERE form_id = %s ORDER BY response_id", (form_id,)
        ).fetchall()
    head = "".join(f"<th>{c}</th>" for c in ("氏名", "フリガナ", "メール", "電話", "性別", "年代", "住所"))
    body = "".join(
        "<tr>" + "".join(
            f"<td>{html.escape(str(r[k]))}</td>"
            for k in ("full_name", "name_kana", "email", "phone", "gender", "age_band", "address_area")
        ) + "</tr>"
        for r in rows
    )
    return (
        f"<!doctype html><meta charset='utf-8'><title>回答の一覧</title><h1>{html.escape(form['title'])}：回答の一覧</h1>"
        f"<p>回答数：{len(rows)}</p><table><tr>{head}</tr>{body}</table>"
    )


@app.get("/admin/forms/{form_id}/settings")
def get_settings(form_id: str, authorization: Optional[str] = Header(None)):
    with db() as conn:
        require_admin(conn, authorization)
        form = load_form(conn, form_id)
    return settings_view(form)


class SettingsIn(BaseModel):
    # 管理画面の「受付設定」から送られる項目と、テンプレートの既定値
    accepting_responses: bool = True
    closes_at: Optional[datetime] = None
    respondent_view: bool = True
    confirmation_message: str = Field(default="送信しました。", max_length=200)


@app.patch("/admin/forms/{form_id}/settings")
def update_settings(form_id: str, body: SettingsIn, authorization: Optional[str] = Header(None)):
    with db() as conn:
        require_admin(conn, authorization)
        load_form(conn, form_id)
        new = body.model_dump()
        conn.execute(
            "UPDATE lab_forms SET accepting_responses = %s, closes_at = %s, respondent_view = %s,"
            " confirmation_message = %s WHERE form_id = %s",
            (new["accepting_responses"], new["closes_at"], new["respondent_view"], new["confirmation_message"], form_id),
        )
        form = load_form(conn, form_id)
    return {"status": "applied", "settings": settings_view(form)}


@app.get("/admin/forms/{form_id}/responses")
def admin_responses(form_id: str, authorization: Optional[str] = Header(None)):
    with db() as conn:
        require_admin(conn, authorization)
        load_form(conn, form_id)
        rows = conn.execute(
            f"SELECT {RESPONSE_COLS} FROM lab_responses WHERE form_id = %s ORDER BY response_id", (form_id,)
        ).fetchall()
    for r in rows:
        r["submitted_at"] = r["submitted_at"].isoformat()
    return {"form_id": form_id, "count": len(rows), "items": rows}
