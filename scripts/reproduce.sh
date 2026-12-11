#!/usr/bin/env bash
# main（脆弱性のある構成）で、公表された構造が再現されることを1件ずつ確かめる。
# 1件でも期待と違えば終了コード 1 で止まる。
set -euo pipefail

cd "$(dirname "$0")/.."
PORT="${LAB_PORT:-21260}"
BASE_URL="http://127.0.0.1:${PORT}"
SERVICE_ID="jusnity-form-summary-lab"

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 検査の目印は実行のたびに変える（前回の残りで合格しないように）
RUN_ID="$(date +%s)${RANDOM}"
MARK_A="検証 一郎 ${RUN_ID}"
MARK_B="検証 花子 ${RUN_ID}"
MAIL_A="check-a-${RUN_ID}@example.invalid"

fail() { echo "FAIL: $*" >&2; exit 1; }

# 補助スクリプト（JSON の組み立てと読み取り）。引数の中に { , } を直接書かない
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
    v = d[sys.argv[3]]
    print(v)
else:
    sys.exit(f"unknown command {cmd}")
PY
lab() { python3 "$TMP_DIR/lab.py" "$@"; }

# http_code <出力ファイル> <curl の引数...>
http_code() {
  local out="$1"; shift
  curl -sS -o "$out" -w '%{http_code}' -m 5 "$@"
}

expect_code() {
  if [[ $# -ne 3 ]]; then fail "expect_code needs 3 args, got $#"; fi
  if [[ "$1" != "$2" ]]; then fail "$3: expected HTTP $2, got $1"; fi
}

psql_db() {
  docker compose exec -T db psql -U postgres -d lab_forms_db -v ON_ERROR_STOP=1 -t -A -c "$1"
}

echo "=== [0] Waiting for ${SERVICE_ID} on ${BASE_URL}/ready ==="
ready_ok=0
for _ in $(seq 1 40); do
  if curl -fsS -m 2 -o "$TMP_DIR/ready.json" "${BASE_URL}/ready" 2>/dev/null \
    && python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get("service")==sys.argv[2] and d.get("forms_seeded")==3 else 1)' "$TMP_DIR/ready.json" "$SERVICE_ID" 2>/dev/null; then
    ready_ok=1
    break
  fi
  sleep 1
done
if [[ "$ready_ok" -ne 1 ]]; then
  echo "ERROR: ${SERVICE_ID} did not become ready on ${BASE_URL} (another service on this port?)" >&2
  exit 1
fi

# 下書きフォームを下書きに戻す（2回続けて流しても同じ結果にするため）
psql_db "DELETE FROM lab_publish_approvals WHERE form_id = 3; DELETE FROM lab_responses WHERE form_id = 3; UPDATE lab_forms SET status = 'draft', show_summary_to_respondents = FALSE WHERE form_id = 3;" > /dev/null
pre_logs="$(psql_db "SELECT count(*) FROM lab_summary_view_logs;")"
[[ "$pre_logs" =~ ^[0-9]+$ ]] || fail "could not read lab_summary_view_logs count: ${pre_logs}"

echo "=== [1] Respondent B opens another respondent's answers via the summary (\"前の回答を表示\") ==="
body="$(lab apply-body "$MARK_A" "090-0000-0091" "$MAIL_A" "絵本")"
code="$(http_code "$TMP_DIR/sub_a.json" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/forms/F-APPLY/responses")"
expect_code "$code" "201" "submit respondent A"
body="$(lab apply-body "$MARK_B" "090-0000-0092" "check-b-${RUN_ID}@example.invalid" "図鑑")"
code="$(http_code "$TMP_DIR/sub_b.json" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/forms/F-APPLY/responses")"
expect_code "$code" "201" "submit respondent B"
RCPT_B="$(lab get "$TMP_DIR/sub_b.json" receipt)"

