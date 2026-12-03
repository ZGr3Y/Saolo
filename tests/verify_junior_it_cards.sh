#!/usr/bin/env bash
# Daily Junior IT Brief & Cards: PNG chart (QuickChart), batched LLM card summaries,
# HTML chunking, idempotent delivery tracking, and zero-leak E2E verification.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

WF_ID="DailyJrCards001"
DIGEST_WF_ID="DailyTgDig00001"
TEST_WF_ID="TddJrCards0001"
TEST_CRED_ID="TddMockCardsCred"
TEST_DATE="2099-01-16"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

psql_owner() {
    docker exec -i -e PGOPTIONS="-c client_min_messages=warning" jobs-db \
        psql -v ON_ERROR_STOP=1 -q -U jobs -d jobs "$@"
}

psql_owner_at() {
    docker exec -i -e PGOPTIONS="-c client_min_messages=warning" jobs-db \
        psql -v ON_ERROR_STOP=1 -At -F "|" -U jobs -d jobs "$@"
}

cleanup_db() {
    docker exec -i -e PGOPTIONS="-c client_min_messages=warning" jobs-db \
        psql -v ON_ERROR_STOP=1 -q -U jobs -d jobs <<'SQL' >/dev/null 2>&1 || true
DELETE FROM daily_junior_it_card_runs
WHERE report_date = DATE '2099-01-16';
DELETE FROM job_listings
WHERE source LIKE 'tdd_cards%';
SQL
}

cleanup_n8n() {
    docker exec -i n8n node - "$TEST_WF_ID" "$TEST_CRED_ID" <<'JS' >/dev/null 2>&1 || true
const fs = require("node:fs");
const { DatabaseSync } = require("node:sqlite");
const [wfId, credId] = process.argv.slice(2);
try {
  const pid = Number(fs.readFileSync("/tmp/tdd_cards_mock.pid", "utf8").trim());
  if (Number.isInteger(pid) && pid > 0) process.kill(pid, "SIGTERM");
} catch {}
for (const f of [
  "/tmp/tdd_cards_mock.js",
  "/tmp/tdd_cards_mock.pid",
  "/tmp/tdd_cards_mock.port",
  "/tmp/tdd_cards_mock.jsonl",
  "/tmp/tdd_cards_cred.json",
  "/tmp/tdd_cards_wf.json",
]) {
  try { fs.unlinkSync(f); } catch {}
}
try {
  const db = new DatabaseSync("/home/node/.n8n/database.sqlite");
  const tables = new Set(
    db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all().map((r) => r.name)
  );
  if (tables.has("execution_data")) {
    db.prepare(
      "DELETE FROM execution_data WHERE executionId IN (SELECT id FROM execution_entity WHERE workflowId = ?)"
    ).run(wfId);
  }
  if (tables.has("execution_metadata")) {
    db.prepare(
      "DELETE FROM execution_metadata WHERE executionId IN (SELECT id FROM execution_entity WHERE workflowId = ?)"
    ).run(wfId);
  }
  if (tables.has("execution_entity")) {
    db.prepare("DELETE FROM execution_entity WHERE workflowId = ?").run(wfId);
  }
  if (tables.has("workflow_history")) {
    db.prepare("DELETE FROM workflow_history WHERE workflowId = ?").run(wfId);
  }
  if (tables.has("workflow_publish_history")) {
    db.prepare("DELETE FROM workflow_publish_history WHERE workflowId = ?").run(wfId);
  }
  if (tables.has("shared_workflow")) {
    db.prepare("DELETE FROM shared_workflow WHERE workflowId = ?").run(wfId);
  }
  if (tables.has("workflow_statistics")) {
    db.prepare("DELETE FROM workflow_statistics WHERE workflowId = ?").run(wfId);
  }
  if (tables.has("workflow_entity")) {
    db.prepare("DELETE FROM workflow_entity WHERE id = ?").run(wfId);
  }
  if (tables.has("shared_credentials")) {
    db.prepare("DELETE FROM shared_credentials WHERE credentialsId = ?").run(credId);
  }
  if (tables.has("credentials_entity")) {
    db.prepare("DELETE FROM credentials_entity WHERE id = ?").run(credId);
  }
} catch {}
JS
}

cleanup() {
    local rc=$?
    cleanup_n8n
    cleanup_db
    exit "$rc"
}
trap cleanup EXIT

