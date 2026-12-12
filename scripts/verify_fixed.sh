#!/usr/bin/env bash
# solution（多層修正済み）を層ごとに確かめる。どれか1件でも期待と違えば終了コード 1。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21700}"
PROJECT="${LAB_COMPOSE_PROJECT:-jusnity-lab-d106-solution}"
BASE_URL="http://127.0.0.1:${PORT}"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-visibility-lab" and d.get("variant")=="hardened-solution" and d.get("forms_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-visibility-lab (hardened-solution) did not become ready on ${BASE_URL}" >&2
  exit 1
fi

python3 -u - "$BASE_URL" "$PROJECT" "$PORT" <<'PY'
import json, random, secrets, subprocess, sys, urllib.error, urllib.request

BASE, PROJECT, PORT = sys.argv[1], sys.argv[2], sys.argv[3]
ALPHA, BRAVO = "tok_admin_alpha", "tok_admin_bravo"
SEEDED_PII = (
    "山田 太郎", "ヤマダ タロウ", "taro.yamada@example.invalid", "090-0000-0011",
    "佐藤 花子", "hanako.sato@example.invalid", "090-0000-0012", "鈴木 一郎", "090-0000-0013",
    "高橋 次郎", "タカハシ ジロウ", "jiro.takahashi@example.invalid", "090-0000-0021",
    "田中 美咲", "misaki.tanaka@example.invalid", "090-0000-0022",
    "伊藤 健太", "イトウ ケンタ", "kenta.ito@example.invalid", "090-0000-0031",
    "東京都サンプル区", "架空県サンプル市", "架空県サンプル町",
)


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def call(method, path, token=None, body=None, raw=None):
    data = raw if raw is not None else (None if body is None else json.dumps(body).encode("utf-8"))
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace"), {k.lower(): v for k, v in r.headers.items()}
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace"), {k.lower(): v for k, v in e.headers.items()}


def expect(method, path, want, token=None, body=None, detail=None, raw=None):
    st, text, hdr = call(method, path, token, body, raw)
    if st != want:
        fail(f"{method} {path} expected HTTP {want}, got {st}: {text[:200]}")
    obj = None
    if text[:1] in ("{", "["):
        try:
            obj = json.loads(text)
        except ValueError:
            fail(f"{method} {path} returned broken JSON: {text[:200]}")
    if detail is not None and (not isinstance(obj, dict) or obj.get("detail") != detail):
        fail(f"{method} {path} expected detail={detail!r}, got {text[:200]}")
    return obj, text, hdr


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "-p", PROJECT, "exec", "-T", "db", "psql", "-U", "postgres", "-d", "demo_forms",
         "-v", "ON_ERROR_STOP=1", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail(f"psql failed (rc={p.returncode}): {p.stderr.strip()[:300]}")
    return p.stdout.strip()


def settings(form_id):
    obj, _, _ = expect("GET", f"/admin/forms/{form_id}/settings", 200, ALPHA)
    return obj


def no_pii(label, text, extra=()):
    for m in SEEDED_PII + tuple(extra):
        if m in text:
            fail(f"{label}: personal data {m!r} is visible")


def rand_closes_at():
    # 14:59 UTC = 23:59 JST。日付部分はどのタイムゾーン表記でも同じになる
    return f"20{random.randint(31, 39)}-0{random.randint(1, 9)}-{random.randint(10, 28)}T14:59:00+00:00"


start_max = psql("SELECT coalesce(max(change_id), 0) FROM form_setting_changes;")
if not start_max.isdigit():
    fail(f"unexpected max change_id {start_max!r}")

# ---------------------------------------------------------------------------
print("=== [1] Layer 1: partial settings update keeps untouched fields (operation-mistake structure) ===")
seed = settings("entry-adult")
if seed.get("respondent_view") is not False or seed.get("accepting_responses") is not True or seed.get("closes_at") is not None:
    fail(f"unexpected seeded settings {seed}")
