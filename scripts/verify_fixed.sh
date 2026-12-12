#!/usr/bin/env bash
# solution（多層修正済み）で、4つの層を別々に確かめる。どれか1層の修正を戻すと落ちる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21260}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-form-summary-lab"

TMP_DIR="$(mktemp -d)"
# 検査のために DB で設定を強制的にオンにした後で失敗しても、設定をオフへ戻してから終わる
RESTORE_FLAGS=0
cleanup() {
  if [[ "$RESTORE_FLAGS" == "1" ]]; then
    psql_db "UPDATE lab_forms SET show_summary_to_respondents = FALSE WHERE form_code IN ('F-APPLY', 'F-DRAFT');" >/dev/null 2>&1 \
      || echo "WARN: could not restore show_summary_to_respondents; run docker compose down -v before retrying" >&2
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

# 検査の目印は実行のたびに変える
RUN_ID="$(date +%s)${RANDOM}"
MARK_A="検証 一郎 ${RUN_ID}"
MARK_B="検証 花子 ${RUN_ID}"
MAIL_A="check-a-${RUN_ID}@example.invalid"
MAIL_B="check-b-${RUN_ID}@example.invalid"

fail() { echo "FAIL: $*" >&2; exit 1; }

cat > "$TMP_DIR/lab.py" <<'PY'
import json, sys
cmd = sys.argv[1]
if cmd == "apply-body":
    name, phone, mail, genre = sys.argv[2:6]
    print(json.dumps({"answers": {"full_name": name, "address": "東京都サンプル区9-9-9", "phone": phone, "email": mail, "genre": genre}}, ensure_ascii=False))
elif cmd == "survey-body":
    print(json.dumps({"answers": {"satisfaction": sys.argv[2], "heard_from": sys.argv[3]}}, ensure_ascii=False))
elif cmd == "flag-body":
    print(json.dumps({"show_summary_to_respondents": sys.argv[2] == "on"}))
elif cmd == "get":
    d = json.load(open(sys.argv[2], encoding="utf-8"))
    print(d[sys.argv[3]])
elif cmd == "detail-is":
    # 本文が {"detail": <期待値>} と完全に一致するか
    d = json.load(open(sys.argv[2], encoding="utf-8"))
    if d != {"detail": sys.argv[3]}:
        sys.exit(f"FAIL: expected body detail={sys.argv[3]!r}, got {d!r}")
elif cmd == "no-store":
    hdr = open(sys.argv[2], encoding="utf-8").read().lower()
    if "cache-control: no-store" not in hdr:
        sys.exit(f"FAIL: missing Cache-Control: no-store ({sys.argv[2]})")
else:
    sys.exit(f"unknown command {cmd}")
PY
lab() { python3 "$TMP_DIR/lab.py" "$@"; }

http_code() {
  local out="$1"; shift
  curl -sS -o "$out" -w '%{http_code}' -m 5 "$@"
}

expect_code() {
  if [[ $# -ne 3 ]]; then fail "expect_code needs 3 args, got $#"; fi
  if [[ "$1" != "$2" ]]; then fail "$3: expected HTTP $2, got $1"; fi
}

psql_db() {
  docker compose exec -T db psql -U postgres -d lab_forms_db -v ON_ERROR_STOP=1 -q -t -A -c "$1"
}

submit_apply() {  # <出力> <氏名> <電話> <メール> <種類>
  local out="$1" body
  body="$(lab apply-body "$2" "$3" "$4" "$5")"
  http_code "$out" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/forms/$6/responses"
}

echo "=== [0] Waiting for ${SERVICE_ID} (hardened-solution) on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  if curl -fsS -m 2 -o "$TMP_DIR/ready.json" "${BASE_URL}/ready" 2>/dev/null \
    && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("service")==sys.argv[2] and d.get("variant")=="hardened-solution" and d.get("forms_seeded")==3 else 1)' "$TMP_DIR/ready.json" "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  seen_variant="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d.get("variant","") if d.get("service")==sys.argv[2] else "")' "$TMP_DIR/ready.json" "$SERVICE_ID" 2>/dev/null || true)"
  if [[ -n "$seen_variant" && "$seen_variant" != "hardened-solution" ]]; then
    echo "ERROR: ${SERVICE_ID} is running as variant '${seen_variant}'. verify_fixed.sh checks only the solution branch (hardened-solution); check your own fix against the README section on fixing the four layers." >&2
  else
    echo "ERROR: ${SERVICE_ID} (hardened-solution) did not become ready on ${BASE_URL} (not started yet, or another service on this port?)" >&2
  fi
  exit 1
fi

start_max_id="$(psql_db "SELECT coalesce(max(log_id), 0) FROM lab_summary_view_logs;")"
[[ "$start_max_id" =~ ^[0-9]+$ ]] || fail "could not read lab_summary_view_logs: ${start_max_id}"
# 下書きフォームとアンケートの設定を初期状態へ戻す（F-APPLY の設定は戻さない：初期データがオフであることを確かめるため）
psql_db "DELETE FROM lab_publish_approvals WHERE form_id = 3; DELETE FROM lab_responses WHERE form_id = 3; UPDATE lab_forms SET status = 'draft', show_summary_to_respondents = FALSE WHERE form_id = 3; UPDATE lab_forms SET show_summary_to_respondents = FALSE WHERE form_id = 2;"

echo "=== [1] Layer 1 (setting): summary is off for the personal form and cannot be turned on; still works for the survey ==="
code="$(http_code "$TMP_DIR/adm_apply.json" -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-APPLY")"
expect_code "$code" "200" "admin reads F-APPLY settings"
[[ "$(lab get "$TMP_DIR/adm_apply.json" show_summary_to_respondents)" == "False" ]] || fail "F-APPLY show_summary_to_respondents is not off"

code="$(submit_apply "$TMP_DIR/sub_a.json" "$MARK_A" "090-0000-0091" "$MAIL_A" "絵本" F-APPLY)"
expect_code "$code" "201" "submit respondent A"
RCPT_A="$(lab get "$TMP_DIR/sub_a.json" receipt)"
code="$(curl -sS -D "$TMP_DIR/complete_a.hdr" -o "$TMP_DIR/complete_a.html" -w '%{http_code}' -m 5 -H "Cookie: lab_receipt=${RCPT_A}" "${BASE_URL}/forms/F-APPLY/complete")"
expect_code "$code" "200" "respondent A completion page"
lab no-store "$TMP_DIR/complete_a.hdr"
grep -q 'id="done"' "$TMP_DIR/complete_a.html" || fail "completion page lost its confirmation text"
if grep -q '/summary' "$TMP_DIR/complete_a.html" || grep -q '前の回答を表示' "$TMP_DIR/complete_a.html"; then
  fail "completion page of F-APPLY still links to the summary"
fi

body="$(lab flag-body on)"
code="$(http_code "$TMP_DIR/flag_apply.json" -X PUT -H 'Authorization: Bearer tok_admin_alpha' -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/admin/forms/F-APPLY/settings")"
expect_code "$code" "409" "enable summary on personal form"
lab detail-is "$TMP_DIR/flag_apply.json" "summary_not_allowed_for_personal_form"
code="$(http_code "$TMP_DIR/adm_apply2.json" -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-APPLY")"
expect_code "$code" "200" "admin re-reads F-APPLY settings"
[[ "$(lab get "$TMP_DIR/adm_apply2.json" show_summary_to_respondents)" == "False" ]] || fail "refused request still changed the setting"
code="$(http_code "$TMP_DIR/flag_anon.json" -X PUT -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/admin/forms/F-SURVEY/settings")"
expect_code "$code" "401" "settings change without admin token"