echo "=== 1. Static contract: daily-junior-it-cards.json ==="
python3 - <<'PY'
import json
import pathlib

wf_path = pathlib.Path("n8n/workflows/daily-junior-it-cards.json")
assert wf_path.exists(), "Missing n8n/workflows/daily-junior-it-cards.json"
raw_wf = wf_path.read_text(encoding="utf-8")
wf = json.loads(raw_wf)

assert wf.get("id") == "DailyJrCards001", f"Unexpected workflow id: {wf.get('id')}"
assert wf.get("active") is True, "Workflow must be active"

settings = wf.get("settings", {})
assert settings.get("timezone") == "Europe/Rome", settings
assert settings.get("saveDataSuccessExecution") == "none", settings
assert settings.get("saveDataErrorExecution") == "all", settings
assert settings.get("saveManualExecutions") is True, settings
assert settings.get("saveExecutionProgress") is False, settings

nodes = {n["name"]: n for n in wf.get("nodes", [])}
for n in wf.get("nodes", []):
    assert n.get("type") != "n8n-nodes-base.code", f"Code node disallowed: {n}"

for req in (
    "Schedule Trigger (00:20 Europe/Rome)",
    "When clicking Execute workflow",
    "Prepare Brief & Chart",
    "If Should Send",
    "HTTP POST QuickChart PNG",
    "If Chart PNG Ready",
    "Send Telegram Chart Photo",
    "Send Telegram Brief Fallback",
    "Get Card Batches",
    "If LLM Configured",
    "HTTP POST LLM Card Batch",
    "Format Card Messages",
    "Send Telegram Card Batch",
    "Record Cards Outcome",
):
    assert req in nodes, f"Missing node: {req}"

sched = nodes["Schedule Trigger (00:20 Europe/Rome)"]["parameters"]["rule"]["interval"][0]
assert sched.get("field") == "days" and sched.get("daysInterval") == 1, sched
assert sched.get("triggerAtHour") == 0 and sched.get("triggerAtMinute") == 20, sched

for tg_name in ("Send Telegram Chart Photo", "Send Telegram Brief Fallback", "Send Telegram Card Batch"):
    tg = nodes[tg_name]
    assert tg.get("credentials", {}).get("telegramApi") == {
        "id": "TelegramBotCred1",
        "name": "Telegram Digest Bot",
    }, (tg_name, tg.get("credentials"))
    assert "$env.TELEGRAM_CHAT_ID" in tg["parameters"].get("chatId", ""), tg_name

for forbidden in ("sk-or-", "sk-", "bot123456", "855051929"):
    assert forbidden not in raw_wf, f"Secret/personal literal found in workflow JSON: {forbidden}"

print("daily-junior-it-cards.json static contract OK")
PY
pass "daily-junior-it-cards.json static contract verified"

echo "=== 2. Live n8n published workflow check ==="
docker exec -i n8n node - "$WF_ID" "$DIGEST_WF_ID" <<'JS'
const { DatabaseSync } = require("node:sqlite");
const [cardsWfId, digestWfId] = process.argv.slice(2);
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
for (const id of [cardsWfId, digestWfId]) {
  const wf = db.prepare("SELECT id, name, active, activeVersionId, settings FROM workflow_entity WHERE id = ?").get(id);
  if (!wf || wf.active !== 1 || !wf.activeVersionId) {
    console.error("Workflow not published/active:", id, wf);
    process.exit(1);
  }
  const s = JSON.parse(wf.settings || "{}");
  if (s.saveDataSuccessExecution !== "none" || s.saveDataErrorExecution !== "all" || s.saveManualExecutions !== true) {
    console.error("Unexpected retention settings:", id, s);
    process.exit(1);
  }
}
console.log("Both DailyJrCards001 and DailyTgDig00001 are active and published");
JS
pass "Live n8n workflow publication and retention settings verified"

echo "=== 3. SQL seam (BEGIN ... ROLLBACK): SECURITY INVOKER, chart, batches, formatter & outcome ==="
psql_owner <<'SQL'
BEGIN;

DO $$
DECLARE
    v_bad_funcs TEXT;
    v_bad_views TEXT;
    v_chart RECORD;
    v_chart_again RECORD;
    v_batch_count INTEGER;
    v_b1 RECORD;
    v_b2 RECORD;
    v_fmt_ok RECORD;
    v_fmt_bad RECORD;
    v_out RECORD;
