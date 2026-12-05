#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

echo "=== 1. SQL seam: JobStream timestamp parsing, batch removals & checkpoint monotonicity ==="
docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs <<'SQL'
BEGIN;

DO $$
DECLARE
    v_ts TIMESTAMPTZ;
    v_up RECORD;
    v_rem RECORD;
    v_row RECORD;
    v_ctid_before TID;
    v_xmin_before XID;
    v_ctid_after TID;
    v_xmin_after XID;
    v_first_seen TIMESTAMPTZ;
    v_removed_at TIMESTAMPTZ;
    v_cp_before TIMESTAMPTZ;
    v_cp_after TIMESTAMPTZ;
    v_src RECORD;
    v_consec_failures INTEGER;
    v_updated_after TEXT;
BEGIN
    -- 1a. Naive Stockholm timestamp converts to exact UTC instant (CET = UTC+1 in Nov, CEST = UTC+2 in Jul).
    v_ts := parse_timestamptz_in_tz('2026-11-27T14:23:35', 'Europe/Stockholm');
    IF v_ts <> '2026-11-27T13:23:35Z'::TIMESTAMPTZ THEN
        RAISE EXCEPTION 'Winter Stockholm timestamp mismatch: got %', v_ts;
    END IF;

    v_ts := parse_timestamptz_in_tz('2026-07-15T14:23:35', 'Europe/Stockholm');
    IF v_ts <> '2026-07-15T12:23:35Z'::TIMESTAMPTZ THEN
        RAISE EXCEPTION 'Summer Stockholm timestamp mismatch: got %', v_ts;
    END IF;

    IF parse_timestamptz_in_tz('', 'Europe/Stockholm') IS NOT NULL THEN
        RAISE EXCEPTION 'Empty string must parse to NULL';
    END IF;

    -- 1b. Batch upsert active English JobStream listings with native published_at, municipality, experience_required.
    SELECT * INTO v_up FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object(
            'source', 'jobstream',
            'source_board', '',
            'source_id', 'tdd-js-1',
            'title', 'Software Developer',
            'company', 'Nordic Demo AB',
            'location', 'Stockholm',
            'description', 'Build backend services with Python and PostgreSQL.',
            'url', 'https://arbetsformedlingen.se/platsbanken/annonser/tdd-js-1',
            'removed', FALSE,
            'source_updated_at', '2026-11-27T13:30:00Z',
            'published_at', parse_timestamptz_in_tz('2026-11-27T14:23:35', 'Europe/Stockholm'),
            'experience_required', FALSE
        ),
        jsonb_build_object(
            'source', 'jobstream',
            'source_board', '',
            'source_id', 'tdd-js-2',
            'title', 'Backend Engineer',
            'company', 'Nordic Demo AB',
            'location', 'Gothenburg',
            'description', 'Work on distributed APIs.',
            'url', 'https://arbetsformedlingen.se/platsbanken/annonser/tdd-js-2',
            'removed', FALSE,
            'source_updated_at', '2026-11-27T15:00:00.519Z',
            'published_at', parse_timestamptz_in_tz('2026-11-26T09:00:00', 'Europe/Stockholm'),
            'experience_required', TRUE
        )
    ));
    IF v_up.inserted_count <> 2 OR v_up.updated_count <> 0 THEN
        RAISE EXCEPTION 'Expected 2 inserted JobStream listings, got %', v_up;
    END IF;

    -- Verify derived fields via public view.
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'jobstream' AND source_id = 'tdd-js-1';
    IF v_row.location <> 'Stockholm'
       OR v_row.country_or_area <> 'Sweden'
       OR v_row.published_at <> '2026-11-27T13:23:35Z'::TIMESTAMPTZ
       OR v_row.seniority <> 'Junior / Entry'
       OR v_row.seniority_source <> 'api_native' THEN
        RAISE EXCEPTION 'tdd-js-1 derived fields mismatch: loc=%, geo=%, pub=%, sen=%, src=%',
            v_row.location, v_row.country_or_area, v_row.published_at, v_row.seniority, v_row.seniority_source;
    END IF;
    v_first_seen := v_row.first_seen;

    -- 1c. Batch removal: unseen ID ignored (never inserted), out-of-order removal ignored, valid removal preserves full row.
    SELECT * INTO v_rem FROM apply_job_removals_batch(
        'jobstream',
        jsonb_build_array(
            jsonb_build_object(
                'source_id', 'tdd-js-unseen-999',
                'removed_date', '2026-11-28T10:00:00'
            ),
            jsonb_build_object(
                'source_id', 'tdd-js-2',
                'removed_date', '2026-11-27T14:00:00'
            ),
            jsonb_build_object(
                'source_id', 'tdd-js-1',
                'removed_date', '2026-11-28T10:15:00'
            )
        ),
        'Europe/Stockholm'
    );
    IF v_rem.processed_count <> 3 OR v_rem.removed_count <> 1 OR v_rem.ignored_count <> 2 THEN
        RAISE EXCEPTION 'Expected processed=3, removed=1, ignored=2, got %', v_rem;
    END IF;

    IF EXISTS (SELECT 1 FROM job_listings WHERE source = 'jobstream' AND source_id = 'tdd-js-unseen-999') THEN
        RAISE EXCEPTION 'Unseen removal event must never be inserted';
    END IF;

    -- tdd-js-2 had source_updated_at=15:00:00.519Z, removal was 14:00 CET (13:00Z) -> must remain active.
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'jobstream' AND source_id = 'tdd-js-2';
    IF v_row.removed IS TRUE OR v_row.removed_at IS NOT NULL THEN
        RAISE EXCEPTION 'Out-of-order removal should have been ignored for tdd-js-2';
    END IF;

    -- Regression: same-second removal (removed_date 16:00:00 CET = 15:00:00.000Z vs active 15:00:00.519Z) must be applied.
    SELECT * INTO v_rem FROM apply_job_removals_batch(
        'jobstream',
        jsonb_build_array(
            jsonb_build_object(
                'source_id', 'tdd-js-2',
                'removed_date', '2026-11-27T16:00:00'
            )
        ),
        'Europe/Stockholm'
    );
    IF v_rem.removed_count <> 1 THEN
        RAISE EXCEPTION 'Same-second removal should have been applied to tdd-js-2, got %', v_rem;
    END IF;

    -- tdd-js-1 must be marked removed with full listing preserved and Stockholm removed_at converted to UTC.
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'jobstream' AND source_id = 'tdd-js-1';
    IF v_row.removed IS NOT TRUE
       OR v_row.removed_at <> '2026-11-28T09:15:00Z'::TIMESTAMPTZ
       OR v_row.title <> 'Software Developer'
       OR v_row.company <> 'Nordic Demo AB'
       OR v_row.description <> 'Build backend services with Python and PostgreSQL.'
       OR v_row.first_seen <> v_first_seen THEN
        RAISE EXCEPTION 'Removed listing tdd-js-1 did not preserve full row or removed_at: %', v_row.removed_at;
    END IF;
    v_removed_at := v_row.removed_at;

    -- Replaying removal event during 5m overlap must skip MVCC rewrite and preserve original removed_at.
    SELECT ctid, xmin INTO v_ctid_before, v_xmin_before
    FROM job_listings WHERE source = 'jobstream' AND source_id = 'tdd-js-1';

    SELECT * INTO v_rem FROM apply_job_removals_batch(
        'jobstream',
        jsonb_build_array(
            jsonb_build_object(
                'source_id', 'tdd-js-1',
                'removed_date', '2026-11-28T11:00:00'
            )
        ),
        'Europe/Stockholm'
    );
    IF v_rem.removed_count <> 0 OR v_rem.ignored_count <> 1 THEN
        RAISE EXCEPTION 'Duplicate removal replay should be skipped, got %', v_rem;
    END IF;

    SELECT ctid, xmin, removed_at INTO v_ctid_after, v_xmin_after, v_ts
    FROM job_listings WHERE source = 'jobstream' AND source_id = 'tdd-js-1';
    IF v_ctid_before <> v_ctid_after OR v_xmin_before <> v_xmin_after OR v_ts <> v_removed_at THEN
        RAISE EXCEPTION 'Duplicate removal caused MVCC rewrite or altered removed_at';
    END IF;

    -- 1d. Checkpoint monotonicity & error recording in ingestion_sources.
    UPDATE ingestion_sources
    SET last_checkpoint = '2026-11-28T12:00:00Z'::TIMESTAMPTZ,
        consecutive_failures = 2,
        last_status = 'error'
    WHERE source_key = 'jobstream';

    -- Out-of-order batch with older timestamps must never regress last_checkpoint.
    SELECT * INTO v_src FROM advance_jobstream_checkpoint(
        '2026-11-28T10:00:00Z'::TIMESTAMPTZ,
        '2026-11-28T11:00:00Z'::TIMESTAMPTZ,
        5
    );
    IF v_src.last_checkpoint <> '2026-11-28T12:00:00Z'::TIMESTAMPTZ OR v_src.last_status <> 'ok' OR v_src.last_count <> 5 THEN
        RAISE EXCEPTION 'Checkpoint regressed or status/count wrong: %', v_src;
    END IF;

    SELECT consecutive_failures INTO v_consec_failures FROM ingestion_sources WHERE source_key = 'jobstream';
    IF v_consec_failures <> 0 THEN
        RAISE EXCEPTION 'Expected consecutive_failures reset to 0 after success';
    END IF;

    -- Verify 5-minute safety overlap formatted in Europe/Stockholm (12:00Z - 5m = 11:55Z = 12:55 CET).
    SELECT to_char(
        (COALESCE(last_checkpoint, NOW() - INTERVAL '24 hours') - INTERVAL '5 minutes') AT TIME ZONE 'Europe/Stockholm',
        'YYYY-MM-DD"T"HH24:MI:SS'
    ) INTO v_updated_after
    FROM ingestion_sources WHERE source_key = 'jobstream';
    IF v_updated_after <> '2026-11-28T12:55:00' THEN
        RAISE EXCEPTION 'Expected Stockholm 5m overlap 2026-11-28T12:55:00, got %', v_updated_after;
    END IF;

    -- Forward checkpoint advancement with NULL max_event_ts (empty batch) must advance to run_started_at - 2m, NOT NOW().
    v_cp_before := v_src.last_checkpoint;
    SELECT * INTO v_src FROM advance_jobstream_checkpoint(
        NULL,
        '2026-11-28T12:20:00Z'::TIMESTAMPTZ,
        0
    );
    IF v_src.last_checkpoint <> '2026-11-28T12:18:00Z'::TIMESTAMPTZ THEN
        RAISE EXCEPTION 'Empty batch checkpoint expected 2026-11-28T12:18:00Z, got %', v_src.last_checkpoint;
    END IF;

    -- Forward checkpoint advancement with explicit event timestamp.
    v_cp_before := v_src.last_checkpoint;
    SELECT * INTO v_src FROM advance_jobstream_checkpoint(
        '2026-11-28T12:30:00Z'::TIMESTAMPTZ,
        '2026-11-28T12:31:00Z'::TIMESTAMPTZ,
        12
    );
    IF v_src.last_checkpoint <= v_cp_before THEN
        RAISE EXCEPTION 'Checkpoint failed to advance: before=%, after=%', v_cp_before, v_src.last_checkpoint;
    END IF;
    v_cp_after := v_src.last_checkpoint;

    -- Error recording must increment consecutive_failures, record last_error, and leave last_checkpoint untouched.
    PERFORM record_ingestion_source_error('jobstream', 'HTTP 503 Service Unavailable');
    SELECT * INTO v_src FROM v_source_health WHERE source_key = 'jobstream';
    IF v_src.last_status <> 'error'
       OR v_src.consecutive_failures <> 1
       OR v_src.last_error <> 'HTTP 503 Service Unavailable'
       OR v_src.last_error_at IS NULL
       OR v_src.last_checkpoint <> v_cp_after THEN
        RAISE EXCEPTION 'Error recording mismatch: status=%, fail=%, err=%, cp=%',
            v_src.last_status, v_src.consecutive_failures, v_src.last_error, v_src.last_checkpoint;
    END IF;