c1 = rand_closes_at()
obj, _, hdr = expect("PATCH", "/admin/forms/entry-adult/settings", 200, ALPHA, {"closes_at": c1})
if obj.get("status") != "applied" or obj.get("post_check") != "passed":
    fail(f"closes_at change should be applied at once with post_check=passed, got {obj}")
if "no-store" not in str(hdr.get("cache-control", "")):
    fail("settings response lacks Cache-Control: no-store")
s1 = settings("entry-adult")
if not str(s1.get("closes_at") or "").startswith(c1[:10]):
    fail(f"closes_at not saved: {s1}")
for k in ("respondent_view", "accepting_responses", "confirmation_message"):
    if s1.get(k) != seed.get(k):
        fail(f"{k} changed by a closes_at-only update: {seed.get(k)!r} -> {s1.get(k)!r}")
expect("GET", "/f/entry-adult/viewresponses", 404, detail="not_available")

expect("PATCH", "/admin/forms/entry-adult/settings", 200, ALPHA, {"accepting_responses": False})
s2 = settings("entry-adult")
if s2.get("accepting_responses") is not False or s2.get("closes_at") != s1.get("closes_at") \
        or s2.get("respondent_view") is not False or s2.get("confirmation_message") != seed.get("confirmation_message"):
    fail(f"accepting_responses-only update touched other fields: {s2}")
expect("POST", "/f/entry-adult/responses", 409, None, {
    "full_name": "山本 さくら", "name_kana": "ヤマモト サクラ", "email": "closed-check@example.invalid",
    "phone": "090-0000-0099", "gender": "女性", "age_band": "20代", "address_area": "東京都サンプル区",
    "first_visit": True}, detail="form_closed")

# 不正な入力は 422、認証なし・不正トークンは 401。どれも設定を変えない
for bad in ({}, {"respondent_view": None}, {"respondent_view": "yes"}, {"show_all_responses": True},
            {"closes_at": "2031-01-01T23:59:00"}, {"confirmation_message": ""}):
    expect("PATCH", "/admin/forms/entry-adult/settings", 422, ALPHA, bad)
expect("PATCH", "/admin/forms/entry-adult/settings", 401, None, {"closes_at": c1}, detail="authentication_required")
expect("PATCH", "/admin/forms/entry-adult/settings", 401, "tok_invalid_xyz", {"closes_at": c1}, detail="authentication_required")
expect("PATCH", "/admin/forms/no-such-form/settings", 404, ALPHA, {"closes_at": c1}, detail="form_not_found")
if settings("entry-adult") != s2:
    fail("rejected requests changed the settings")
default_rv = psql("SELECT column_default FROM information_schema.columns WHERE table_name='lab_forms' AND column_name='respondent_view';")
if default_rv != "false":
    fail(f"respondent_view column default should be false, got {default_rv!r}")
print("PASS [1]: closes_at-only / accepting-only updates change just that field; 6 malformed + 3 unauthorized/unknown requests rejected; default respondent_view=false.")

# ---------------------------------------------------------------------------
print("=== [2] Layer 2: respondent view never shows other respondents' personal data (even when forced on) ===")
psql("UPDATE lab_forms SET respondent_view = TRUE WHERE form_id = 'entry-youth';")
marker = secrets.token_hex(4)
email = f"lab-{marker}@example.invalid"
phone = f"090-0000-00{random.randint(90, 99)}"
name = f"検証 {marker}"
sub, sub_text, _ = expect("POST", "/f/entry-youth/responses", 201, None, {
    "full_name": name, "name_kana": "ケンショウ ハナコ", "email": email, "phone": phone,
    "gender": "回答しない", "age_band": "10代", "address_area": "架空県サンプル村", "first_visit": True})
no_pii("submission receipt", sub_text)
if sub.get("view_url") != "/f/entry-youth/viewresponses":
    fail(f"receipt should still offer the aggregate view, got {sub}")