BEGIN
    SELECT string_agg(p.proname, ', ')
    INTO v_bad_funcs
    FROM pg_proc p
    WHERE p.pronamespace = 'public'::regnamespace
      AND p.proname IN (
          'escape_telegram_html',
          'prepare_daily_junior_it_brief_chart',
          'get_daily_junior_it_card_batches',
          'format_daily_junior_it_card_batch_messages',
          'record_daily_junior_it_cards_outcome'
      )
      AND (
          p.prosecdef IS TRUE
          OR p.proconfig IS NULL
          OR NOT ('search_path=public, pg_temp' = ANY(p.proconfig))
      );
    IF v_bad_funcs IS NOT NULL THEN
        RAISE EXCEPTION 'Functions failing SECURITY INVOKER / search_path check: %', v_bad_funcs;
    END IF;

    SELECT string_agg(c.relname, ', ')
    INTO v_bad_views
    FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace
      AND c.relkind = 'v'
      AND c.relname = 'v_daily_junior_it_card_runs'
      AND (c.reloptions IS NULL OR NOT ('security_invoker=true' = ANY(c.reloptions)));
    IF v_bad_views IS NOT NULL THEN
        RAISE EXCEPTION 'View missing security_invoker=true: %', v_bad_views;
    END IF;

    IF NOT has_table_privilege('grafana_reader', 'v_daily_junior_it_card_runs', 'SELECT') THEN
        RAISE EXCEPTION 'grafana_reader missing SELECT on v_daily_junior_it_card_runs';
    END IF;

    INSERT INTO job_listings (
        source, source_id, title, company, location, description, url,
        salary_raw_min, salary_raw_max, salary_raw_currency, salary_raw_period, first_seen, removed
    )
    VALUES
        ('tdd_cards', 'j1', 'Junior Backend Engineer <API> & More', 'Acme & Co "Test"', 'Remote', '<p>Build APIs with Python, PostgreSQL &amp; Docker. Must know SQL.</p>', 'https://example.invalid/jobs/1?a=1&b=2', 42000, 52000, 'EUR', 'year', TIMESTAMPTZ '2099-01-16 09:00:00+01', FALSE),
        ('tdd_cards', 'j2', 'Junior Data Engineer', 'Beta Corp', 'Berlin', 'Python and SQL pipelines.', 'https://example.invalid/jobs/2', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 10:00:00+01', FALSE),
        ('tdd_cards', 'j3', 'Working Student Software Developer', 'Gamma GmbH', 'Munich', 'TypeScript, React, Git. German required.', 'https://example.invalid/jobs/3', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 11:00:00+01', FALSE),
        ('tdd_cards', 'j4', 'Platform Engineer Intern', 'Delta Labs', 'Remote', 'Kubernetes and Terraform exposure.', 'https://example.invalid/jobs/4', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 12:00:00+01', FALSE),
        ('tdd_cards', 'j5', 'Junior QA Engineer', 'Epsilon Ltd', 'London', 'Automated testing with Python.', 'https://example.invalid/jobs/5', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 13:00:00+01', FALSE),
        ('tdd_cards', 'j6', 'Junior Cloud Engineer', 'Zeta Inc', 'Remote', 'Linux and AWS operations.', 'https://example.invalid/jobs/6', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 14:00:00+01', FALSE),
        ('tdd_cards', 'j7', 'Junior DevOps Engineer', 'Eta Org', 'Amsterdam', 'CI/CD with GitHub Actions.', 'https://example.invalid/jobs/7', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 15:00:00+01', FALSE),
        ('tdd_cards', 'nonit1', 'Junior Account Executive', 'SalesCo', 'Remote', 'B2B software sales role mentioning Python.', 'https://example.invalid/jobs/nonit', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 16:00:00+01', FALSE);

    SELECT * INTO v_chart FROM prepare_daily_junior_it_brief_chart(DATE '2099-01-16', 15);
    IF NOT v_chart.should_send OR v_chart.already_delivered OR v_chart.cohort_size <> 7 OR v_chart.cards_selected <> 7 THEN
        RAISE EXCEPTION 'Unexpected chart prep: %', v_chart;
    END IF;
    IF v_chart.chart_request_body->'chart'->>'type' <> 'horizontalBar' OR char_length(v_chart.chart_caption) > 1024 THEN
        RAISE EXCEPTION 'Invalid QuickChart body or caption length (%): %', char_length(v_chart.chart_caption), v_chart.chart_request_body;
    END IF;

    SELECT COUNT(*) INTO v_batch_count FROM get_daily_junior_it_card_batches(DATE '2099-01-16', 5, 15, 'mock-model');
    IF v_batch_count <> 2 THEN
        RAISE EXCEPTION 'Expected 2 batches for 7 cards, got %', v_batch_count;
    END IF;

    SELECT * INTO v_b1 FROM get_daily_junior_it_card_batches(DATE '2099-01-16', 5, 15, 'mock-model') WHERE batch_index = 1;
    SELECT * INTO v_b2 FROM get_daily_junior_it_card_batches(DATE '2099-01-16', 5, 15, 'mock-model') WHERE batch_index = 2;
    IF jsonb_array_length(v_b1.batch_cards) <> 5 OR jsonb_array_length(v_b2.batch_cards) <> 2 THEN
        RAISE EXCEPTION 'Unexpected batch card counts: b1=%, b2=%', jsonb_array_length(v_b1.batch_cards), jsonb_array_length(v_b2.batch_cards);
    END IF;
    IF v_b1.batch_cards->0->>'source_id' <> 'j1' THEN
        RAISE EXCEPTION 'Expected salary-disclosed listing j1 first, got %', v_b1.batch_cards->0;
    END IF;
    IF (v_b1.llm_request_body->'messages'->1->>'content') ~ '<p>' THEN
        RAISE EXCEPTION 'HTML tag not stripped from description_excerpt';
    END IF;

    SELECT * INTO v_fmt_ok
    FROM format_daily_junior_it_card_batch_messages(
        DATE '2099-01-16',
        v_b1.batch_cards,
        '```json
[
  {"card_id": 1, "role_summary": "Build backend APIs & services.", "requirements": ["Python", "SQL", "<Docker>"], "nice_to_have": [], "notes": null},
  {"card_id": 2, "role_summary": "Develop data pipelines.", "requirements": ["Python", "SQL"], "nice_to_have": [], "notes": null},
  {"card_id": 3, "role_summary": "Frontend student dev.", "requirements": ["TypeScript", "React"], "nice_to_have": ["Git"], "notes": "Working student; German required"},
  {"card_id": 4, "role_summary": "Platform engineering internship.", "requirements": ["Kubernetes"], "nice_to_have": ["Terraform"], "notes": "Internship"},
  {"card_id": 5, "role_summary": "Write automated QA suites.", "requirements": ["Python"], "nice_to_have": [], "notes": null}
]
```',
        NULL
    )
    ORDER BY message_index
    LIMIT 1;
    IF v_fmt_ok.llm_enriched_count <> 5 OR v_fmt_ok.fallback_count <> 0 OR v_fmt_ok.batch_llm_called <> 1 THEN
        RAISE EXCEPTION 'Unexpected LLM format stats: %', v_fmt_ok;
    END IF;
    IF char_length(v_fmt_ok.message_html) > 3800 OR position('&lt;API&gt;' IN v_fmt_ok.message_html) = 0 OR position('€42k–€52k/yr' IN v_fmt_ok.message_html) = 0 THEN
        RAISE EXCEPTION 'HTML escaping or salary formatting failed: %', v_fmt_ok.message_html;
    END IF;

    SELECT * INTO v_fmt_bad
    FROM format_daily_junior_it_card_batch_messages(DATE '2099-01-16', v_b2.batch_cards, 'not valid json', NULL)
    ORDER BY message_index
    LIMIT 1;
    IF v_fmt_bad.llm_enriched_count <> 0 OR v_fmt_bad.fallback_count <> 2 OR v_fmt_bad.batch_llm_called <> 1 THEN
        RAISE EXCEPTION 'Unexpected fallback format stats: %', v_fmt_bad;
    END IF;

    SELECT * INTO v_out
    FROM record_daily_junior_it_cards_outcome(DATE '2099-01-16', TRUE, 2, 2, 5, 2, '999000111', NULL);
    IF v_out.delivery_status <> 'delivered' OR NOT v_out.chart_sent OR v_out.messages_sent <> 2 THEN
        RAISE EXCEPTION 'Unexpected outcome record: %', v_out;
    END IF;

    SELECT * INTO v_chart_again FROM prepare_daily_junior_it_brief_chart(DATE '2099-01-16', 15);
    IF NOT v_chart_again.already_delivered OR v_chart_again.should_send THEN
        RAISE EXCEPTION 'Expected already_delivered idempotency guard, got %', v_chart_again;
    END IF;
END
$$;

ROLLBACK;
SQL
pass "SQL seam (chart prep, batching, escaping, LLM+fallback formatting, outcome idempotency) verified"

echo "=== 4. Live mock E2E test via n8n execute (QuickChart + 2 LLM batches + Telegram) ==="
cleanup_n8n
cleanup_db

docker exec -i n8n node -e '
const fs = require("node:fs");
fs.writeFileSync("/tmp/tdd_cards_mock.js", fs.readFileSync(0, "utf8"), "utf8");
' <<'JS'
const http = require("node:http");
const fs = require("node:fs");

const portFile = "/tmp/tdd_cards_mock.port";
const pidFile = "/tmp/tdd_cards_mock.pid";
const logFile = "/tmp/tdd_cards_mock.jsonl";

// Valid 1x1 transparent PNG
const TINY_PNG = Buffer.from(
  "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=",
  "base64"
);

fs.writeFileSync(pidFile, String(process.pid), "utf8");

const server = http.createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const rawBuf = Buffer.concat(chunks);
    const rawBody = rawBuf.toString("utf8");
    const urlObj = new URL(req.url, "http://127.0.0.1");
    const pathname = urlObj.pathname;

    if (req.method === "POST" && pathname === "/chart") {
      fs.appendFileSync(logFile, JSON.stringify({ kind: "quickchart", bytes: rawBuf.length }) + "\n");
      res.writeHead(200, { "Content-Type": "image/png" });
      res.end(TINY_PNG);
      return;
    }

    if (req.method === "POST" && pathname === "/v1/chat/completions") {
      const body = JSON.parse(rawBody || "{}");
      const inputCards = JSON.parse(body.messages[1].content);
      fs.appendFileSync(
        logFile,
        JSON.stringify({ kind: "llm", card_ids: inputCards.map((c) => c.card_id) }) + "\n"
      );
      const out = inputCards.map((c) => ({
        card_id: c.card_id,
        role_summary: `Build software for ${c.company} (#${c.card_id}).`,
        requirements: ["Python", "SQL"],
        nice_to_have: ["Docker"],
        notes: c.card_id === 3 ? "Working student" : null,
      }));
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ choices: [{ message: { content: JSON.stringify(out) } }] }));
      return;
    }

    if (req.method === "POST" && /^\/bot[^/]+\/(sendPhoto|sendMessage)$/i.test(pathname)) {
      const op = pathname.endsWith("sendPhoto") ? "sendPhoto" : "sendMessage";
      fs.appendFileSync(logFile, JSON.stringify({ kind: "telegram", op, bytes: rawBuf.length }) + "\n");
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          ok: true,
          result: {
            message_id: op === "sendPhoto" ? 5001 : 5002,
            chat: { id: 999000111, type: "private" },
            date: 4072176000,
          },
        })
      );
      return;
    }

    res.writeHead(404, { "Content-Type": "application/json" });
    res.end(JSON.stringify({ ok: false, description: "not found: " + pathname }));
  });
});