# 正常系：個人情報を集めないアンケートでは、設定をオンにでき、回答者が件数の集計を見られる
code="$(http_code "$TMP_DIR/flag_survey.json" -X PUT -H 'Authorization: Bearer tok_admin_alpha' -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/admin/forms/F-SURVEY/settings")"
expect_code "$code" "200" "enable summary on survey form"
body="$(lab survey-body "とても満足" "ウェブ")"
code="$(http_code "$TMP_DIR/sub_s.json" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/forms/F-SURVEY/responses")"
expect_code "$code" "201" "submit survey respondent"
RCPT_S="$(lab get "$TMP_DIR/sub_s.json" receipt)"
RESP_S="$(lab get "$TMP_DIR/sub_s.json" response_id)"
code="$(http_code "$TMP_DIR/complete_s.html" -H "Cookie: lab_receipt=${RCPT_S}" "${BASE_URL}/forms/F-SURVEY/complete")"
expect_code "$code" "200" "survey completion page"
grep -q 'href="/forms/F-SURVEY/summary"' "$TMP_DIR/complete_s.html" || fail "survey completion page should link to its summary"
code="$(http_code "$TMP_DIR/summary_s.json" -H "Cookie: lab_receipt=${RCPT_S}" "${BASE_URL}/forms/F-SURVEY/summary")"
expect_code "$code" "200" "survey respondent opens survey summary"
python3 - "$TMP_DIR/summary_s.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
qs = d.get("questions")
if [q.get("key") for q in qs] != ["satisfaction", "heard_from"]:
    sys.exit(f"FAIL: survey summary questions {qs!r}")