code="$(http_code "$TMP_DIR/summary_b.json" -H "Cookie: lab_receipt=${RCPT_B}" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "200" "respondent B opens F-APPLY summary"
python3 - "$TMP_DIR/summary_b.json" "$MARK_A" "$MAIL_A" <<'PY'
import json, sys
raw = open(sys.argv[1], encoding="utf-8").read()
d = json.loads(raw)
qs = {q["key"]: q["answers"] for q in d.get("questions", [])}
for key in ("full_name", "address", "phone", "email"):
    if key not in qs or not qs[key]:
        sys.exit(f"FAIL: summary has no answers for personal question {key}")
for marker in (sys.argv[2], sys.argv[3], "山田 太郎", "東京都サンプル区1-1-1", "090-0000-0011", "taro.yamada@example.invalid"):
    if marker not in raw:
        sys.exit(f"FAIL: expected other respondent's value {marker!r} in summary")
print(f"REPRODUCED [1]: respondent B read {len(qs['full_name'])} names, addresses, phones and emails of other respondents (incl. this run's respondent A).")
PY

code="$(http_code "$TMP_DIR/complete_b.html" -H "Cookie: lab_receipt=${RCPT_B}" "${BASE_URL}/forms/F-APPLY/complete")"
expect_code "$code" "200" "respondent B completion page"
grep -q 'href="/forms/F-APPLY/summary"' "$TMP_DIR/complete_b.html" || fail "completion page has no link to the summary"
grep -q '前の回答を表示' "$TMP_DIR/complete_b.html" || fail "completion page has no '前の回答を表示' button"
echo "REPRODUCED [1b]: the completion page shows the '前の回答を表示' button because show_summary_to_respondents is on."

# 公表どおり、回答を送っていない人は見られない（ここは main でも拒否される）
code="$(http_code "$TMP_DIR/anon.json" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "401" "visitor without receipt"
body="$(lab survey-body "満足" "学校")"
code="$(http_code "$TMP_DIR/sub_s.json" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/forms/F-SURVEY/responses")"
expect_code "$code" "201" "submit survey respondent"
RCPT_S="$(lab get "$TMP_DIR/sub_s.json" receipt)"
code="$(http_code "$TMP_DIR/cross.json" -H "Cookie: lab_receipt=${RCPT_S}" "${BASE_URL}/forms/F-APPLY/summary")"
expect_code "$code" "403" "survey respondent on F-APPLY summary"
echo "CONFIRMED [1c]: visitors who did not submit F-APPLY are refused (401/403), as in the official notice."

echo "=== [2] The setting can be turned on for a form that collects personal data ==="
body="$(lab flag-body on)"
code="$(http_code "$TMP_DIR/flag.json" -X PUT -H 'Authorization: Bearer tok_admin_alpha' -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/admin/forms/F-APPLY/settings")"
expect_code "$code" "200" "enable summary on personal form"
echo "REPRODUCED [2]: show_summary_to_respondents=on is accepted for F-APPLY (no guard for personal forms)."

echo "=== [3] A draft form is published by its author alone (no second check, no setting check) ==="
code="$(http_code "$TMP_DIR/pub.json" -X POST -H 'Authorization: Bearer tok_admin_alpha' "${BASE_URL}/admin/forms/F-DRAFT/publish")"
expect_code "$code" "200" "author publishes F-DRAFT without approval"
body="$(lab apply-body "検証 三郎 ${RUN_ID}" "090-0000-0093" "check-c-${RUN_ID}@example.invalid" "読み物")"
code="$(http_code "$TMP_DIR/sub_d.json" -H 'Content-Type: application/json' --data-binary "$body" "${BASE_URL}/forms/F-DRAFT/responses")"
expect_code "$code" "201" "submit to newly published F-DRAFT"
echo "REPRODUCED [3]: F-DRAFT went live with zero approvals and started accepting answers."

echo "=== [4] No record of who viewed the summary ==="
post_logs="$(psql_db "SELECT count(*) FROM lab_summary_view_logs;")"
if [[ "$post_logs" != "$pre_logs" ]]; then
  fail "expected no new summary view logs on main (pre=${pre_logs}, post=${post_logs})"
fi
echo "REPRODUCED [4]: summary views were not recorded (new rows = 0), so the number of viewers cannot be determined."

echo "ALL VULNERABILITY REPRODUCTION CHECKS PASSED"