END
$$;

ROLLBACK;
SQL
pass "SQL seam (timezone parsing, batch removals, checkpoint monotonicity, error recording) verified"

echo "=== 2. Standalone JobStream 10m workflow contract & live published state ==="
python3 - <<'PY'
import json, pathlib, sys

wf_path = pathlib.Path("n8n/workflows/jobstream-incremental.json")
if not wf_path.exists():
    sys.exit(f"Missing standalone workflow file: {wf_path}")

wf = json.loads(wf_path.read_text(encoding="utf-8"))
nodes = {n["name"]: n for n in wf.get("nodes", [])}

# Schedule trigger: 10m interval
sched = next((n for n in wf["nodes"] if n["type"] == "n8n-nodes-base.scheduleTrigger"), None)
if not sched:
    sys.exit("Missing scheduleTrigger node")
intervals = sched["parameters"].get("rule", {}).get("interval", [])
if not any(i.get("field") == "minutes" and i.get("minutesInterval") == 10 for i in intervals):
    sys.exit(f"Expected 10-minute schedule trigger, got: {intervals}")

# Execution settings: disable intermediate execution data on scheduled successes
settings = wf.get("settings", {})
if settings.get("saveDataSuccessExecution") != "none" or settings.get("saveDataErrorExecution") != "all" or settings.get("saveManualExecutions") is not True:
    sys.exit(f"Unexpected workflow settings: {settings}")