if qs[0]["counts"].get("とても満足", 0) < 3:
    sys.exit(f"FAIL: survey summary counts {qs[0]['counts']!r}")
PY
body="$(lab flag-body off)"
code="$(http_code "$TMP_DIR/flag_survey_off.json" -X PUT -H 'Authorization: Bearer tok_admin_alpha' -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/admin/forms/F-SURVEY/settings")"
expect_code "$code" "200" "disable summary on survey form"
echo "PASS [1]: F-APPLY summary is off, cannot be re-enabled (409, unchanged), and the survey summary still works."

echo "=== [2] Layer 2 (authorization): even if the setting is forced back on, respondents never get personal answers ==="
RESTORE_FLAGS=1
forced="$(psql_db "UPDATE lab_forms SET show_summary_to_respondents = TRUE WHERE form_code = 'F-APPLY' RETURNING form_code;")"
[[ "$forced" == "F-APPLY" ]] || fail "could not force F-APPLY setting on for the check (got ${forced})"
code="$(submit_apply "$TMP_DIR/sub_b.json" "$MARK_B" "090-0000-0092" "$MAIL_B" "図鑑" F-APPLY)"
expect_code "$code" "201" "submit respondent B"
RCPT_B="$(lab get "$TMP_DIR/sub_b.json" receipt)"
RESP_B="$(lab get "$TMP_DIR/sub_b.json" response_id)"
# 設定が誤ってオンでも、個人情報を集めるフォームの送信完了画面に集計へのリンクを出さない
code="$(http_code "$TMP_DIR/complete_b.html" -H "Cookie: lab_receipt=${RCPT_B}" "${BASE_URL}/forms/F-APPLY/complete")"
expect_code "$code" "200" "respondent B completion page (setting forced on)"
grep -q 'id="done"' "$TMP_DIR/complete_b.html" || fail "completion page lost its confirmation text (setting forced on)"
if grep -q '/summary' "$TMP_DIR/complete_b.html" || grep -q '前の回答を表示' "$TMP_DIR/complete_b.html"; then
  fail "completion page of F-APPLY links to the summary when the setting is forced on"
fi

code="$(curl -sS -D "$TMP_DIR/summary_b.hdr" -o "$TMP_DIR/summary_b.json" -w '%{http_code}' -m 5 -H "Cookie: lab_receipt=${RCPT_B}" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "200" "respondent B opens F-APPLY summary (setting forced on)"
lab no-store "$TMP_DIR/summary_b.hdr"
python3 - "$TMP_DIR/summary_b.json" "$MARK_A" "$MAIL_A" "$MARK_B" "$MAIL_B" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
for marker in (*sys.argv[2:6], "山田 太郎", "佐藤 花子", "東京都サンプル区", "090-0000-00", "@example.invalid", "full_name", "address", "phone", "email"):
    if marker in raw:
        sys.exit(f"FAIL: personal data {marker!r} returned to a respondent")
d = json.loads(raw)
qs = d.get("questions")
if set(d) != {"form_code", "title", "questions"} or [q.get("key") for q in qs] != ["genre"]:
    sys.exit(f"FAIL: unexpected respondent summary structure {d!r}")
if set(qs[0]) != {"key", "label", "counts"} or sum(qs[0]["counts"].values()) < 8:
    sys.exit(f"FAIL: genre counts look wrong {qs[0]!r}")
print("PASS [2a]: respondent B got only the non-personal 'genre' counts.")
PY

code="$(http_code "$TMP_DIR/anon.json" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "401" "visitor without receipt"
lab detail-is "$TMP_DIR/anon.json" "receipt_required"
code="$(http_code "$TMP_DIR/forged.json" -H "Cookie: lab_receipt=forged-${RUN_ID}" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "401" "forged receipt"
lab detail-is "$TMP_DIR/forged.json" "receipt_required"
code="$(http_code "$TMP_DIR/cross.json" -H "Cookie: lab_receipt=${RCPT_S}" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "403" "survey receipt used on F-APPLY"
lab detail-is "$TMP_DIR/cross.json" "not_a_respondent_of_this_form"