server.listen(0, "127.0.0.1", () => {
  fs.writeFileSync(portFile + ".tmp", String(server.address().port), "utf8");
  fs.renameSync(portFile + ".tmp", portFile);
});
JS

docker exec -d n8n node /tmp/tdd_cards_mock.js

MOCK_PORT=""
for _ in $(seq 1 50); do
    MOCK_PORT="$(docker exec n8n node -e '
const fs = require("node:fs");
try { process.stdout.write(fs.readFileSync("/tmp/tdd_cards_mock.port", "utf8").trim()); } catch {}
' 2>/dev/null || true)"
    [[ -n "$MOCK_PORT" ]] && break
    sleep 0.1
done
[[ -n "$MOCK_PORT" ]] || fail "Mock HTTP server inside n8n failed to start"

python3 - "$MOCK_PORT" "$TEST_WF_ID" "$TEST_CRED_ID" <<'PY'
import json
import pathlib
import subprocess
import sys

mock_port, test_wf_id, test_cred_id = sys.argv[1:4]

cred_payload = [{
    "id": test_cred_id,
    "name": "TDD Mock Telegram Cards Bot",
    "type": "telegramApi",
    "data": {
        "accessToken": "123456:TDD_MOCK_CARDS_TOKEN",
        "baseUrl": f"http://127.0.0.1:{mock_port}",
    },
}]
subprocess.run(
    ["docker", "exec", "-i", "n8n", "node", "-e",
     'const fs=require("node:fs"); fs.writeFileSync("/tmp/tdd_cards_cred.json", fs.readFileSync(0,"utf8"));'],
    input=json.dumps(cred_payload),
    text=True,
    check=True,
)