# HTTP Request node: RFC headers, bounded timeout, retryOnFail, error output
http_nodes = [n for n in wf["nodes"] if n["type"] == "n8n-nodes-base.httpRequest"]
if len(http_nodes) != 1:
    sys.exit(f"Expected 1 HTTP Request node, found {len(http_nodes)}")
http = http_nodes[0]
headers = {
    p["name"].lower(): p["value"]
    for p in http["parameters"].get("headerParameters", {}).get("parameters", [])
}
if "tap-jobmarketanalytics-demo/" not in headers.get("user-agent", "").lower():
    sys.exit(f"Missing RFC User-Agent header: {headers}")
if headers.get("accept") != "application/json":
    sys.exit(f"Missing Accept: application/json header: {headers}")
timeout = http["parameters"].get("options", {}).get("timeout", 0)
if not (1000 <= timeout <= 60000):
    sys.exit(f"Unbounded or invalid timeout: {timeout}")
if http.get("retryOnFail") is not True or http.get("maxTries", 0) < 2:
    sys.exit(f"Missing transient retry config on HTTP node: retryOnFail={http.get('retryOnFail')}, maxTries={http.get('maxTries')}")
if http.get("onError") != "continueErrorOutput":
    sys.exit(f"HTTP node must route errors via continueErrorOutput, got {http.get('onError')}")