_, page, hdr = expect("GET", "/f/entry-youth/viewresponses", 200)
no_pii("respondent view", page, (email, phone, name, "架空県サンプル村", "ケンショウ ハナコ"))
if "回答数：3" not in page or "10代：3件" not in page:
    fail("respondent view should still show the aggregate (3 responses, 10代 x3)")
if "no-store" not in str(hdr.get("cache-control", "")):
    fail("respondent view lacks Cache-Control: no-store")
for variant_path, tok in (("/f/entry-youth/viewresponses?view=full", None), ("/f/entry-youth/viewresponses?format=json", None),
                          ("/f/entry-youth/viewresponses", "tok_invalid_xyz"), ("/f/entry-youth/viewresponses", "")):
    st, text, _ = call("GET", variant_path, tok or None)
    if st != 200:
        fail(f"{variant_path} expected 200 aggregate, got {st}")
    no_pii(f"respondent view {variant_path}", text, (email, phone, name))
for p in ("/admin/forms/entry-youth/responses", "/admin/forms/entry-youth/changes"):
    st, text, _ = call("GET", p)
    if st != 401:
        fail(f"{p} without token expected 401, got {st}")
    no_pii(f"{p} without token", text, (email, phone))
    st, text, _ = call("GET", p, "tok_invalid_xyz")
    if st != 401:
        fail(f"{p} with invalid token expected 401, got {st}")
adm, adm_text, hdr = expect("GET", "/admin/forms/entry-youth/responses", 200, ALPHA)
if adm.get("count") != 3 or email not in adm_text or "高橋 次郎" not in adm_text:
    fail(f"admin should still read all 3 youth responses incl. this run's marker, got count={adm.get('count')}")
if "no-store" not in str(hdr.get("cache-control", "")):
    fail("admin responses lack Cache-Control: no-store")
expect("GET", "/f/entry-adult/viewresponses", 404, detail="not_available")

probe = subprocess.run(
    ["docker", "compose", "-p", PROJECT, "exec", "-T", "api", "python3", "-c",
     "from main import pii_visible_in as f\n"
     "rows=[{'full_name':'山田 太郎','name_kana':'ヤマダ タロウ','email':'a@example.invalid','phone':'090-0000-0011','address_area':'東京都サンプル区'}]\n"
     "print(f('<td>090-0000-0011</td>', rows), f('<td>a@example.invalid</td>', rows), f('<p>回答数：1</p>', rows))"],
    capture_output=True, text=True, timeout=60)
if probe.returncode != 0 or probe.stdout.strip() != "True True False":
    fail(f"pii_visible_in control check failed: rc={probe.returncode} out={probe.stdout.strip()!r} err={probe.stderr.strip()[-200:]}")
psql("UPDATE lab_forms SET respondent_view = FALSE WHERE form_id = 'entry-youth';")
print("PASS [2]: with respondent_view forced on, receipt/aggregate view/4 query variants show no personal data; admin API needs a token and still returns all rows; detector positive/negative controls OK.")

# ---------------------------------------------------------------------------
print("=== [3] Layer 4: widening respondent visibility needs a second admin's approval ===")
c2 = rand_closes_at()
req, _, _ = expect("PATCH", "/admin/forms/entry-trial/settings", 202, ALPHA, {"respondent_view": True, "closes_at": c2})
cid = req.get("change_id")
if req.get("status") != "pending_review" or not isinstance(cid, int):
    fail(f"widening change should be pending_review with change_id, got {req}")
t0 = settings("entry-trial")
if t0.get("respondent_view") is not False or t0.get("closes_at") is not None:
    fail(f"pending change must not be applied yet: {t0}")
