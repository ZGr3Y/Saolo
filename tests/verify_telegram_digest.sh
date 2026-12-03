#!/usr/bin/env bash
# Ticket #14: Scheduled n8n Telegram digest workflow, idempotent delivery guard,
# single-call LLM / fallback integration, and zero-leak E2E verification.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

WF_ID="DailyTgDig00001"
TEST_WF_ID="TddTgDig000001"
TEST_CRED_ID="TddMockTgCred001"
TEST_DATE="2099-01-15"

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
DELETE FROM daily_junior_it_digests
WHERE report_date IN (DATE '2099-01-14', DATE '2099-01-15');
DELETE FROM ingestion_source_daily_status
WHERE report_date IN (DATE '2099-01-14', DATE '2099-01-15');
DELETE FROM job_listings
WHERE source LIKE 'tdd_14%';
SQL
}

cleanup_n8n() {
    docker exec -i n8n node - "$TEST_WF_ID" "$TEST_CRED_ID" <<'JS' >/dev/null 2>&1 || true
const fs = require("node:fs");
const { DatabaseSync } = require("node:sqlite");
const [wfId, credId] = process.argv.slice(2);
try {
  const pid = Number(fs.readFileSync("/tmp/tdd_tg_mock.pid", "utf8").trim());
  if (Number.isInteger(pid) && pid > 0) process.kill(pid, "SIGTERM");
} catch {}
for (const f of [
  "/tmp/tdd_tg_mock.js",
  "/tmp/tdd_tg_mock.pid",
  "/tmp/tdd_tg_mock.port",
  "/tmp/tdd_tg_mock.port.tmp",
  "/tmp/tdd_tg_mock.jsonl",
  "/tmp/tdd_tg_mode.txt",
  "/tmp/tdd_tg_cred.json",
  "/tmp/tdd_tg_wf.json",
]) {
  try { fs.unlinkSync(f); } catch {}
}
try {
  const db = new DatabaseSync("/home/node/.n8n/database.sqlite");
  db.exec("PRAGMA busy_timeout = 5000;");
  const tables = new Set(
    db.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").all().map((r) => r.name)
  );
  if (tables.has("execution_data") && tables.has("execution_entity")) {
    db.prepare("DELETE FROM execution_data WHERE executionId IN (SELECT id FROM execution_entity WHERE workflowId = ?)").run(wfId);
  }
  if (tables.has("execution_metadata") && tables.has("execution_entity")) {
    db.prepare("DELETE FROM execution_metadata WHERE executionId IN (SELECT id FROM execution_entity WHERE workflowId = ?)").run(wfId);
  }
  for (const [tbl, col] of [
    ["execution_entity", "workflowId"],
    ["workflow_publish_history", "workflowId"],
    ["workflow_history", "workflowId"],
    ["shared_workflow", "workflowId"],
    ["workflow_statistics", "workflowId"],
    ["webhook_entity", "workflowId"],
    ["workflows_tags", "workflowId"],
  ]) {
    if (tables.has(tbl)) {
      db.prepare(`DELETE FROM "${tbl}" WHERE "${col}" = ?`).run(wfId);
    }
  }
  if (tables.has("workflow_entity")) {
    db.prepare("DELETE FROM workflow_entity WHERE id = ?").run(wfId);
  }
  for (const [tbl, col] of [
    ["shared_credentials", "credentialsId"],
    ["credentials_entity", "id"],
  ]) {
    if (tables.has(tbl)) {
      db.prepare(`DELETE FROM "${tbl}" WHERE "${col}" = ?`).run(credId);
    }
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

echo "=== 1. Static contract: compose.yaml, .env.example & daily-telegram-digest.json ==="
python3 - <<'PY'
import json
import pathlib
import re
import sys

try:
    import yaml
except ImportError:
    yaml = None

compose_path = pathlib.Path("compose.yaml")
compose_raw = compose_path.read_text(encoding="utf-8")
if yaml is None:
    sys.exit("PyYAML is required to validate compose.yaml")

compose = yaml.safe_load(compose_raw)
n8n_svc = compose.get("services", {}).get("n8n", {})
n8n_env = n8n_svc.get("environment", {})

expected_env = {
    "GENERIC_TIMEZONE": "${GENERIC_TIMEZONE:-Europe/Rome}",
    "TZ": "${GENERIC_TIMEZONE:-Europe/Rome}",
    "EXECUTIONS_DATA_PRUNE": "true",
    "EXECUTIONS_DATA_MAX_AGE": "24",
    "EXECUTIONS_DATA_PRUNE_MAX_COUNT": "100",
    "EXECUTIONS_DATA_SAVE_ON_SUCCESS": "none",
    "EXECUTIONS_DATA_SAVE_ON_ERROR": "all",
    "EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS": "true",
    "EXECUTIONS_DATA_SAVE_ON_PROGRESS": "false",
    "N8N_DIAGNOSTICS_ENABLED": "false",
    "N8N_VERSION_NOTIFICATIONS_ENABLED": "false",
    "N8N_PERSONALIZATION_ENABLED": "false",
    "N8N_HIRING_BANNER_ENABLED": "false",
    "N8N_BLOCK_ENV_ACCESS_IN_NODE": "false",
    "DIGEST_LLM_BASE_URL": "${DIGEST_LLM_BASE_URL:-}",
    "DIGEST_LLM_MODEL": "${DIGEST_LLM_MODEL:-}",
    "DIGEST_LLM_API_KEY": "${DIGEST_LLM_API_KEY:-}",
    "TELEGRAM_CHAT_ID": "${TELEGRAM_CHAT_ID:-}",
}
for key, want in expected_env.items():
    got = n8n_env.get(key)
    if str(got) != want or not isinstance(got, str):
        sys.exit(f"compose.yaml services.n8n.environment.{key}={got!r}, expected {want!r}")

extra_hosts = n8n_svc.get("extra_hosts") or []
if "host.docker.internal:host-gateway" not in extra_hosts:
    sys.exit(f"compose.yaml services.n8n.extra_hosts missing host.docker.internal:host-gateway: {extra_hosts}")

if n8n_svc.get("mem_limit") != "1536m":
    sys.exit(f"compose.yaml services.n8n.mem_limit={n8n_svc.get('mem_limit')!r}")
if n8n_svc.get("pids_limit") != 256:
    sys.exit(f"compose.yaml services.n8n.pids_limit={n8n_svc.get('pids_limit')!r}")
if "no-new-privileges:true" not in (n8n_svc.get("security_opt") or []):
    sys.exit("compose.yaml services.n8n missing no-new-privileges:true")
if "127.0.0.1:5678:5678" not in (n8n_svc.get("ports") or []):
    sys.exit("compose.yaml services.n8n missing 127.0.0.1:5678:5678")
if "n8n_data:/home/node/.n8n" not in (n8n_svc.get("volumes") or []):
    sys.exit("compose.yaml services.n8n missing n8n_data volume")
if "jobs-net" not in (n8n_svc.get("networks") or []):
    sys.exit("compose.yaml services.n8n missing jobs-net network")
if not n8n_svc.get("healthcheck"):
    sys.exit("compose.yaml services.n8n missing healthcheck")

env_example = pathlib.Path(".env.example").read_text(encoding="utf-8")
for req_line in (
    "POSTGRES_DB=",
    "POSTGRES_USER=",
    "POSTGRES_PASSWORD=",
    "GRAFANA_READER_PASSWORD=",
    "GENERIC_TIMEZONE=",
    "DIGEST_LLM_BASE_URL=",
    "DIGEST_LLM_MODEL=",
    "DIGEST_LLM_API_KEY=",
    "TELEGRAM_CHAT_ID=",
):
    if req_line not in env_example:
        sys.exit(f".env.example missing {req_line}")

if "host.docker.internal:11434/v1" not in env_example or "host.docker.internal:8080/v1" not in env_example:
    sys.exit(".env.example must document local Ollama / llama.cpp host.docker.internal URLs")
if "Telegram Digest Bot" not in env_example:
    sys.exit(".env.example must explain storing bot token in n8n Credentials (Telegram Digest Bot)")

for line in env_example.splitlines():
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        continue
    if stripped.startswith(("DIGEST_LLM_BASE_URL=", "DIGEST_LLM_MODEL=", "DIGEST_LLM_API_KEY=", "TELEGRAM_CHAT_ID=")):
        _, val = stripped.split("=", 1)
        if val.strip():
            sys.exit(f".env.example must leave {stripped} empty by default")

if re.search(r"\d{8,}:[A-Za-z0-9_-]{20,}", env_example) or re.search(r"sk-[A-Za-z0-9]{10,}", env_example):
    sys.exit(".env.example contains secret-like token pattern")

wf_path = pathlib.Path("n8n/workflows/daily-telegram-digest.json")
if not wf_path.is_file():
    sys.exit(f"Missing workflow file: {wf_path}")
wf_raw = wf_path.read_text(encoding="utf-8")
if re.search(r"\d{8,}:[A-Za-z0-9_-]{20,}", wf_raw) or re.search(r"sk-[A-Za-z0-9]{10,}", wf_raw):
    sys.exit("daily-telegram-digest.json contains secret-like token or API key pattern")

wf = json.loads(wf_raw)
if wf.get("id") != "DailyTgDig00001":
    sys.exit(f"Workflow id mismatch: {wf.get('id')!r}")
if wf.get("name") != "Daily Junior IT Telegram Digest":
    sys.exit(f"Workflow name mismatch: {wf.get('name')!r}")
if wf.get("active") is not True:
    sys.exit(f"Workflow active must be True: {wf.get('active')!r}")

settings = wf.get("settings", {})
expected_settings = {
    "executionOrder": "v1",
    "binaryMode": "separate",
    "timezone": "Europe/Rome",
    "saveDataSuccessExecution": "none",
    "saveDataErrorExecution": "all",
    "saveManualExecutions": True,
    "saveExecutionProgress": False,
}
for k, v in expected_settings.items():
    if settings.get(k) != v:
        sys.exit(f"Workflow settings.{k}={settings.get(k)!r}, expected {v!r}")

nodes = wf.get("nodes", [])
if len(nodes) != 12:
    sys.exit(f"Expected 12 native nodes, found {len(nodes)}")
for n in nodes:
    if n.get("type") in ("n8n-nodes-base.code", "n8n-nodes-base.function", "n8n-nodes-base.functionItem"):
        sys.exit(f"Forbidden Code/Function node found: {n.get('name')} ({n.get('type')})")

node_ids = [n.get("id") for n in nodes]
if len(node_ids) != len(set(node_ids)):
    sys.exit("Duplicate node IDs in workflow")
by_name = {n["name"]: n for n in nodes}
if len(by_name) != len(nodes):
    sys.exit("Duplicate node names in workflow")

sched = by_name.get("Schedule Trigger (00:15 Europe/Rome)")
if not sched or sched.get("type") != "n8n-nodes-base.scheduleTrigger" or sched.get("typeVersion") != 1.4:
    sys.exit(f"Invalid schedule trigger node: {sched}")
if sched["parameters"].get("rule", {}).get("interval") != [
    {"field": "days", "daysInterval": 1, "triggerAtHour": 0, "triggerAtMinute": 15}
]:
    sys.exit(f"Unexpected schedule interval: {sched['parameters']}")

manual = by_name.get("When clicking Execute workflow")
if not manual or manual.get("type") != "n8n-nodes-base.manualTrigger":
    sys.exit(f"Invalid manual trigger node: {manual}")

for pg_name, fn_name in (
    ("Prepare Daily Digest", "prepare_daily_junior_it_digest"),
    ("Finalize Daily Digest", "finalize_daily_junior_it_digest"),
    ("Record Delivery Success", "mark_daily_digest_delivered"),
    ("Record Delivery Error", "mark_daily_digest_delivery_failed"),
):
    pg = by_name.get(pg_name)
    if not pg or pg.get("type") != "n8n-nodes-base.postgres" or pg.get("typeVersion") != 2.8:
        sys.exit(f"Invalid postgres node {pg_name}: {pg}")
    if pg.get("credentials", {}).get("postgres") != {"id": "Nnw9FouOjSIkbRP0", "name": "Postgres account"}:
        sys.exit(f"Unexpected Postgres credential on {pg_name}: {pg.get('credentials')}")
    if fn_name not in pg["parameters"].get("query", ""):
        sys.exit(f"Postgres node {pg_name} missing SQL call {fn_name}")

http_node = by_name.get("HTTP POST LLM Chat Completions")
if not http_node or http_node.get("type") != "n8n-nodes-base.httpRequest" or http_node.get("typeVersion") != 4.5:
    sys.exit(f"Invalid HTTP LLM node: {http_node}")
if http_node.get("retryOnFail") is not False or http_node.get("onError") != "continueRegularOutput":
    sys.exit(f"HTTP LLM node must have retryOnFail=false and onError=continueRegularOutput: {http_node}")
hp = http_node["parameters"]
if hp.get("method") != "POST" or "/chat/completions" not in hp.get("url", "") or "$env.DIGEST_LLM_BASE_URL" not in hp.get("url", ""):
    sys.exit(f"Invalid HTTP LLM method/url: {hp}")
if hp.get("sendBody") is not True or hp.get("contentType") != "json" or hp.get("specifyBody") != "json":
    sys.exit(f"HTTP LLM node missing JSON body flags: {hp}")
if "$env.DIGEST_LLM_API_KEY" not in hp.get("jsonHeaders", "") or "Authorization" not in hp.get("jsonHeaders", ""):
    sys.exit(f"HTTP LLM node missing conditional Bearer header: {hp.get('jsonHeaders')}")
resp_opts = hp.get("options", {}).get("response", {}).get("response", {})
if resp_opts.get("fullResponse") is not True or resp_opts.get("neverError") is not True or resp_opts.get("responseFormat") != "json":
    sys.exit(f"HTTP LLM node missing fullResponse/neverError/json response options: {resp_opts}")

tg_node = by_name.get("Send Telegram Digest")
if not tg_node or tg_node.get("type") != "n8n-nodes-base.telegram" or tg_node.get("typeVersion") != 1.2:
    sys.exit(f"Invalid Telegram node: {tg_node}")
if tg_node.get("retryOnFail") is not False or tg_node.get("onError") != "continueErrorOutput":
    sys.exit(f"Telegram node must have retryOnFail=false and onError=continueErrorOutput: {tg_node}")
if tg_node.get("credentials", {}).get("telegramApi") != {"id": "TelegramBotCred1", "name": "Telegram Digest Bot"}:
    sys.exit(f"Unexpected Telegram credential: {tg_node.get('credentials')}")
tp = tg_node["parameters"]
if tp.get("resource") != "message" or tp.get("operation") != "sendMessage" or tp.get("replyMarkup") != "none":
    sys.exit(f"Invalid Telegram message parameters: {tp}")
if "$env.TELEGRAM_CHAT_ID" not in tp.get("chatId", ""):
    sys.exit(f"Telegram chatId must come from $env.TELEGRAM_CHAT_ID: {tp.get('chatId')}")
if re.search(r"^\d{6,}$", str(tp.get("chatId", "")).strip()):
    sys.exit("Telegram chatId must not be hardcoded")
if "&amp;" not in tp.get("text", "") or "&lt;" not in tp.get("text", "") or "&gt;" not in tp.get("text", ""):
    sys.exit(f"Telegram text expression must HTML-escape &, <, >: {tp.get('text')}")
af = tp.get("additionalFields", {})
if af.get("appendAttribution") is not False or af.get("parse_mode") != "HTML" or af.get("disable_web_page_preview") is not True:
    sys.exit(f"Unexpected Telegram additionalFields: {af}")

conns = wf.get("connections", {})
def targets(src, branch=0):
    branches = conns.get(src, {}).get("main", [])
    if branch >= len(branches):
        return []
    return [c["node"] for c in branches[branch]]

assert targets("Schedule Trigger (00:15 Europe/Rome)", 0) == ["Prepare Daily Digest"]
assert targets("When clicking Execute workflow", 0) == ["Prepare Daily Digest"]
assert targets("Prepare Daily Digest", 0) == ["If Should Call LLM"]
assert targets("If Should Call LLM", 0) == ["HTTP POST LLM Chat Completions"]
assert targets("If Should Call LLM", 1) == ["If Should Deliver"]
assert targets("HTTP POST LLM Chat Completions", 0) == ["Finalize Daily Digest"]
assert targets("Finalize Daily Digest", 0) == ["If Should Deliver"]
assert targets("If Should Deliver", 0) == ["If Telegram Configured"]
assert targets("If Should Deliver", 1) == []
assert targets("If Telegram Configured", 0) == ["Send Telegram Digest"]
assert targets("If Telegram Configured", 1) == ["Record Delivery Error"]
assert targets("Send Telegram Digest", 0) == ["If Telegram OK"]
assert targets("Send Telegram Digest", 1) == ["Record Delivery Error"]
assert targets("If Telegram OK", 0) == ["Record Delivery Success"]
assert targets("If Telegram OK", 1) == ["Record Delivery Error"]

print("compose.yaml, .env.example & daily-telegram-digest.json contract OK")
PY
pass "compose.yaml, .env.example & daily-telegram-digest.json static contract verified"

echo "=== 2. Live n8n runtime env & published workflow contract ==="
n8n_env="$(docker exec n8n env)"
grep -Fxq "N8N_BLOCK_ENV_ACCESS_IN_NODE=false" <<<"$n8n_env" \
    || fail "n8n container missing N8N_BLOCK_ENV_ACCESS_IN_NODE=false (recreate container with docker compose up -d n8n)"

docker exec -i n8n node - "$WF_ID" <<'JS'
const { DatabaseSync } = require("node:sqlite");
const wfId = process.argv[2];
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
const wf = db.prepare("SELECT id, name, active, activeVersionId, settings FROM workflow_entity WHERE id = ?").get(wfId);
if (!wf) { console.error("Daily Telegram Digest workflow not imported in n8n"); process.exit(1); }
if (wf.active !== 1 || !wf.activeVersionId) { console.error("Daily Telegram Digest workflow not published/active:", wf); process.exit(1); }
const settings = JSON.parse(wf.settings || "{}");
if (
  settings.timezone !== "Europe/Rome" ||
  settings.saveDataSuccessExecution !== "none" ||
  settings.saveDataErrorExecution !== "all" ||
  settings.saveManualExecutions !== true
) {
  console.error("Unexpected live workflow settings:", settings);
  process.exit(1);
}
console.log("Live n8n Daily Telegram Digest published & active:", { id: wf.id, name: wf.name, activeVersionId: wf.activeVersionId });
JS
pass "Live n8n runtime env and published DailyTgDig00001 workflow verified"

echo "=== 3. SQL delivery-guard seam (BEGIN ... ROLLBACK) ==="
psql_owner <<'SQL'
BEGIN;

DO $$
DECLARE
    v_prep RECORD;
    v_fail RECORD;
    v_retry RECORD;
    v_deliv RECORD;
    v_rerun RECORD;
    v_late_fail RECORD;
BEGIN
    INSERT INTO ingestion_source_daily_status (report_date, source_key, success_runs, error_runs, last_status, last_error)
    SELECT DATE '2099-01-14', s.source_key, 1, 0, 'ok', NULL
    FROM ingestion_sources s
    WHERE s.enabled IS TRUE
    ON CONFLICT (report_date, source_key) DO UPDATE SET
        success_runs = 1,
        error_runs = 0,
        last_status = 'ok',
        last_error = NULL;

    INSERT INTO job_listings (source, source_id, title, company, location, description, url, first_seen, removed)
    VALUES
        ('tdd_14_sql', 'g1', 'Junior Backend Engineer', 'GuardCo', 'Remote', 'Python and SQL.', 'https://example.invalid/g1', TIMESTAMPTZ '2099-01-14 10:00:00+01', FALSE);

    SELECT * INTO v_prep FROM prepare_daily_junior_it_digest(DATE '2099-01-14', FALSE, NULL, NULL);
    IF v_prep.already_persisted OR v_prep.should_call_llm OR NOT v_prep.should_deliver OR v_prep.delivery_status <> 'pending' THEN
        RAISE EXCEPTION 'Initial prepare mismatch: %', v_prep;
    END IF;

    SELECT * INTO v_fail FROM mark_daily_digest_delivery_failed(DATE '2099-01-14', 'simulated 502');
    IF v_fail.delivery_status <> 'failed' OR v_fail.delivery_attempts <> 1 OR v_fail.last_delivery_error <> 'simulated 502' THEN
        RAISE EXCEPTION 'Failed transition mismatch: %', v_fail;
    END IF;

    SELECT * INTO v_retry FROM prepare_daily_junior_it_digest(DATE '2099-01-14', TRUE, 'http://127.0.0.1:1/v1', 'mock');
    IF NOT v_retry.already_persisted OR v_retry.should_call_llm OR NOT v_retry.should_deliver
       OR v_retry.delivery_status <> 'failed' OR v_retry.llm_call_count <> 0 THEN
        RAISE EXCEPTION 'Retry prepare mismatch: %', v_retry;
    END IF;

    SELECT * INTO v_deliv FROM mark_daily_digest_delivered(DATE '2099-01-14', 'chat-123', 'msg-777');
    IF v_deliv.delivery_status <> 'delivered' OR v_deliv.delivered_at IS NULL
       OR v_deliv.delivery_attempts <> 2 OR v_deliv.telegram_chat_id <> 'chat-123'
       OR v_deliv.telegram_message_id <> 'msg-777' THEN
        RAISE EXCEPTION 'Delivered transition mismatch: %', v_deliv;
    END IF;

    SELECT * INTO v_rerun FROM prepare_daily_junior_it_digest(DATE '2099-01-14', TRUE, 'http://127.0.0.1:1/v1', 'mock');
    IF NOT v_rerun.already_persisted OR v_rerun.should_call_llm OR v_rerun.should_deliver
       OR v_rerun.delivery_status <> 'delivered' THEN
        RAISE EXCEPTION 'Rerun after delivery mismatch: %', v_rerun;
    END IF;

    SELECT * INTO v_late_fail FROM mark_daily_digest_delivery_failed(DATE '2099-01-14', 'late error');
    IF v_late_fail.delivery_status <> 'delivered' OR v_late_fail.delivery_attempts <> 2 THEN
        RAISE EXCEPTION 'Delivered state overwritten by late failure: %', v_late_fail;
    END IF;
END
$$;

ROLLBACK;
SQL
pass "SQL delivery-guard state machine verified in rolled-back transaction"

echo "=== 4. Full live 3-run n8n execute E2E test (tg_502 -> tg_ok retry -> delivered skip) ==="
cleanup_n8n
cleanup_db

docker exec -i n8n node -e '
const fs = require("node:fs");
fs.writeFileSync("/tmp/tdd_tg_mock.js", fs.readFileSync(0, "utf8"), "utf8");
' <<'JS'
const http = require("node:http");
const fs = require("node:fs");

const portFile = "/tmp/tdd_tg_mock.port";
const pidFile = "/tmp/tdd_tg_mock.pid";
const logFile = "/tmp/tdd_tg_mock.jsonl";
const modeFile = "/tmp/tdd_tg_mode.txt";

fs.writeFileSync(pidFile, String(process.pid), "utf8");

const server = http.createServer((req, res) => {
  const chunks = [];
  req.on("data", (c) => chunks.push(c));
  req.on("end", () => {
    const rawBody = Buffer.concat(chunks).toString("utf8");
    const contentType = String(req.headers["content-type"] || "");
    let parsedBody = rawBody;
    if (contentType.includes("application/json")) {
      try { parsedBody = JSON.parse(rawBody || "{}"); } catch {}
    } else if (contentType.includes("application/x-www-form-urlencoded")) {
      parsedBody = Object.fromEntries(new URLSearchParams(rawBody));
    } else {
      try { parsedBody = JSON.parse(rawBody || "{}"); } catch {}
    }

    const urlObj = new URL(req.url, "http://127.0.0.1");
    const pathname = urlObj.pathname;

    if (req.method === "POST" && pathname === "/v1/chat/completions") {
      fs.appendFileSync(
        logFile,
        JSON.stringify({
          kind: "llm",
          method: req.method,
          path: pathname,
          headers: req.headers,
          body: parsedBody,
        }) + "\n",
        "utf8"
      );
      const digestText =
        "Daily Junior IT Digest (2099-01-15, Europe/Rome): 2 junior IT listings collected (2 with recognized technologies). " +
        "Most frequently mentioned technologies: Python (2/2) and SQL (1/2). " +
        "Python appears in a majority of listings. Counts reflect listing frequency only.";
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ choices: [{ message: { content: digestText } }] }));
      return;
    }

    if (req.method === "POST" && /^\/bot[^/]+\/sendMessage$/i.test(pathname)) {
      const mode = fs.existsSync(modeFile) ? fs.readFileSync(modeFile, "utf8").trim() : "tg_ok";
      const queryObj = Object.fromEntries(urlObj.searchParams.entries());
      const payload = typeof parsedBody === "object" && parsedBody !== null
        ? Object.assign({}, queryObj, parsedBody)
        : queryObj;
      fs.appendFileSync(
        logFile,
        JSON.stringify({
          kind: "telegram",
          mode,
          method: req.method,
          path: pathname,
          headers: req.headers,
          payload,
          rawBody,
        }) + "\n",
        "utf8"
      );
      if (mode === "tg_502") {
        res.writeHead(502, { "Content-Type": "application/json" });
        res.end(JSON.stringify({ ok: false, error_code: 502, description: "Bad Gateway" }));
        return;
      }
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(
        JSON.stringify({
          ok: true,
          result: {
            message_id: 4242,
            chat: { id: Number(payload.chat_id || 999000111), type: "private" },
            date: 4072176000,
            text: payload.text || "",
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

docker exec -d n8n node /tmp/tdd_tg_mock.js

MOCK_PORT=""
for _ in $(seq 1 50); do
    MOCK_PORT="$(docker exec n8n node -e '
const fs = require("node:fs");
try { process.stdout.write(fs.readFileSync("/tmp/tdd_tg_mock.port", "utf8").trim()); } catch {}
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
    "name": "TDD Mock Telegram Bot",
    "type": "telegramApi",
    "data": {
        "accessToken": "123456:TDD_MOCK_TOKEN_ONLY",
        "baseUrl": f"http://127.0.0.1:{mock_port}",
    },
}]
subprocess.run(
    ["docker", "exec", "-i", "n8n", "node", "-e",
     'const fs=require("node:fs"); fs.writeFileSync("/tmp/tdd_tg_cred.json", fs.readFileSync(0,"utf8"));'],
    input=json.dumps(cred_payload),
    text=True,
    check=True,
)

wf = json.loads(pathlib.Path("n8n/workflows/daily-telegram-digest.json").read_text(encoding="utf-8"))
wf["id"] = test_wf_id
wf["name"] = "TDD Daily Telegram Digest Clone"
wf["active"] = False
swapped = False
for node in wf["nodes"]:
    if node.get("name") == "Send Telegram Digest":
        node["credentials"] = {
            "telegramApi": {
                "id": test_cred_id,
                "name": "TDD Mock Telegram Bot",
            }
        }
        swapped = True
assert swapped, "Send Telegram Digest node not found in workflow"

subprocess.run(
    ["docker", "exec", "-i", "n8n", "node", "-e",
     'const fs=require("node:fs"); fs.writeFileSync("/tmp/tdd_tg_wf.json", fs.readFileSync(0,"utf8"));'],
    input=json.dumps([wf]),
    text=True,
    check=True,
)
PY

docker exec -e N8N_RUNNERS_BROKER_PORT=5682 n8n n8n import:credentials --input=/tmp/tdd_tg_cred.json >/dev/null
docker exec -e N8N_RUNNERS_BROKER_PORT=5682 n8n n8n import:workflow --input=/tmp/tdd_tg_wf.json >/dev/null

psql_owner <<'SQL'
INSERT INTO ingestion_source_daily_status (report_date, source_key, success_runs, error_runs, last_status, last_error)
SELECT DATE '2099-01-15', s.source_key, 1, 0, 'ok', NULL
FROM ingestion_sources s
WHERE s.enabled IS TRUE;

INSERT INTO job_listings (source, source_id, title, company, location, description, url, first_seen, removed)
VALUES
    ('tdd_14', 'j1', 'Junior Backend Engineer SECRET_CANARY_TG_1', 'SECRET_CANARY_CO_1', 'Remote', 'SECRET_CANARY_DESC_1 cv.md Python and SQL.', 'https://secret-canary.invalid/tg1', TIMESTAMPTZ '2099-01-15 10:00:00+01', FALSE),
    ('tdd_14', 'j2', 'Data Engineer Intern SECRET_CANARY_TG_2',    'SECRET_CANARY_CO_2', 'Remote', 'SECRET_CANARY_DESC_2 Python pipelines.',   'https://secret-canary.invalid/tg2', TIMESTAMPTZ '2099-01-15 14:00:00+01', FALSE);
SQL

run_cloned_workflow() {
    local mode="$1"
    docker exec -i n8n node -e '
const fs = require("node:fs");
fs.writeFileSync("/tmp/tdd_tg_mode.txt", fs.readFileSync(0, "utf8").trim(), "utf8");
' <<<"$mode"
    docker exec \
        -e N8N_RUNNERS_BROKER_PORT=5682 \
        -e DIGEST_REPORT_DATE="$TEST_DATE" \
        -e DIGEST_LLM_BASE_URL="http://127.0.0.1:${MOCK_PORT}/v1" \
        -e DIGEST_LLM_MODEL="mock-gpt" \
        -e DIGEST_LLM_API_KEY="" \
        -e TELEGRAM_CHAT_ID="999000111" \
        n8n n8n execute --id="$TEST_WF_ID" >/dev/null
}

read_mock_logs() {
    docker exec n8n node -e '
const fs = require("node:fs");
try { process.stdout.write(fs.readFileSync("/tmp/tdd_tg_mock.jsonl", "utf8")); } catch {}
'
}

fetch_digest_row() {
    psql_owner_at <<< "SELECT row_to_json(d)::text FROM daily_junior_it_digests d WHERE d.report_date = DATE '$TEST_DATE';"
}

# Run 1: Telegram 502 -> LLM called once, Telegram called once, DB delivery_status='failed'
run_cloned_workflow "tg_502"
r1_logs="$(read_mock_logs)"
r1_row="$(fetch_digest_row)"
python3 - "$r1_logs" "$r1_row" <<'PY'
import json
import sys

logs = [json.loads(line) for line in sys.argv[1].splitlines() if line.strip()]
row = json.loads(sys.argv[2])

llm_calls = [c for c in logs if c["kind"] == "llm"]
tg_calls = [c for c in logs if c["kind"] == "telegram"]
assert len(llm_calls) == 1, f"Run 1 expected 1 LLM call, got {len(llm_calls)}: {llm_calls}"
assert len(tg_calls) == 1, f"Run 1 expected 1 Telegram call, got {len(tg_calls)}: {tg_calls}"
assert "authorization" not in llm_calls[0]["headers"], f"Unexpected Authorization header for keyless LLM: {llm_calls[0]['headers']}"

raw_llm_req = json.dumps(llm_calls[0]["body"])
for forbidden in ("SECRET_CANARY_", "secret-canary.invalid", "tdd_14", "cv.md"):
    assert forbidden not in raw_llm_req, f"Privacy leak in LLM request: {forbidden!r}"

sent_summary = json.loads(llm_calls[0]["body"]["messages"][1]["content"])
expected_keys = {
    "report_date", "timezone", "cohort_size", "listings_with_tech",
    "listings_without_tech", "sources_enabled", "sources_covered",
    "coverage_status", "incomplete_sources", "ranked_technologies",
}
assert set(sent_summary.keys()) == expected_keys, sent_summary.keys()
assert sent_summary["report_date"] == "2099-01-15", sent_summary
assert sent_summary["cohort_size"] == 2, sent_summary
assert len(sent_summary["ranked_technologies"]) == 2, sent_summary["ranked_technologies"]

assert row["generation_mode"] == "llm", row
assert row["llm_call_count"] == 1, row
assert row["delivery_status"] == "failed", row
assert row["delivery_attempts"] == 1, row
assert row["delivered_at"] is None, row
assert row["last_delivery_error"], row
print("[PASS] Run 1 (tg_502): 1 LLM call (privacy verified), 1 Telegram call, delivery_status='failed', attempts=1")
PY

# Run 2: Retry on tg_ok -> 0 new LLM calls, 2nd Telegram call succeeds, DB delivery_status='delivered'
run_cloned_workflow "tg_ok"
r2_logs="$(read_mock_logs)"
r2_row="$(fetch_digest_row)"
python3 - "$r2_logs" "$r2_row" <<'PY'
import html
import json
import sys

logs = [json.loads(line) for line in sys.argv[1].splitlines() if line.strip()]
row = json.loads(sys.argv[2])

llm_calls = [c for c in logs if c["kind"] == "llm"]
tg_calls = [c for c in logs if c["kind"] == "telegram"]
assert len(llm_calls) == 1, f"Run 2 must NOT call LLM again! Got {len(llm_calls)}"
assert len(tg_calls) == 2, f"Run 2 expected 2 total Telegram calls, got {len(tg_calls)}"

tg2 = tg_calls[1]["payload"]
assert str(tg2.get("chat_id")) == "999000111", tg2
assert tg2.get("parse_mode") == "HTML", tg2
expected_html_text = html.escape(row["message_text"], quote=False)
assert tg2.get("text") == expected_html_text, (tg2.get("text"), expected_html_text)
assert "n8n" not in tg2.get("text", "").lower(), f"Attribution unexpectedly appended: {tg2.get('text')}"

assert row["generation_mode"] == "llm", row
assert row["llm_call_count"] == 1, row
assert row["delivery_status"] == "delivered", row
assert row["delivered_at"] is not None, row
assert row["delivery_attempts"] == 2, row
assert row["telegram_chat_id"] == "999000111", row
assert row["telegram_message_id"] == "4242", row
assert row["last_delivery_error"] is None, row
print("[PASS] Run 2 (tg_ok): 0 duplicate LLM calls, Telegram HTML delivered, delivery_status='delivered', attempts=2")
PY

# Run 3: Ordinary rerun after delivery -> 0 new LLM calls, 0 new Telegram calls
run_cloned_workflow "tg_ok"
r3_logs="$(read_mock_logs)"
r3_row="$(fetch_digest_row)"
python3 - "$r3_logs" "$r2_row" "$r3_row" <<'PY'
import json
import sys

logs = [json.loads(line) for line in sys.argv[1].splitlines() if line.strip()]
r2_row = json.loads(sys.argv[2])
r3_row = json.loads(sys.argv[3])

llm_calls = [c for c in logs if c["kind"] == "llm"]
tg_calls = [c for c in logs if c["kind"] == "telegram"]
assert len(llm_calls) == 1, f"Run 3 must NOT call LLM! Got {len(llm_calls)}"
assert len(tg_calls) == 2, f"Run 3 must NOT call Telegram again! Got {len(tg_calls)}"

assert r3_row["delivery_status"] == "delivered", r3_row
assert r3_row["delivery_attempts"] == 2, r3_row
assert r3_row["delivered_at"] == r2_row["delivered_at"], (r2_row["delivered_at"], r3_row["delivered_at"])
assert r3_row["telegram_message_id"] == "4242", r3_row
print("[PASS] Run 3 (already delivered): 0 new LLM calls, 0 duplicate Telegram messages, DB unchanged")
PY

echo "=== 5. Cleanup & zero-leak verification ==="
cleanup_n8n
cleanup_db

db_leaks="$(psql_owner_at <<'SQL'
SELECT
    (SELECT COUNT(*) FROM job_listings WHERE source LIKE 'tdd_14%')
    || ',' || (SELECT COUNT(*) FROM ingestion_source_daily_status WHERE report_date IN (DATE '2099-01-14', DATE '2099-01-15'))
    || ',' || (SELECT COUNT(*) FROM daily_junior_it_digests WHERE report_date IN (DATE '2099-01-14', DATE '2099-01-15'));
SQL
)"
[[ "$db_leaks" == "0,0,0" ]] || fail "Postgres test fixtures leaked after cleanup: $db_leaks"

docker exec -i n8n node - "$WF_ID" "$TEST_WF_ID" "$TEST_CRED_ID" <<'JS'
const fs = require("node:fs");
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
const leftoverFiles = [
  "/tmp/tdd_tg_mock.js",
  "/tmp/tdd_tg_mock.pid",
  "/tmp/tdd_tg_mock.port",
  "/tmp/tdd_tg_mock.jsonl",
  "/tmp/tdd_tg_mode.txt",
  "/tmp/tdd_tg_cred.json",
  "/tmp/tdd_tg_wf.json",
].filter((f) => fs.existsSync(f));
if (leftoverFiles.length > 0) {
  console.error("Leftover temp files inside n8n container:", leftoverFiles);
  process.exit(1);
}
console.log("n8n SQLite & /tmp zero-leak verified:", { wfCnt, credCnt, execCnt, prodActive: prod.active });
JS
pass "Zero synthetic rows or temporary n8n artifacts leaked"

echo "ALL TELEGRAM DIGEST VERIFICATION CHECKS PASSED."