# 正常系：運営担当は全回答、回答者は自分の回答だけ
code="$(http_code "$TMP_DIR/summary_admin.json" -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "200" "admin opens F-APPLY summary"
code="$(curl -sS -D "$TMP_DIR/my_b.hdr" -o "$TMP_DIR/my_b.json" -w '%{http_code}' -m 5 -H "Cookie: lab_receipt=${RCPT_B}" "${BASE_URL}/forms/F-APPLY/my-response")"
expect_code "$code" "200" "respondent B reads own response"
lab no-store "$TMP_DIR/my_b.hdr"
python3 - "$TMP_DIR/summary_admin.json" "$TMP_DIR/my_b.json" "$MARK_A" "$MARK_B" "$MAIL_B" <<'PY'
import json, sys
adm = json.load(open(sys.argv[1], encoding="utf-8"))
my_raw = open(sys.argv[2], encoding="utf-8").read()
my = json.loads(my_raw)
mark_a, mark_b, mail_b = sys.argv[3:6]
names = next(q["answers"] for q in adm["questions"] if q["key"] == "full_name")
if [q["key"] for q in adm["questions"]] != ["full_name", "address", "phone", "email", "genre"]:
    sys.exit("FAIL: admin summary lost questions")
for n in ("山田 太郎", mark_a, mark_b):
    if n not in names:
        sys.exit(f"FAIL: admin summary is missing {n!r}")
if my["answers"].get("full_name") != mark_b or my["answers"].get("email") != mail_b or mark_a in my_raw:
    sys.exit(f"FAIL: my-response is not limited to respondent B: {my!r}")
print("PASS [2b]: admin sees all answers; my-response returns only respondent B's own answers.")
PY

restored="$(psql_db "UPDATE lab_forms SET show_summary_to_respondents = FALSE WHERE form_code = 'F-APPLY' RETURNING form_code;")"
[[ "$restored" == "F-APPLY" ]] || fail "could not restore F-APPLY setting"
code="$(http_code "$TMP_DIR/disabled.json" -H "Cookie: lab_receipt=${RCPT_B}" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "403" "respondent B after setting is off"
lab detail-is "$TMP_DIR/disabled.json" "summary_disabled"
echo "PASS [2]: unauthenticated/forged 401, other-form receipt 403, disabled 403, personal answers never returned to respondents."

echo "=== [3] Layer 3 (pre-publish check): second-person approval and setting check are required ==="
code="$(submit_apply "$TMP_DIR/draft_pre.json" "検証 三郎 ${RUN_ID}" "090-0000-0093" "check-c-${RUN_ID}@example.invalid" "読み物" F-DRAFT)"
expect_code "$code" "404" "submit to draft form"
code="$(http_code "$TMP_DIR/pub1.json" -X POST -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-DRAFT/publish")"
expect_code "$code" "409" "publish without approval"
lab detail-is "$TMP_DIR/pub1.json" "approval_required"
code="$(http_code "$TMP_DIR/self.json" -X POST -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-DRAFT/approve")"
expect_code "$code" "403" "author approves own form"
lab detail-is "$TMP_DIR/self.json" "self_approval_not_allowed"
code="$(http_code "$TMP_DIR/pub2.json" -X POST -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-DRAFT/publish")"
expect_code "$code" "409" "publish after self-approval attempt"
lab detail-is "$TMP_DIR/pub2.json" "approval_required"

forced="$(psql_db "UPDATE lab_forms SET show_summary_to_respondents = TRUE WHERE form_code = 'F-DRAFT' RETURNING form_code;")"
[[ "$forced" == "F-DRAFT" ]] || fail "could not force F-DRAFT setting on"
code="$(http_code "$TMP_DIR/appr.json" -X POST -H 'Authorization: Bearer tok_admin_bravo' "${BASE_URL}/admin/forms/F-DRAFT/approve")"
expect_code "$code" "201" "reviewer approves F-DRAFT"
code="$(http_code "$TMP_DIR/pub3.json" -X POST -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-DRAFT/publish")"
expect_code "$code" "409" "publish with summary on for personal form"
lab detail-is "$TMP_DIR/pub3.json" "preflight_failed:summary_visible_on_personal_form"
code="$(submit_apply "$TMP_DIR/draft_mid.json" "検証 三郎 ${RUN_ID}" "090-0000-0093" "check-c-${RUN_ID}@example.invalid" "読み物" F-DRAFT)"
expect_code "$code" "404" "draft still closed after refused publish"