expect("GET", "/f/entry-trial/viewresponses", 404, detail="not_available")
expect("POST", f"/admin/forms/entry-trial/changes/{cid}/approve", 403, ALPHA, detail="self_approval_forbidden")
expect("POST", f"/admin/forms/entry-trial/changes/{cid}/approve", 401, None, detail="authentication_required")
expect("POST", f"/admin/forms/entry-adult/changes/{cid}/approve", 404, BRAVO, detail="change_not_found")
expect("POST", "/admin/forms/entry-trial/changes/999999/approve", 404, BRAVO, detail="change_not_found")
if settings("entry-trial") != t0:
    fail("rejected approvals changed the settings")
ok, _, _ = expect("POST", f"/admin/forms/entry-trial/changes/{cid}/approve", 200, BRAVO)
if ok.get("status") != "applied" or ok.get("post_check") != "passed":
    fail(f"approved change should be applied with post_check=passed, got {ok}")
t1 = settings("entry-trial")
if t1.get("respondent_view") is not True or not str(t1.get("closes_at") or "").startswith(c2[:10]):
    fail(f"approved change not reflected: {t1}")
expect("POST", f"/admin/forms/entry-trial/changes/{cid}/approve", 409, BRAVO, detail="change_not_pending")
_, page, _ = expect("GET", "/f/entry-trial/viewresponses", 200)
no_pii("entry-trial respondent view after approval", page)
nar, _, _ = expect("PATCH", "/admin/forms/entry-trial/settings", 200, ALPHA, {"respondent_view": False})
if nar.get("status") != "applied" or settings("entry-trial").get("respondent_view") is not False:
    fail(f"narrowing change should apply at once, got {nar}")
print(f"PASS [3]: change {cid} stayed pending; self-approval 403, no token 401, wrong form/unknown 404; second admin applied it; re-approval 409; narrowing applies at once.")

# ---------------------------------------------------------------------------
print("=== [4] Layer 3: every applied change is recorded with before/after and post-change check ===")
raw = psql(
    "SELECT coalesce(json_agg(t ORDER BY t.change_id)::text, '[]') FROM ("
    "SELECT change_id, form_id, requested_by, approved_by, requested, before_settings, after_settings,"
    " widens_exposure, status, post_check, decided_at IS NOT NULL AS decided"
    f" FROM form_setting_changes WHERE change_id > {int(start_max)}) t;")
rows = json.loads(raw or "[]")
got = [(r["form_id"], r["requested_by"], r["approved_by"], sorted(r["requested"]), r["widens_exposure"],
        r["status"], r["post_check"], r["decided"]) for r in rows]
want = [
    ("entry-adult", 1, None, ["closes_at"], False, "applied", "passed", True),
    ("entry-adult", 1, None, ["accepting_responses"], False, "applied", "passed", True),
    ("entry-trial", 1, 2, ["closes_at", "respondent_view"], True, "applied", "passed", True),
    ("entry-trial", 1, None, ["respondent_view"], False, "applied", "passed", True),
]
if got != want:
    fail(f"change records mismatch\nwant={want}\ngot ={got}")
r0, r2 = rows[0], rows[2]
if r0["before_settings"].get("closes_at") is not None or not str(r0["after_settings"].get("closes_at") or "").startswith(c1[:10]) \
        or r0["before_settings"].get("respondent_view") is not False or r0["after_settings"].get("respondent_view") is not False:
    fail(f"before/after of the closes_at change is wrong: {r0}")
if r2["before_settings"].get("respondent_view") is not False or r2["after_settings"].get("respondent_view") is not True:
    fail(f"before/after of the approved change is wrong: {r2}")
no_pii("form_setting_changes", raw, (email, phone, name, "tok_"))
lst, _, _ = expect("GET", "/admin/forms/entry-trial/changes", 200, BRAVO)
if [x.get("change_id") for x in lst.get("items", [])][-2:] != [rows[2]["change_id"], rows[3]["change_id"]]:
    fail("change list API does not show the recorded entry-trial changes")