if http.get("alwaysOutputData") is True:
    sys.exit("HTTP node must not combine alwaysOutputData with continueErrorOutput")
if "If Response Is Array" not in nodes:
    sys.exit("Missing 'If Response Is Array' payload guard before checkpoint advancement")

# Batch upsert & batch removal SQL nodes (no Code nodes)
if any(n["type"] == "n8n-nodes-base.code" for n in wf["nodes"]):
    sys.exit("Workflow should use native n8n nodes without Code nodes")
sql_texts = "\n".join(
    n["parameters"].get("query", "")
    for n in wf["nodes"]
    if n["type"] == "n8n-nodes-base.postgres"
)
for required_sql in ("upsert_job_listings_batch", "apply_job_removals_batch", "advance_jobstream_checkpoint", "record_ingestion_source_error", "ingestion_sources", "Europe/Stockholm"):
    if required_sql not in sql_texts:
        sys.exit(f"Missing required SQL reference '{required_sql}' in workflow")

print("Standalone JobStream workflow JSON contract OK:", wf["id"], wf["name"])
PY

docker exec n8n node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
const wf = db.prepare("SELECT id, name, active, activeVersionId, settings FROM workflow_entity WHERE id = ?").get("JbStrm10mInc0001");
if (!wf) { console.error("Standalone JobStream workflow not imported in n8n"); process.exit(1); }
if (wf.active !== 1 || !wf.activeVersionId) { console.error("Standalone JobStream workflow not published/active:", wf); process.exit(1); }
const s = JSON.parse(wf.settings || "{}");
if (s.saveDataSuccessExecution !== "none") { console.error("Unexpected live workflow settings:", s); process.exit(1); }
console.log("Live n8n JobStream workflow published & active:", { id: wf.id, name: wf.name, activeVersionId: wf.activeVersionId });
'
pass "Standalone JobStream 10m workflow contract & live published state verified"