wf = json.loads(pathlib.Path("n8n/workflows/daily-junior-it-cards.json").read_text(encoding="utf-8"))
wf["id"] = test_wf_id
wf["name"] = "TDD Daily Junior IT Brief & Cards Clone"
wf["active"] = False
swapped = 0
for node in wf["nodes"]:
    if node.get("type") == "n8n-nodes-base.telegram":
        node["credentials"] = {
            "telegramApi": {
                "id": test_cred_id,
                "name": "TDD Mock Telegram Cards Bot",
            }
        }
        swapped += 1
assert swapped == 3, f"Expected 3 Telegram nodes swapped, got {swapped}"

subprocess.run(
    ["docker", "exec", "-i", "n8n", "node", "-e",
     'const fs=require("node:fs"); fs.writeFileSync("/tmp/tdd_cards_wf.json", fs.readFileSync(0,"utf8"));'],
    input=json.dumps([wf]),
    text=True,
    check=True,
)
PY

docker exec -e N8N_RUNNERS_BROKER_PORT=5682 n8n n8n import:credentials --input=/tmp/tdd_cards_cred.json >/dev/null
docker exec -e N8N_RUNNERS_BROKER_PORT=5682 n8n n8n import:workflow --input=/tmp/tdd_cards_wf.json >/dev/null