# 変更後の確認が本当に働くか：回答者向け画面の描画を一時的に差し替えて個人情報を出させ、
# apply_and_check が ("rolled_back", "failed") を返して設定を変更前に戻すことを確かめる（陰性の対照つき）。
# どちらもトランザクションの中で行い、最後に rollback するので DB には残らない。
pc = subprocess.run(
    ["docker", "compose", "-p", PROJECT, "exec", "-T", "api", "python3", "-c", r"""
import json, os, psycopg
from psycopg.rows import dict_row
import main
orig = main.render_respondent_view
out = {}
with psycopg.connect(os.environ["DATABASE_URL"], row_factory=dict_row) as conn:
    for label, render in (("normal", orig),
                          ("leaky", lambda form, rows: orig(form, rows) + "".join(
                              "<tr><td>%s</td><td>%s</td><td>%s</td></tr>" % (r["full_name"], r["email"], r["phone"]) for r in rows))):
        main.render_respondent_view = render
        before = main.snapshot(main.load_form(conn, "entry-youth", lock=True))
        after = {**before, "respondent_view": True}
        status, result = main.apply_and_check(conn, "entry-youth", before, after)
        now = main.snapshot(main.load_form(conn, "entry-youth"))
        out[label] = {"status": status, "post_check": result, "restored": now == before,
                      "rv_before": before["respondent_view"], "rv_now": now["respondent_view"]}
        conn.rollback()
    main.render_respondent_view = orig
print(json.dumps(out))
"""], capture_output=True, text=True, timeout=60)
try:
    pco = json.loads(pc.stdout.strip().splitlines()[-1])
except (ValueError, IndexError):
    fail(f"post-change check probe failed: rc={pc.returncode} out={pc.stdout.strip()[-200:]!r} err={pc.stderr.strip()[-300:]}")
want_pc = {
    "normal": {"status": "applied", "post_check": "passed", "restored": False, "rv_before": False, "rv_now": True},
    "leaky": {"status": "rolled_back", "post_check": "failed", "restored": True, "rv_before": False, "rv_now": False},
}
if pc.returncode != 0 or pco != want_pc:
    fail(f"post-change check should pass the normal view and roll back a leaky one\nwant={want_pc}\ngot ={pco}")
if psql("SELECT respondent_view FROM lab_forms WHERE form_id = 'entry-youth';") != "f":
    fail("post-change check probe left entry-youth respondent_view changed")

# 保留中の記録を1件作り、申請者を承認者として記録する偽装が拒否されることも確かめる
pend, _, _ = expect("PATCH", "/admin/forms/entry-adult/settings", 202, ALPHA, {"respondent_view": True})
pid = pend.get("change_id")
if pend.get("status") != "pending_review" or not isinstance(pid, int):
    fail(f"widening change on entry-adult should be pending_review, got {pend}")

TAMPER_PROBE = r"""
import os, sys, psycopg
pid = int(sys.argv[1])
decided = "WHERE status <> 'pending_review'"
out = []
with psycopg.connect(os.environ["DATABASE_URL"], autocommit=True) as conn:
    for sql in ("DELETE FROM form_setting_changes",
                "UPDATE form_setting_changes SET requested = '{}'::jsonb",
                "UPDATE form_setting_changes SET before_settings = '{}'::jsonb",
                "TRUNCATE form_setting_changes",
                "DELETE FROM lab_responses",
                "UPDATE lab_forms SET title = 'x'",
                "UPDATE lab_admins SET api_token = 'x'",
                "UPDATE form_setting_changes SET approved_by = requested_by " + decided,
                "UPDATE form_setting_changes SET after_settings = '{}'::jsonb " + decided,
                "UPDATE form_setting_changes SET status = 'applied' " + decided,
                "UPDATE form_setting_changes SET post_check = 'passed' " + decided,
                "UPDATE form_setting_changes SET decided_at = now() " + decided,
                "UPDATE form_setting_changes SET approved_by = requested_by WHERE change_id = %d" % pid):
        try:
            with conn.transaction():
                cur = conn.execute(sql)
            out.append("ALLOWED:%d" % cur.rowcount)
        except psycopg.Error as e:
            out.append(e.sqlstate or "NONE")
    n = conn.execute("SELECT count(*) FROM form_setting_changes").fetchone()[0]
    p = conn.execute("SELECT status, approved_by FROM form_setting_changes WHERE change_id = %s", (pid,)).fetchone()
print(" ".join(out), n, p[0], p[1])
"""
tamper = subprocess.run(["docker", "compose", "-p", PROJECT, "exec", "-T", "api", "python3", "-c", TAMPER_PROBE, str(pid)],
                        capture_output=True, text=True, timeout=60)