echo "=== 3. Legacy workflow stripped of JobStream (Greenhouse now lives in Corporate ATS Snapshots; legacy retired) ==="
python3 - <<'PY'
import json, pathlib, sys

legacy = json.loads(pathlib.Path("n8n/workflows/job-market-ingestion.json").read_text(encoding="utf-8"))
raw_text = json.dumps(legacy).lower()
if "jobstream" in raw_text or "jobtechdev.se" in raw_text:
    sys.exit("Legacy workflow still references JobStream!")

http_urls = [
    n["parameters"].get("url", "")
    for n in legacy.get("nodes", [])
    if n.get("type") == "n8n-nodes-base.httpRequest"
]
if not any("boards-api.greenhouse.io/v1/boards/gitlab/jobs" in u for u in http_urls):
    sys.exit(f"Legacy workflow missing Greenhouse snapshot endpoint: {http_urls}")

print("Legacy workflow JSON verified: Greenhouse-only, no JobStream references.")
PY

docker exec n8n node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
const wf = db.prepare("SELECT id, name, active, nodes FROM workflow_entity WHERE id = ?").get("GSaqA5IGpEqRNJGl");
if (!wf) { console.error("Legacy workflow missing"); process.exit(1); }
if (wf.active !== 0) { console.error("Legacy workflow must stay retired (unpublished): its unscoped Greenhouse reconcile would clash with Corporate ATS Snapshots"); process.exit(1); }
const nodesStr = (wf.nodes || "").toLowerCase();
if (nodesStr.includes("jobstream") || nodesStr.includes("jobtechdev.se")) {
  console.error("Live legacy workflow in n8n still contains JobStream nodes!");
  process.exit(1);
}
if (!nodesStr.includes("boards-api.greenhouse.io/v1/boards/gitlab/jobs")) {
  console.error("Live legacy workflow missing Greenhouse node!");
  process.exit(1);
}
console.log("Live legacy workflow verified: no JobStream nodes and retired.");
'
pass "Legacy workflow cleaned of JobStream polling and retired"

echo "=== 4. Grafana dashboard panels: removed_at & published_at vs first_seen under grafana_reader ==="
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)

panels = dash.get("panels", [])
panel_sqls = []
for p in panels:
    for t in p.get("targets", []):
        if t.get("rawSql"):
            panel_sqls.append((p["id"], p.get("title", ""), t["rawSql"]))