restored="$(psql_db "UPDATE lab_forms SET show_summary_to_respondents = FALSE WHERE form_code = 'F-DRAFT' RETURNING form_code;")"
[[ "$restored" == "F-DRAFT" ]] || fail "could not restore F-DRAFT setting"
code="$(http_code "$TMP_DIR/pub4.json" -X POST -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-DRAFT/publish")"
expect_code "$code" "200" "publish with reviewer approval and setting off"
[[ "$(lab get "$TMP_DIR/pub4.json" status)" == "published" ]] || fail "F-DRAFT not published"
code="$(submit_apply "$TMP_DIR/draft_post.json" "検証 三郎 ${RUN_ID}" "090-0000-0093" "check-c-${RUN_ID}@example.invalid" "読み物" F-DRAFT)"
expect_code "$code" "201" "submit to published F-DRAFT"
echo "PASS [3]: no-approval 409, self-approval 403, preflight 409; reviewer approval + setting off publishes (200)."

echo "=== [4] Layer 4 (view records): every summary access in this run is recorded 1-to-1 without personal data ==="
psql_db "SELECT coalesce(json_agg(t)::text, '[]') FROM (SELECT form_code, actor_kind, actor_ref, decision, returned_answers FROM lab_summary_view_logs WHERE log_id > ${start_max_id} ORDER BY log_id) t;" > "$TMP_DIR/logs.json"
python3 - "$TMP_DIR/logs.json" "$RESP_S" "$RESP_B" "$MARK_A" "$MARK_B" "$MAIL_A" "$MAIL_B" "$RCPT_A" "$RCPT_B" "$RCPT_S" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
rows = json.loads(raw.strip() or "[]")
s, b = f"response:{sys.argv[2]}", f"response:{sys.argv[3]}"
expected = [
    ("F-SURVEY", "respondent", s, "allowed_respondent", True),
    ("F-APPLY", "respondent", b, "allowed_respondent", True),
    ("F-APPLY", "anonymous", None, "denied_unauthenticated", False),
    ("F-APPLY", "anonymous", None, "denied_unauthenticated", False),
    ("F-APPLY", "respondent", s, "denied_not_respondent", False),
    ("F-APPLY", "admin", "admin:1", "allowed_admin", True),
    ("F-APPLY", "respondent", b, "denied_summary_disabled", False),
]
actual = [(r["form_code"], r["actor_kind"], r["actor_ref"], r["decision"], r["returned_answers"] > 0) for r in rows]
if actual != expected:
    sys.exit(f"FAIL: view records mismatch\nexpected ({len(expected)}): {expected}\nactual   ({len(actual)}): {actual}")
for secret in (*sys.argv[4:11], "山田 太郎", "090-0000-00", "@example.invalid", "tok_"):
    if secret in raw:
        sys.exit(f"FAIL: sensitive value {secret!r} found in lab_summary_view_logs")
print(f"PASS [4a]: {len(actual)} summary accesses recorded 1-to-1 with no personal data or receipts.")
PY

docker compose exec -T api python3 - <<'PY'
import os, sys, psycopg
with psycopg.connect(os.environ["DATABASE_URL"]) as conn:
    cur = conn.cursor()
    cur.execute("INSERT INTO lab_summary_view_logs (form_code, actor_kind, actor_ref, decision, returned_answers) VALUES ('F-CHECK', 'check', NULL, 'insert_probe', 0)")
    conn.rollback()
    for label, sql in (
        ("select", "SELECT * FROM lab_summary_view_logs LIMIT 1"),
        ("update", "UPDATE lab_summary_view_logs SET decision = 'allowed_admin'"),
        ("delete", "DELETE FROM lab_summary_view_logs"),
    ):
        try:
            conn.execute(sql)
            conn.rollback()
            sys.exit(f"FAIL: lab_app could {label} lab_summary_view_logs")
        except psycopg.Error as exc:
            conn.rollback()
            if exc.sqlstate != "42501":
                sys.exit(f"FAIL: {label} failed with unexpected sqlstate={exc.sqlstate}")
print("PASS [4b]: lab_app can INSERT view records but SELECT/UPDATE/DELETE are denied (42501).")
PY

echo "ALL FIXED VERIFICATION CHECKS PASSED"