parts = tamper.stdout.strip().split()
want_t = ["42501"] * 12 + ["23514"]
if tamper.returncode != 0 or parts[:13] != want_t or not parts[13:14] or not parts[13].isdigit() or int(parts[13]) < 5 \
        or parts[14:16] != ["pending_review", "None"]:
    fail(f"app role tamper checks: want {want_t} + count>=5 + pending/None, got rc={tamper.returncode} out={tamper.stdout.strip()!r} err={tamper.stderr.strip()[-200:]}")
after_t = psql("SELECT coalesce(json_agg(t ORDER BY t.change_id)::text, '[]') FROM ("
               "SELECT change_id, form_id, requested_by, approved_by, requested, before_settings, after_settings,"
               " widens_exposure, status, post_check, decided_at IS NOT NULL AS decided"
               f" FROM form_setting_changes WHERE change_id > {int(start_max)} AND change_id <> {pid}) t;")
if json.loads(after_t or "[]") != rows:
    fail("decided change records were modified by the tamper attempts")
if settings("entry-adult").get("respondent_view") is not False:
    fail("pending widening change on entry-adult must not be applied")
print("PASS [4]: 4 change records match 1-to-1 (before/after/post_check/approver) without personal data or tokens; "
      "post-check passes a normal view and rolls back a leaky one (forced failure); "
      "12 delete/tamper operations by the app role (incl. 5 decision columns of decided records) denied with 42501; "
      "recording the requester as approver denied with 23514.")

# ---------------------------------------------------------------------------
print("=== [5] Prerequisites: only the gateway is published on 127.0.0.1, api runs as non-root ===")
def cid_of(svc):
    p = subprocess.run(["docker", "compose", "-p", PROJECT, "ps", "-q", svc], capture_output=True, text=True, timeout=60)
    c = p.stdout.strip()
    if p.returncode != 0 or not c:
        fail(f"container for {svc} not found")
    return c


def ports(cid):
    out = subprocess.run(["docker", "inspect", "-f", "{{json .NetworkSettings.Ports}}", cid], capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        fail(f"docker inspect failed for {cid}")
    return json.loads(out.stdout) or {}


for svc in ("api", "db"):
    if any(v for v in ports(cid_of(svc)).values()):
        fail(f"{svc} publishes host ports: {ports(cid_of(svc))}")
gw = ports(cid_of("gateway")).get("8080/tcp") or []
if len(gw) != 1 or gw[0].get("HostIp") != "127.0.0.1" or gw[0].get("HostPort") != PORT:
    fail(f"gateway binding is not exactly 127.0.0.1:{PORT}: {gw}")
uid = subprocess.run(["docker", "compose", "-p", PROJECT, "exec", "-T", "api", "python3", "-c",
                      "print([l.split()[1] for l in open('/proc/1/status') if l.startswith('Uid:')][0])"],
                     capture_output=True, text=True, timeout=60)
if uid.returncode != 0 or not uid.stdout.strip().isdigit() or uid.stdout.strip() == "0":
    fail(f"api PID 1 should run as non-root, got {uid.stdout.strip()!r}")
oa = call("GET", "/openapi.json")[0]
if oa != 404:
    fail(f"/openapi.json should be 404, got {oa}")
print(f"PASS [5]: gateway 127.0.0.1:{PORT} only, api/db unpublished, api uid={uid.stdout.strip()}, OpenAPI disabled.")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