removed_panel = [x for x in panel_sqls if "removed_at" in x[2] and "date_trunc" in x[2] and "$__timeFilter(removed_at)" in x[2]]
pub_vs_fs_panel = [x for x in panel_sqls if "published_at" in x[2] and "first_seen" in x[2] and "date_trunc" in x[2] and "$__timeFilter(published_at)" in x[2]]

if not removed_panel:
    sys.exit("Missing timeseries panel querying closed/removed offers over time (removed_at)")
if not pub_vs_fs_panel:
    sys.exit("Missing timeseries panel comparing published_at versus first_seen trends")

# Verify sqlstring escaping on both new panels and execute as grafana_reader
def substitute(sql, status_val):
    def sqlstr(val):
        return "'" + val.replace("'", "''") + "'"
    s = sql
    s = s.replace("${source:sqlstring}", "'greenhouse','jobstream'")
    s = s.replace("${company:sqlstring}", "'GitLab','O''Reilly'")
    s = s.replace("${seniority:sqlstring}", "'Senior','Junior / Entry','Mid / Intermediate','Not specified'")
    s = s.replace("${seniority_source:sqlstring}", "'api_native','title_rule','years_regex','unclassified'")
    s = s.replace("${work_mode:sqlstring}", "'Remote','Hybrid','Onsite','Not specified'")
    s = s.replace("${role_domain:sqlstring}", "'IT','Non-IT'")
    s = s.replace("${salary_band:sqlstring}", "'Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+'")
    s = s.replace("${search:sqlstring}", "''")
    s = s.replace("${status:sqlstring}", sqlstr(status_val))
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", r"\1 >= NOW() - INTERVAL '90 days'", s)
    return s

for pid, title, sql in removed_panel + pub_vs_fs_panel:
    for m in re.finditer(r"\$\{([^}]+)\}", sql):
        if not m.group(1).endswith(":sqlstring"):
            sys.exit(f"Unescaped template variable ${{{m.group(1)}}} in panel {pid}:{title}")
    for status_val in ("active", "all", "removed", "' OR '1'='1"):
        proc = subprocess.run(
            [
                "docker", "exec", "-i", "jobs-db", "sh", "-c",
                'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs >/dev/null'
            ],
            input=substitute(sql, status_val),
            text=True,
            capture_output=True,
        )
        if proc.returncode != 0:
            sys.exit(f"Panel {pid}:{title} failed under grafana_reader for status={status_val!r}: {proc.stderr}")

print(f"Verified removed_at panel ({removed_panel[0][0]}: {removed_panel[0][1]}) and published_at vs first_seen panel ({pub_vs_fs_panel[0][0]}: {pub_vs_fs_panel[0][1]}) under grafana_reader.")
PY
pass "Grafana removed_at and published_at vs first_seen panels verified under grafana_reader"

echo "=== 5. Two consecutive live runs of standalone JobStream workflow & real DB state ==="
pre_first_seen="$(docker exec jobs-db psql -At -U jobs -d jobs -c "
SELECT source_id || '=' || first_seen::text
FROM job_listings
WHERE source = 'jobstream'
ORDER BY source_id;
")"
read -r runs_before cp_before <<<"$(docker exec jobs-db psql -At -F $'\t' -U jobs -d jobs -c "
SELECT
    total_runs,
    EXTRACT(EPOCH FROM COALESCE(last_checkpoint, '1970-01-01'::timestamptz))::bigint
FROM ingestion_sources
WHERE source_key = 'jobstream';
")"

docker exec -e N8N_RUNNERS_BROKER_PORT=5680 n8n n8n execute --id=JbStrm10mInc0001 >/dev/null \
    || fail "Live JobStream workflow Run 1 failed"

