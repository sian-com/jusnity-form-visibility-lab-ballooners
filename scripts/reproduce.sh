#!/usr/bin/env bash
# main（脆弱性のある構成）で、公表された構造を再現する。どれか1件でも期待と違えば終了コード 1。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21700}"
PROJECT="${LAB_COMPOSE_PROJECT:-jusnity-lab-d106-main}"
BASE_URL="http://127.0.0.1:${PORT}"

echo "=== [0] Waiting for service readiness (${BASE_URL}/ready) ==="
ready_ok=0
for _ in $(seq 1 30); do
  resp="$(curl -fsS -m 2 "${BASE_URL}/ready" 2>/dev/null || true)"
  if echo "$resp" | python3 -c 'import sys,json; d=json.load(sys.stdin); sys.exit(0 if d.get("service")=="jusnity-form-visibility-lab" and d.get("forms_seeded")==3 else 1)' 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: jusnity-form-visibility-lab did not become ready on ${BASE_URL}" >&2
  exit 1
fi

python3 - "$BASE_URL" "$PROJECT" <<'PY'
import json, random, secrets, subprocess, sys, urllib.error, urllib.request

BASE, PROJECT = sys.argv[1], sys.argv[2]
ALPHA = "tok_admin_alpha"


def fail(msg):
    print(f"FAIL: {msg}", file=sys.stderr)
    sys.exit(1)


def call(method, path, token=None, body=None):
    data = None if body is None else json.dumps(body).encode("utf-8")
    req = urllib.request.Request(BASE + path, data=data, method=method)
    if data is not None:
        req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", f"Bearer {token}")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status, r.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode("utf-8", "replace")


def get_json(method, path, token=None, body=None, want=200):
    st, text = call(method, path, token, body)
    if st != want:
        fail(f"{method} {path} expected HTTP {want}, got {st}: {text[:200]}")
    try:
        return json.loads(text)
    except ValueError:
        fail(f"{method} {path} did not return JSON: {text[:200]}")


def psql(sql):
    p = subprocess.run(
        ["docker", "compose", "-p", PROJECT, "exec", "-T", "db", "psql", "-U", "postgres", "-d", "demo_forms",
         "-v", "ON_ERROR_STOP=1", "-t", "-A", "-c", sql],
        capture_output=True, text=True, timeout=60,
    )
    if p.returncode != 0:
        fail(f"psql failed (rc={p.returncode}): {p.stderr.strip()[:300]}")
    return p.stdout.strip()


pre_changes = psql("SELECT count(*) FROM form_setting_changes;")
if not pre_changes.isdigit():
    fail(f"unexpected change count {pre_changes!r}")

print("=== [1] Operation mistake: setting only the closing time also turns on respondent_view ===")
before = get_json("GET", "/admin/forms/entry-adult/settings", ALPHA)
if before.get("respondent_view") is not False:
    fail(f"seeded entry-adult should start with respondent_view=false, got {before}")
st, _ = call("GET", "/f/entry-adult/viewresponses")
if st != 404:
    fail(f"respondent view should be closed before the change, got HTTP {st}")

closes_at = f"20{random.randint(31, 39)}-0{random.randint(1, 9)}-{random.randint(10, 28)}T14:59:00+00:00"
patched = get_json("PATCH", "/admin/forms/entry-adult/settings", ALPHA, {"closes_at": closes_at})
after = get_json("GET", "/admin/forms/entry-adult/settings", ALPHA)
if patched.get("status") != "applied":
    fail(f"expected the change to be applied at once, got {patched}")
if after.get("respondent_view") is not True:
    fail(f"expected respondent_view to flip to true, got {after}")
if after.get("confirmation_message") == before.get("confirmation_message"):
    fail("expected confirmation_message to be reset by the same request")
if not str(after.get("closes_at") or "").startswith(closes_at[:10]):
    fail(f"closes_at was not saved: {after.get('closes_at')}")
print(f"REPRODUCED [1]: PATCH {{closes_at}} only -> respondent_view false->true, "
      f"confirmation_message {before['confirmation_message']!r} -> {after['confirmation_message']!r}")

print("=== [2] Exposure: any respondent (no login) can read other respondents' personal data ===")
marker = secrets.token_hex(4)
email = f"lab-{marker}@example.invalid"
sub = get_json("POST", "/f/entry-adult/responses", None, {
    "full_name": "山本 さくら", "name_kana": "ヤマモト サクラ", "email": email,
    "phone": f"090-0000-00{random.randint(90, 99)}", "gender": "女性", "age_band": "20代",
    "address_area": "東京都サンプル区", "first_visit": True,
}, want=201)
if sub.get("view_url") != "/f/entry-adult/viewresponses":
    fail(f"expected the receipt to offer view_url, got {sub}")
st, page = call("GET", sub["view_url"])
if st != 200:
    fail(f"respondent view expected HTTP 200, got {st}")
for m in ("山田 太郎", "ヤマダ タロウ", "taro.yamada@example.invalid", "090-0000-0011", "東京都サンプル区",
          "佐藤 花子", "090-0000-0012", email):
    if m not in page:
        fail(f"expected {m!r} in the respondent view")
print(f"REPRODUCED [2]: respondent view without any login shows names, kana, e-mail, phone and address of all respondents (incl. this run's {email}).")

print("=== [3] No second reviewer: one admin's change that widens visibility takes effect at once ===")
st, _ = call("GET", "/f/entry-trial/viewresponses")
if st != 404:
    fail(f"entry-trial respondent view should start closed, got HTTP {st}")
patched = get_json("PATCH", "/admin/forms/entry-trial/settings", ALPHA, {"respondent_view": True})
if patched.get("status") != "applied" or patched.get("settings", {}).get("respondent_view") is not True:
    fail(f"expected the widening change to be applied at once, got {patched}")
st, page = call("GET", "/f/entry-trial/viewresponses")
if st != 200 or "伊藤 健太" not in page or "090-0000-0031" not in page:
    fail(f"expected entry-trial respondent view to expose 伊藤 健太 immediately, got HTTP {st}")
st, _ = call("POST", "/admin/forms/entry-trial/changes/1/approve", "tok_admin_bravo")
if st not in (404, 405):
    fail(f"main should have no approval step, got HTTP {st}")
print("REPRODUCED [3]: a single admin widened respondent visibility and it was live immediately (no approval step).")

print("=== [4] No change record and no post-change check ===")
post_changes = psql("SELECT count(*) FROM form_setting_changes;")
if post_changes != pre_changes:
    fail(f"expected no change records on main (pre={pre_changes}, post={post_changes})")
print(f"REPRODUCED [4]: 3 settings changes were made but form_setting_changes stayed at {post_changes} rows.")
PY

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
