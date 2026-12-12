"""架空の申込フォーム基盤（教材用の小さなアプリ）。

このブランチ（solution）は、main の脆弱性のある構成を4層で直した答え合わせ用の構成です。
実在のフォームサービスの実装を写したものではありません。
"""
import hashlib
import html
import os
import secrets

import psycopg
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse
from psycopg.rows import dict_row

DATABASE_URL = os.environ["DATABASE_URL"]
SERVICE_ID = "jusnity-form-summary-lab"
VARIANT = "hardened-solution"
RECEIPT_COOKIE = "lab_receipt"
MAX_ANSWER_LEN = 200

app = FastAPI(title="Lab Form Portal (fictional)", docs_url=None, redoc_url=None, openapi_url=None)


def connect():
    return psycopg.connect(DATABASE_URL, row_factory=dict_row, autocommit=True)


def err(status: int, detail: str) -> JSONResponse:
    return JSONResponse({"detail": detail}, status_code=status)


def no_store(resp):
    resp.headers["Cache-Control"] = "no-store"
    return resp


def receipt_hash(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def load_form(conn, code: str):
    return conn.execute(
        "SELECT form_id, form_code, title, owner_admin_id, status, show_summary_to_respondents "
        "FROM lab_forms WHERE form_code = %s",
        (code,),
    ).fetchone()


def load_questions(conn, form_id: int):
    return conn.execute(
        "SELECT question_id, q_key, label, is_personal, choices FROM lab_questions "
        "WHERE form_id = %s ORDER BY position",
        (form_id,),
    ).fetchall()


def current_admin(conn, request: Request):
    auth = request.headers.get("authorization", "")
    if not auth.lower().startswith("bearer "):
        return None
    token = auth[7:].strip()
    if not token or len(token) > 128:
        return None
    return conn.execute(
        "SELECT admin_id, display_name FROM lab_admins WHERE api_token = %s", (token,)
    ).fetchone()


def current_receipt(conn, request: Request):
    value = request.cookies.get(RECEIPT_COOKIE, "")
    if not value or len(value) > 128:
        return None
    return conn.execute(
        "SELECT response_id, form_id FROM lab_responses WHERE receipt_hash = %s",
        (receipt_hash(value),),
    ).fetchone()


def has_personal_questions(conn, form_id: int) -> bool:
    row = conn.execute(
        "SELECT EXISTS (SELECT 1 FROM lab_questions WHERE form_id = %s AND is_personal) AS p", (form_id,)
    ).fetchone()
    return bool(row["p"])


def summary_visible_to_respondents(conn, form) -> bool:
    # [設定層] 送信完了画面に集計へのリンクを出すかどうか。個人情報を集めるフォームでは、設定値に関係なくリンクを出さない
    # （/summary そのものの認可は summary() で判定し、設定がオンなら個人情報でない設問の件数だけを回答者に返す）
    return bool(form["show_summary_to_respondents"]) and not has_personal_questions(conn, form["form_id"])


def log_view(conn, form_code: str, actor_kind: str, actor_ref, decision: str, returned: int) -> None:
    # [閲覧記録層] 誰が・どのフォームの集計を・許可/拒否・返した回答数を残す（個人情報と受付番号は残さない）
    conn.execute(
        "INSERT INTO lab_summary_view_logs (form_code, actor_kind, actor_ref, decision, returned_answers) "
        "VALUES (%s, %s, %s, %s, %s)",
        (form_code, actor_kind, actor_ref, decision, returned),
    )


async def read_json(request: Request):
    try:
        return await request.json()
    except Exception:
        return None


def page(title: str, body: str) -> HTMLResponse:
    return HTMLResponse(
        "<!doctype html><html lang=\"ja\"><head><meta charset=\"utf-8\">"
        f"<title>{html.escape(title)}</title></head><body>{body}</body></html>"
    )


@app.get("/ready")
def ready():
    with connect() as conn:
        n = conn.execute("SELECT count(*) AS n FROM lab_forms").fetchone()["n"]
    return {"service": SERVICE_ID, "variant": VARIANT, "forms_seeded": n}


@app.get("/", response_class=HTMLResponse)
def index():
    with connect() as conn:
        forms = conn.execute(
            "SELECT form_code, title FROM lab_forms WHERE status = 'published' ORDER BY form_id"
        ).fetchall()
    items = "".join(
        f'<li><a href="/forms/{html.escape(f["form_code"])}">{html.escape(f["title"])}</a></li>' for f in forms
    )
    return page("架空のフォーム一覧", f"<h1>架空のフォーム一覧（教材）</h1><ul>{items}</ul>")


@app.get("/forms/{code}", response_class=HTMLResponse)
def form_page(code: str):
    with connect() as conn:
        form = load_form(conn, code)
        if not form or form["status"] != "published":
            return err(404, "form_not_found")
        questions = load_questions(conn, form["form_id"])
    fields = []
    for q in questions:
        key = html.escape(q["q_key"])
        label = html.escape(q["label"])
        if q["choices"]:
            opts = "".join(f"<option>{html.escape(c)}</option>" for c in q["choices"])
            fields.append(f'<p><label>{label} <select name="{key}">{opts}</select></label></p>')
        else:
            fields.append(f'<p><label>{label} <input name="{key}" maxlength="{MAX_ANSWER_LEN}"></label></p>')
    code_js = html.escape(form["form_code"])
    script = (
        "<script>document.getElementById('f').addEventListener('submit',async e=>{e.preventDefault();"
        "const a={};new FormData(e.target).forEach((v,k)=>a[k]=v);"
        f"const r=await fetch('/forms/{code_js}/responses',{{method:'POST',headers:{{'Content-Type':'application/json'}},"
        "body:JSON.stringify({answers:a})});const d=await r.json();"
        "if(r.status===201){location.href=d.complete_url;}else{alert(d.detail);}});</script>"
    )
    return page(
        form["title"],
        f"<h1>{html.escape(form['title'])}</h1><form id=\"f\">{''.join(fields)}<button>送信</button></form>{script}",
    )


@app.post("/forms/{code}/responses")
async def submit_response(code: str, request: Request):
    payload = await read_json(request)
    answers = payload.get("answers") if isinstance(payload, dict) else None
    if not isinstance(answers, dict):
        return err(400, "answers_required")
    with connect() as conn:
        form = load_form(conn, code)
        if not form or form["status"] != "published":
            return err(404, "form_not_found")
        questions = load_questions(conn, form["form_id"])
        known = {q["q_key"] for q in questions}
        if set(answers) - known:
            return err(400, "unknown_question")
        values = []
        for q in questions:
            v = answers.get(q["q_key"])
            if not isinstance(v, str) or not v.strip() or len(v) > MAX_ANSWER_LEN:
                return err(400, f"invalid_answer:{q['q_key']}")
            if q["choices"] and v not in q["choices"]:
                return err(400, f"invalid_choice:{q['q_key']}")
            values.append((q["question_id"], v.strip()))
        receipt = secrets.token_urlsafe(24)
        with conn.transaction():
            row = conn.execute(
                "INSERT INTO lab_responses (form_id, receipt_hash) VALUES (%s, %s) RETURNING response_id",
                (form["form_id"], receipt_hash(receipt)),
            ).fetchone()
            for qid, v in values:
                conn.execute(
                    "INSERT INTO lab_answers (response_id, question_id, value) VALUES (%s, %s, %s)",
                    (row["response_id"], qid, v),
                )
    resp = JSONResponse(
        {"response_id": row["response_id"], "receipt": receipt, "complete_url": f"/forms/{form['form_code']}/complete"},
        status_code=201,
    )
    resp.set_cookie(RECEIPT_COOKIE, receipt, httponly=True, samesite="lax", path=f"/forms/{form['form_code']}")
    return resp


@app.get("/forms/{code}/complete", response_class=HTMLResponse)
def complete_page(code: str, request: Request):
    with connect() as conn:
        form = load_form(conn, code)
        if not form:
            return no_store(err(404, "form_not_found"))
        rec = current_receipt(conn, request)
        if not rec or rec["form_id"] != form["form_id"]:
            return no_store(err(401, "receipt_required"))
        visible = summary_visible_to_respondents(conn, form)
    code_h = html.escape(form["form_code"])
    link = ""
    # 個人情報を集めないフォームで設定がオンのときだけ、送信完了画面に集計へのリンクを出す
    if visible:
        link = f'<p><a id="view-previous" href="/forms/{code_h}/summary">前の回答を表示</a></p>'
    body = (
        f"<h1>{html.escape(form['title'])}</h1>"
        f"<p id=\"done\">回答を送信しました。回答番号 R-{rec['response_id']:05d}</p>"
        f"<p><a href=\"/forms/{code_h}/my-response\">自分の回答を確認する</a></p>{link}"
    )
    return no_store(page("送信完了", body))


@app.get("/forms/{code}/my-response")
def my_response(code: str, request: Request):
    with connect() as conn:
        form = load_form(conn, code)
        if not form:
            return no_store(err(404, "form_not_found"))
        rec = current_receipt(conn, request)
        if not rec or rec["form_id"] != form["form_id"]:
            return no_store(err(401, "receipt_required"))
        rows = conn.execute(
            "SELECT q.q_key, a.value FROM lab_answers a JOIN lab_questions q USING (question_id) "
            "WHERE a.response_id = %s ORDER BY q.position",
            (rec["response_id"],),
        ).fetchall()
    return no_store(JSONResponse({"response_id": rec["response_id"], "answers": {r["q_key"]: r["value"] for r in rows}}))


@app.get("/forms/{code}/summary")
def summary(code: str, request: Request):
    with connect() as conn:
        form = load_form(conn, code)
        if not form:
            return no_store(err(404, "form_not_found"))
        fcode = form["form_code"]
        admin = current_admin(conn, request)
        questions = load_questions(conn, form["form_id"])
        if admin is not None:
            # 運営担当：全設問・全回答（設問ごとに並べる）
            rows = conn.execute(
                "SELECT q.q_key, a.value FROM lab_answers a JOIN lab_questions q USING (question_id) "
                "WHERE q.form_id = %s ORDER BY q.position, a.value",
                (form["form_id"],),
            ).fetchall()
            count = conn.execute(
                "SELECT count(*) AS n FROM lab_responses WHERE form_id = %s", (form["form_id"],)
            ).fetchone()["n"]
            by_key = {q["q_key"]: [] for q in questions}
            for r in rows:
                by_key[r["q_key"]].append(r["value"])
            log_view(conn, fcode, "admin", f"admin:{admin['admin_id']}", "allowed_admin", len(rows))
            return no_store(JSONResponse({
                "form_code": fcode,
                "title": form["title"],
                "response_count": count,
                "questions": [{"key": q["q_key"], "label": q["label"], "answers": by_key[q["q_key"]]} for q in questions],
            }))

        rec = current_receipt(conn, request)
        if rec is None:
            log_view(conn, fcode, "anonymous", None, "denied_unauthenticated", 0)
            return no_store(err(401, "receipt_required"))
        actor_ref = f"response:{rec['response_id']}"
        if rec["form_id"] != form["form_id"]:
            log_view(conn, fcode, "respondent", actor_ref, "denied_not_respondent", 0)
            return no_store(err(403, "not_a_respondent_of_this_form"))
        if not form["show_summary_to_respondents"]:
            log_view(conn, fcode, "respondent", actor_ref, "denied_summary_disabled", 0)
            return no_store(err(403, "summary_disabled"))

        # [権限層] 回答者へは、個人情報でない設問の件数だけを返す（設定が誤ってオンでも個人情報は返さない）
        public_questions = [q for q in questions if not q["is_personal"]]
        rows = conn.execute(
            "SELECT q.q_key, a.value, count(*) AS n FROM lab_answers a JOIN lab_questions q USING (question_id) "
            "WHERE q.form_id = %s AND NOT q.is_personal GROUP BY q.position, q.q_key, a.value "
            "ORDER BY q.position, a.value",
            (form["form_id"],),
        ).fetchall()
        counts = {q["q_key"]: {} for q in public_questions}
        for r in rows:
            counts[r["q_key"]][r["value"]] = r["n"]
        returned = sum(r["n"] for r in rows)
        log_view(conn, fcode, "respondent", actor_ref, "allowed_respondent", returned)
    return no_store(JSONResponse({
        "form_code": fcode,
        "title": form["title"],
        "questions": [{"key": q["q_key"], "label": q["label"], "counts": counts[q["q_key"]]} for q in public_questions],
    }))


@app.get("/admin/forms/{code}")
def admin_form(code: str, request: Request):
    with connect() as conn:
        admin = current_admin(conn, request)
        if admin is None:
            return err(401, "admin_token_required")
        form = load_form(conn, code)
        if not form:
            return err(404, "form_not_found")
        approvals = conn.execute(
            "SELECT approver_admin_id FROM lab_publish_approvals WHERE form_id = %s ORDER BY approval_id",
            (form["form_id"],),
        ).fetchall()
    return {
        "form_code": form["form_code"],
        "title": form["title"],
        "status": form["status"],
        "owner_admin_id": form["owner_admin_id"],
        "show_summary_to_respondents": form["show_summary_to_respondents"],
        "approved_by": [a["approver_admin_id"] for a in approvals],
    }


@app.put("/admin/forms/{code}/settings")
async def update_settings(code: str, request: Request):
    payload = await read_json(request)
    with connect() as conn:
        admin = current_admin(conn, request)
        if admin is None:
            return err(401, "admin_token_required")
        form = load_form(conn, code)
        if not form:
            return err(404, "form_not_found")
        if admin["admin_id"] != form["owner_admin_id"]:
            return err(403, "not_form_owner")
        flag = payload.get("show_summary_to_respondents") if isinstance(payload, dict) else None
        if not isinstance(flag, bool):
            return err(400, "show_summary_to_respondents_must_be_boolean")
        # [設定層] 個人情報を集めるフォームでは、回答者に集計を見せる設定をオンにできない
        if flag and has_personal_questions(conn, form["form_id"]):
            return err(409, "summary_not_allowed_for_personal_form")
        conn.execute(
            "UPDATE lab_forms SET show_summary_to_respondents = %s, updated_at = now() WHERE form_id = %s",
            (flag, form["form_id"]),
        )
    return {"form_code": form["form_code"], "show_summary_to_respondents": flag}


@app.post("/admin/forms/{code}/approve", status_code=201)
def approve(code: str, request: Request):
    with connect() as conn:
        admin = current_admin(conn, request)
        if admin is None:
            return err(401, "admin_token_required")
        form = load_form(conn, code)
        if not form:
            return err(404, "form_not_found")
        # [公開前の確認層] 作成者本人の承認は数えない（別の人が確かめる）
        if admin["admin_id"] == form["owner_admin_id"]:
            return err(403, "self_approval_not_allowed")
        if form["status"] == "published":
            return err(409, "already_published")
        conn.execute(
            "INSERT INTO lab_publish_approvals (form_id, approver_admin_id) VALUES (%s, %s)",
            (form["form_id"], admin["admin_id"]),
        )
    return {"form_code": form["form_code"], "approved_by": admin["admin_id"]}


@app.post("/admin/forms/{code}/publish")
def publish(code: str, request: Request):
    with connect() as conn:
        admin = current_admin(conn, request)
        if admin is None:
            return err(401, "admin_token_required")
        form = load_form(conn, code)
        if not form:
            return err(404, "form_not_found")
        if admin["admin_id"] != form["owner_admin_id"]:
            return err(403, "not_form_owner")
        if form["status"] == "published":
            return err(409, "already_published")
        # [公開前の確認層] 作成者以外の承認が無ければ公開しない
        approved = conn.execute(
            "SELECT EXISTS (SELECT 1 FROM lab_publish_approvals WHERE form_id = %s AND approver_admin_id <> %s) AS ok",
            (form["form_id"], form["owner_admin_id"]),
        ).fetchone()["ok"]
        if not approved:
            return err(409, "approval_required")
        # [公開前の確認層] 公開前チェック：個人情報を集めるフォームで集計表示がオンなら公開しない
        if form["show_summary_to_respondents"] and has_personal_questions(conn, form["form_id"]):
            return err(409, "preflight_failed:summary_visible_on_personal_form")
        conn.execute(
            "UPDATE lab_forms SET status = 'published', updated_at = now() WHERE form_id = %s",
            (form["form_id"],),
        )
    return {"form_code": form["form_code"], "status": "published"}