read -r runs_after_1 cp_after_1 status_1 fail_1 <<<"$(docker exec jobs-db psql -At -F $'\t' -U jobs -d jobs -c "
SELECT total_runs, EXTRACT(EPOCH FROM last_checkpoint)::bigint, last_status, consecutive_failures
FROM ingestion_sources WHERE source_key = 'jobstream';
")"
[[ "$status_1" == "ok" && "$fail_1" == "0" ]] || fail "Run 1 status=$status_1 failures=$fail_1"
(( runs_after_1 >= runs_before + 1 )) || fail "Run 1 did not increment total_runs ($runs_before -> $runs_after_1)"
(( cp_after_1 >= cp_before )) || fail "Run 1 regressed last_checkpoint ($cp_before -> $cp_after_1)"

docker exec -e N8N_RUNNERS_BROKER_PORT=5680 n8n n8n execute --id=JbStrm10mInc0001 >/dev/null \
    || fail "Live JobStream workflow Run 2 failed"

read -r runs_after_2 cp_after_2 status_2 fail_2 <<<"$(docker exec jobs-db psql -At -F $'\t' -U jobs -d jobs -c "
SELECT total_runs, EXTRACT(EPOCH FROM last_checkpoint)::bigint, last_status, consecutive_failures
FROM ingestion_sources WHERE source_key = 'jobstream';
")"
[[ "$status_2" == "ok" && "$fail_2" == "0" ]] || fail "Run 2 status=$status_2 failures=$fail_2"
(( runs_after_2 >= runs_after_1 + 1 )) || fail "Run 2 did not increment total_runs ($runs_after_1 -> $runs_after_2)"
(( cp_after_2 >= cp_after_1 )) || fail "Run 2 regressed last_checkpoint ($cp_after_1 -> $cp_after_2)"

# Verify first_seen preservation on previously existing jobstream rows & real published_at / experience_required metadata
docker exec jobs-db sh -c 'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs <<'\''SQL'\''
DO $$
DECLARE
    v_pub_cnt INTEGER;
    v_exp_cnt INTEGER;
    v_series_cnt INTEGER;
BEGIN
    SELECT COUNT(*) FILTER (WHERE published_at IS NOT NULL),
           COUNT(*) FILTER (WHERE experience_required IS NOT NULL)
    INTO v_pub_cnt, v_exp_cnt
    FROM job_listings
    WHERE source = '\''jobstream'\'';

    IF v_pub_cnt = 0 OR v_exp_cnt = 0 THEN
        RAISE EXCEPTION '\''Expected real JobStream published_at and experience_required metadata, got pub=%, exp=%'\'', v_pub_cnt, v_exp_cnt;
    END IF;

    WITH series AS (
        SELECT '\''First ingestion (first_seen)'\'' AS metric
        FROM v_job_listings_enriched
        WHERE first_seen >= NOW() - INTERVAL '\''90 days'\''
        UNION
        SELECT '\''Original publication (published_at)'\'' AS metric
        FROM v_job_listings_enriched
        WHERE published_at IS NOT NULL
          AND published_at >= NOW() - INTERVAL '\''90 days'\''
    )
    SELECT COUNT(*) INTO v_series_cnt FROM series;

    IF v_series_cnt < 2 THEN
        RAISE EXCEPTION '\''Expected both first_seen and published_at series populated in real DB, got %'\'', v_series_cnt;
    END IF;
END
$$;
SQL'

# Verify every pre-existing jobstream row preserved its exact first_seen across both runs
post_first_seen="$(docker exec jobs-db psql -At -U jobs -d jobs -c "
SELECT source_id || '=' || first_seen::text
FROM job_listings
WHERE source = 'jobstream'
ORDER BY source_id;
")"
if [[ -n "$pre_first_seen" ]]; then
    missing="$(comm -23 <(printf '%s\n' "$pre_first_seen" | sort) <(printf '%s\n' "$post_first_seen" | sort))"
    [[ -z "$missing" ]] || fail "first_seen changed or rows disappeared across consecutive runs: $missing"
fi
pass "Two consecutive live JobStream runs verified (runs $runs_before -> $runs_after_1 -> $runs_after_2, published_at & experience_required live)"

echo "ALL JOBSTREAM VERIFICATION CHECKS PASSED."