psql_owner <<'SQL'
INSERT INTO job_listings (source, source_id, title, company, location, description, url, salary_raw_min, salary_raw_max, salary_raw_currency, salary_raw_period, first_seen, removed)
VALUES
    ('tdd_cards', 'e1', 'Junior Python Developer', 'Co1', 'Remote', 'Python and SQL role.', 'https://example.invalid/e1', 40000, 50000, 'EUR', 'year', TIMESTAMPTZ '2099-01-16 09:00:00+01', FALSE),
    ('tdd_cards', 'e2', 'Junior Backend Engineer', 'Co2', 'Berlin', 'Go and Docker.', 'https://example.invalid/e2', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 10:00:00+01', FALSE),
    ('tdd_cards', 'e3', 'Working Student Frontend Developer', 'Co3', 'Munich', 'React and TypeScript.', 'https://example.invalid/e3', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 11:00:00+01', FALSE),
    ('tdd_cards', 'e4', 'Junior Cloud Engineer', 'Co4', 'Remote', 'AWS and Terraform.', 'https://example.invalid/e4', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 12:00:00+01', FALSE),
    ('tdd_cards', 'e5', 'Junior QA Engineer', 'Co5', 'Paris', 'Playwright and Python.', 'https://example.invalid/e5', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 13:00:00+01', FALSE),
    ('tdd_cards', 'e6', 'Junior Platform Engineer', 'Co6', 'Remote', 'Kubernetes and Linux.', 'https://example.invalid/e6', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 14:00:00+01', FALSE),
    ('tdd_cards', 'e7', 'Junior Data Engineer', 'Co7', 'Remote', 'SQL and Airflow.', 'https://example.invalid/e7', NULL, NULL, NULL, NULL, TIMESTAMPTZ '2099-01-16 15:00:00+01', FALSE);
SQL

run_cloned_cards() {
    docker exec \
        -e N8N_RUNNERS_BROKER_PORT=5682 \
        -e DIGEST_REPORT_DATE="$TEST_DATE" \
        -e QUICKCHART_URL="http://127.0.0.1:${MOCK_PORT}/chart" \
        -e DIGEST_LLM_BASE_URL="http://127.0.0.1:${MOCK_PORT}/v1" \
        -e DIGEST_LLM_MODEL="mock-gpt" \
        -e DIGEST_LLM_API_KEY="" \
        -e TELEGRAM_CHAT_ID="999000111" \
        n8n n8n execute --id="$TEST_WF_ID" >/dev/null
}

read_mock_logs() {
    docker exec n8n node -e '
const fs = require("node:fs");
try { process.stdout.write(fs.readFileSync("/tmp/tdd_cards_mock.jsonl", "utf8")); } catch {}
'
}

fetch_run_row() {
    psql_owner_at <<< "SELECT row_to_json(r)::text FROM daily_junior_it_card_runs r WHERE r.report_date = DATE '$TEST_DATE';"
}

# Run 1
run_cloned_cards
r1_logs="$(read_mock_logs)"
r1_row="$(fetch_run_row)"
python3 - "$r1_logs" "$r1_row" <<'PY'
import json
import sys

logs = [json.loads(line) for line in sys.argv[1].splitlines() if line.strip()]
row = json.loads(sys.argv[2])

qc = [c for c in logs if c["kind"] == "quickchart"]
llm = [c for c in logs if c["kind"] == "llm"]
photos = [c for c in logs if c["kind"] == "telegram" and c["op"] == "sendPhoto"]
msgs = [c for c in logs if c["kind"] == "telegram" and c["op"] == "sendMessage"]

assert len(qc) == 1, qc
assert len(photos) == 1, photos
assert len(llm) == 3, llm
assert llm[0]["card_ids"] == [1, 2, 3] and llm[1]["card_ids"] == [4, 5, 6] and llm[2]["card_ids"] == [7], llm
assert len(msgs) >= 3, msgs

assert row["delivery_status"] == "delivered", row
assert row["chart_sent"] is True, row
assert row["llm_batch_calls"] == 3, row
assert row["llm_cards_enriched"] == 7, row
assert row["fallback_cards"] == 0, row
assert row["messages_sent"] == len(msgs), row
print("[PASS] Run 1: QuickChart PNG + sendPhoto + 3 LLM batches (7 cards) + delivered")
PY

# Run 2 (idempotent skip)
run_cloned_cards
r2_logs="$(read_mock_logs)"
python3 - "$r1_logs" "$r2_logs" <<'PY'
import sys
assert sys.argv[1] == sys.argv[2], "Rerun after delivery must make 0 external calls"
print("[PASS] Run 2 (idempotent skip): 0 duplicate QuickChart, LLM, or Telegram calls")
PY

echo "=== 5. Cleanup & zero-leak verification ==="
cleanup_n8n
cleanup_db

db_leaks="$(psql_owner_at <<'SQL'
SELECT
    (SELECT COUNT(*) FROM job_listings WHERE source LIKE 'tdd_cards%')
    || ',' || (SELECT COUNT(*) FROM daily_junior_it_card_runs WHERE report_date = DATE '2099-01-16');
SQL
)"
[[ "$db_leaks" == "0,0" ]] || fail "Postgres test fixtures leaked: $db_leaks"

docker exec -i n8n node - "$WF_ID" "$TEST_WF_ID" "$TEST_CRED_ID" <<'JS'
const { DatabaseSync } = require("node:sqlite");
const [prodWfId, testWfId, testCredId] = process.argv.slice(2);
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
const wfCnt = db.prepare("SELECT COUNT(*) AS c FROM workflow_entity WHERE id = ?").get(testWfId).c;
const credCnt = db.prepare("SELECT COUNT(*) AS c FROM credentials_entity WHERE id = ?").get(testCredId).c;
const execCnt = db.prepare("SELECT COUNT(*) AS c FROM execution_entity WHERE workflowId = ?").get(testWfId).c;
if (wfCnt !== 0 || credCnt !== 0 || execCnt !== 0) {
  console.error("n8n SQLite test entities leaked:", { wfCnt, credCnt, execCnt });
  process.exit(1);
}
const prod = db.prepare("SELECT id, active, activeVersionId FROM workflow_entity WHERE id = ?").get(prodWfId);
if (!prod || prod.active !== 1 || !prod.activeVersionId) {
  console.error("Production workflow missing or deactivated:", prod);
  process.exit(1);
}
console.log("n8n SQLite zero-leak verified:", { wfCnt, credCnt, execCnt, prodActive: prod.active });
JS
pass "Zero synthetic rows or temporary n8n artifacts leaked"

echo "ALL JUNIOR IT CARDS VERIFICATION CHECKS PASSED."

