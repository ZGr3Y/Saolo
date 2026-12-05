#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

LEGACY_WORKFLOW_ID="GSaqA5IGpEqRNJGl"
MIN_EXISTING_LISTINGS=305

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

echo "=== 1. Container runtime hardening & health ==="
docker compose config --quiet || fail "compose.yaml failed docker compose config validation"
for spec in "jobs-db:1073741824" "n8n:1610612736" "grafana:805306368"; do
    svc="${spec%%:*}"
    expected_mem="${spec##*:}"
    for _ in $(seq 1 20); do
        health="$(docker inspect -f '{{.State.Health.Status}}' "$svc")"
        [[ "$health" == "healthy" ]] && break
        sleep 1
    done
    [[ "$health" == "healthy" ]] || fail "$svc is not healthy (status=$health)"

    sec_opt="$(docker inspect -f '{{join .HostConfig.SecurityOpt ","}}' "$svc")"
    mem="$(docker inspect -f '{{.HostConfig.Memory}}' "$svc")"
    pids="$(docker inspect -f '{{.HostConfig.PidsLimit}}' "$svc")"
    log_driver="$(docker inspect -f '{{.HostConfig.LogConfig.Type}}' "$svc")"
    log_size="$(docker inspect -f '{{index .HostConfig.LogConfig.Config "max-size"}}' "$svc")"
    log_file="$(docker inspect -f '{{index .HostConfig.LogConfig.Config "max-file"}}' "$svc")"

    [[ "$sec_opt" == *"no-new-privileges:true"* ]] || fail "$svc missing no-new-privileges ($sec_opt)"
    [[ "$mem" == "$expected_mem" ]] || fail "$svc memory=$mem expected $expected_mem"
    [[ "$pids" == "256" ]] || fail "$svc pids_limit=$pids expected 256"
    [[ "$log_driver" == "json-file" && "$log_size" == "10m" && "$log_file" == "3" ]] \
        || fail "$svc logging mismatch ($log_driver $log_size $log_file)"
    pass "$svc healthy with no-new-privileges, mem=$mem, pids=256, json-file 10m x 3"
done

echo "=== 2. n8n pruning, telemetry disabled & SQLite compaction ==="
n8n_env="$(docker exec n8n env)"
for kv in \
    "EXECUTIONS_DATA_PRUNE=true" \
    "EXECUTIONS_DATA_MAX_AGE=24" \
    "EXECUTIONS_DATA_PRUNE_MAX_COUNT=100" \
    "EXECUTIONS_DATA_SAVE_ON_SUCCESS=none" \
    "EXECUTIONS_DATA_SAVE_ON_ERROR=all" \
    "EXECUTIONS_DATA_SAVE_MANUAL_EXECUTIONS=true" \
    "EXECUTIONS_DATA_SAVE_ON_PROGRESS=false" \
    "N8N_DIAGNOSTICS_ENABLED=false" \
    "N8N_VERSION_NOTIFICATIONS_ENABLED=false" \
    "N8N_PERSONALIZATION_ENABLED=false" \
    "N8N_HIRING_BANNER_ENABLED=false"; do
    grep -Fxq "$kv" <<<"$n8n_env" || fail "n8n missing env $kv"
done
pass "n8n runtime env pruning & telemetry flags verified"

docker exec n8n node -e '
const fs = require("fs");
const { DatabaseSync } = require("node:sqlite");
const dbPath = "/home/node/.n8n/database.sqlite";
const sizeMB = fs.statSync(dbPath).size / 1048576;
if (sizeMB > 100) { console.error("SQLite still bloated:", sizeMB); process.exit(1); }
const db = new DatabaseSync(dbPath, { readOnly: true });
const legacyId = process.env.LEGACY_WORKFLOW_ID || "GSaqA5IGpEqRNJGl";
const workflows = db.prepare("SELECT id, name, active, settings FROM workflow_entity WHERE id = ? OR active = 1").all(legacyId);
if (!workflows.some(w => w.id === legacyId)) {
  console.error("Missing expected workflow:", legacyId);
  process.exit(1);
}
for (const wf of workflows) {
  const settings = JSON.parse(wf.settings || "{}");
  if (settings.saveDataSuccessExecution !== "none" || settings.saveDataErrorExecution !== "all" || settings.saveManualExecutions !== true) {
    console.error("Unexpected workflow retention settings:", wf.id, wf.name, settings);
    process.exit(1);
  }
}
const counts = db.prepare("SELECT status, mode, COUNT(*) AS cnt FROM execution_entity GROUP BY 1,2").all();
const totalExecs = counts.reduce((acc, r) => acc + r.cnt, 0);
if (totalExecs > 100) {
  console.error("Execution pruning max count exceeded:", totalExecs, counts);
  process.exit(1);
}
console.log("n8n SQLite OK:", { sizeMB: +sizeMB.toFixed(2), workflowsChecked: workflows.length, totalExecs, counts });
'
pass "n8n SQLite compacted and workflow retention settings verified"

echo "=== 3. Postgres init escaping, SECURITY INVOKER, views & grafana_reader ==="
bash -n postgres/init/01-init.sh
grep -q "format('CREATE ROLE grafana_reader LOGIN PASSWORD %L'" postgres/init/01-init.sh \
    || fail "01-init.sh missing format('%L') password escaping"
pass "01-init.sh syntax and parameterized format('%L') escaping verified"

docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs <<'SQL'
DO $$
DECLARE
    v_bad_funcs TEXT;
    v_bad_views TEXT;
    v_self_join_count INTEGER;
    v_total_rows INTEGER;
    v_unbackfilled INTEGER;
BEGIN
    SELECT string_agg(proname, ', ')
    INTO v_bad_funcs
    FROM pg_proc
    WHERE pronamespace = 'public'::regnamespace
      AND (
          prosecdef IS TRUE
          OR proconfig IS NULL
          OR NOT ('search_path=public, pg_temp' = ANY(proconfig))
      );
    IF v_bad_funcs IS NOT NULL THEN
        RAISE EXCEPTION 'Functions failing SECURITY INVOKER / search_path check: %', v_bad_funcs;
    END IF;

    SELECT string_agg(relname, ', ')
    INTO v_bad_views
    FROM pg_class
    WHERE relnamespace = 'public'::regnamespace
      AND relkind = 'v'
      AND (reloptions IS NULL OR NOT ('security_invoker=true' = ANY(reloptions)));
    IF v_bad_views IS NOT NULL THEN
        RAISE EXCEPTION 'Views missing security_invoker=true: %', v_bad_views;
    END IF;

    SELECT COUNT(*) INTO v_total_rows FROM job_listings;
    IF v_total_rows < 305 THEN
        RAISE EXCEPTION 'Expected >= 305 existing job_listings preserved, found %', v_total_rows;
    END IF;

    SELECT COUNT(*) INTO v_unbackfilled FROM job_listings WHERE search_tsv IS NULL;
    IF v_unbackfilled <> 0 THEN
        RAISE EXCEPTION 'Found % rows with NULL search_tsv after backfill', v_unbackfilled;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'public' AND indexname = 'idx_job_listings_search_tsv'
          AND indexdef ILIKE '%USING gin%'
    ) THEN
        RAISE EXCEPTION 'Missing GIN index idx_job_listings_search_tsv';
    END IF;

    SELECT COUNT(*)
    INTO v_self_join_count
    FROM regexp_matches(pg_get_viewdef('v_job_listings_table'::regclass), '\mjob_listings\M', 'g');
    IF v_self_join_count > 1 THEN
        RAISE EXCEPTION 'v_job_listings_table still references job_listings % times', v_self_join_count;
    END IF;
END
$$;
SQL
pass "SECURITY INVOKER, locked search_path, security_invoker views, GIN index, backfill & no self-join verified"

docker exec jobs-db sh -c 'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs <<'\''SQL'\''
DO $$
BEGIN
    IF current_setting('\''transaction_read_only'\'') <> '\''on'\'' THEN
        RAISE EXCEPTION '\''Expected transaction_read_only=on, got %'\'', current_setting('\''transaction_read_only'\'');
    END IF;
    IF current_setting('\''statement_timeout'\'') <> '\''10s'\'' THEN
        RAISE EXCEPTION '\''Expected statement_timeout=10s, got %'\'', current_setting('\''statement_timeout'\'');
    END IF;
    IF current_setting('\''idle_in_transaction_session_timeout'\'') <> '\''30s'\'' THEN
        RAISE EXCEPTION '\''Expected idle_in_transaction_session_timeout=30s, got %'\'', current_setting('\''idle_in_transaction_session_timeout'\'');
    END IF;
END
$$;
SELECT COUNT(*) FROM v_source_health;
SQL'
if docker exec jobs-db sh -c 'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs -c "DELETE FROM job_listings WHERE false;"' >/dev/null 2>&1; then
    fail "grafana_reader was unexpectedly allowed to run DELETE"
fi
pass "grafana_reader read-only enforcement and timeouts verified"

echo "=== 4. Unit tests inside rolled-back transaction (constraints, Compute-on-Write, batch-upsert idempotency) ==="
docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs <<'SQL'
BEGIN;

-- 4a. Verify CHECK constraints reject invalid inputs.
DO $$
DECLARE
    v_failed BOOLEAN;
BEGIN
    -- Blank source
    v_failed := FALSE;
    BEGIN
        INSERT INTO job_listings (source, source_id, title) VALUES ('   ', 'id1', 'Test');
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    IF NOT v_failed THEN RAISE EXCEPTION 'Blank source was not rejected'; END IF;

    -- Invalid min_years_experience (31)
    v_failed := FALSE;
    BEGIN
        ALTER TABLE job_listings DISABLE TRIGGER trg_job_listings_compute_derived;
        INSERT INTO job_listings (source, source_id, title, min_years_experience) VALUES ('test', 'bad-yr', 'Test', 31);
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    ALTER TABLE job_listings ENABLE TRIGGER trg_job_listings_compute_derived;
    IF NOT v_failed THEN RAISE EXCEPTION 'min_years_experience=31 was not rejected'; END IF;

    -- Invalid work_mode
    v_failed := FALSE;
    BEGIN
        ALTER TABLE job_listings DISABLE TRIGGER trg_job_listings_compute_derived;
        INSERT INTO job_listings (source, source_id, title, work_mode) VALUES ('test', 'bad-wm', 'Test', 'Mars');
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    ALTER TABLE job_listings ENABLE TRIGGER trg_job_listings_compute_derived;
    IF NOT v_failed THEN RAISE EXCEPTION 'Invalid work_mode was not rejected'; END IF;

    -- removed=TRUE with removed_at IS NULL
    v_failed := FALSE;
    BEGIN
        ALTER TABLE job_listings DISABLE TRIGGER trg_job_listings_compute_derived;
        INSERT INTO job_listings (source, source_id, title, removed, removed_at) VALUES ('test', 'bad-rem', 'Test', TRUE, NULL);
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    ALTER TABLE job_listings ENABLE TRIGGER trg_job_listings_compute_derived;
    IF NOT v_failed THEN RAISE EXCEPTION 'removed=TRUE without removed_at was not rejected'; END IF;

    -- removed=FALSE with non-null removed_at
    v_failed := FALSE;
    BEGIN
        ALTER TABLE job_listings DISABLE TRIGGER trg_job_listings_compute_derived;
        INSERT INTO job_listings (source, source_id, title, removed, removed_at) VALUES ('test', 'bad-active-rem', 'Test', FALSE, NOW());
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    ALTER TABLE job_listings ENABLE TRIGGER trg_job_listings_compute_derived;
    IF NOT v_failed THEN RAISE EXCEPTION 'removed=FALSE with non-null removed_at was not rejected'; END IF;
END
$$;

-- 4b. Verify upsert_job_listings_batch: Compute-on-Write, expired/closed filtering, first_seen preservation & zero MVCC churn.
DO $$
DECLARE
    v_batch JSONB;
    v_res RECORD;
    v_row RECORD;
    v_first_seen TIMESTAMPTZ;
    v_ctid_before TID;
    v_ctid_after TID;
    v_xmin_before XID;
    v_xmin_after XID;
BEGIN
    v_batch := jsonb_build_array(
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-1',
            'title', 'Backend Software Engineer',
            'company', 'Acme Corp',
            'location', 'Remote, US',
            'description', '<p>Founded 20 years ago. Must be at least 18 years old. 2-year contract. Requires 3+ years of Python and PostgreSQL experience.</p>',
            'url', 'https://example.com/u-1',
            'source_updated_at', '2026-11-29T10:00:00Z',
            'published_at', '2026-11-28T09:00:00Z',
            'expires_at', (NOW() + INTERVAL '7 days')::TEXT
        ),
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-2',
            'title', 'Associate Director of Mid-Market Operations',
            'company', 'Acme Corp',
            'location', 'Hybrid - Berlin, Germany',
            'description', 'Lead enterprise operations.',
            'url', 'https://example.com/u-2',
            'raw_seniority', 'Any',
            'source_updated_at', '2026-11-29T10:00:00Z'
        ),
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-3',
            'title', 'Software Developer',
            'company', 'Nordic Tech',
            'location', 'Stockholm',
            'description', 'Great starter role.',
            'url', 'https://example.com/u-3',
            'experience_required', FALSE,
            'source_updated_at', '2026-11-29T10:00:00Z'
        ),
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-expired',
            'title', 'Already Expired Role',
            'company', 'Acme Corp',
            'location', 'Remote',
            'description', 'Expired',
            'expires_at', (NOW() - INTERVAL '1 hour')::TEXT
        ),
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-closed',
            'title', 'Already Closed Role',
            'company', 'Acme Corp',
            'location', 'Remote',
            'description', 'Closed',
            'removed', TRUE
        )
    );

    SELECT * INTO v_res FROM upsert_job_listings_batch(v_batch);
    IF v_res.processed_count <> 3 OR v_res.inserted_count <> 3 OR v_res.updated_count <> 0 OR v_res.skipped_count <> 0 THEN
        RAISE EXCEPTION 'First batch upsert mismatch: %', v_res;
    END IF;

    IF EXISTS (SELECT 1 FROM job_listings WHERE source = 'test_src' AND source_id IN ('u-expired', 'u-closed')) THEN
        RAISE EXCEPTION 'Expired or already-closed offers should not be inserted';
    END IF;

    -- Verify Compute-on-Write outputs through public analytical view.
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'test_src' AND source_id = 'u-1';
    IF v_row.work_mode <> 'Remote' OR v_row.country_or_area <> 'United States'
       OR v_row.min_years_experience <> 3 OR v_row.seniority <> 'Mid / Intermediate'
       OR v_row.seniority_source <> 'years_regex'
       OR NOT (v_row.search_tsv @@ websearch_to_tsquery('simple', 'python postgresql')) THEN
        RAISE EXCEPTION 'u-1 derived attributes mismatch: wm=%, geo=%, yrs=%, sen=%, src=%',
            v_row.work_mode, v_row.country_or_area, v_row.min_years_experience, v_row.seniority, v_row.seniority_source;
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'test_src' AND source_id = 'u-2';
    IF v_row.work_mode <> 'Hybrid' OR v_row.country_or_area <> 'Germany' OR v_row.seniority = 'Junior / Entry' THEN
        RAISE EXCEPTION 'u-2 false-friend/geography mismatch: wm=%, geo=%, sen=%',
            v_row.work_mode, v_row.country_or_area, v_row.seniority;
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'test_src' AND source_id = 'u-3';
    IF v_row.seniority <> 'Junior / Entry' OR v_row.seniority_source <> 'api_native' THEN
        RAISE EXCEPTION 'u-3 api_native experience_required=false mismatch: sen=%, src=%',
            v_row.seniority, v_row.seniority_source;
    END IF;

    -- Capture physical tuple version (ctid, xmin) and first_seen before identical re-upsert.
    SELECT ctid, xmin, first_seen INTO v_ctid_before, v_xmin_before, v_first_seen
    FROM job_listings WHERE source = 'test_src' AND source_id = 'u-1';

    -- Identical re-upsert must skip all 3 rows with zero MVCC tuple rewrite.
    SELECT * INTO v_res FROM upsert_job_listings_batch(v_batch);
    IF v_res.inserted_count <> 0 OR v_res.updated_count <> 0 OR v_res.skipped_count <> 3 THEN
        RAISE EXCEPTION 'Idempotent re-upsert did not skip unchanged rows: %', v_res;
    END IF;

    SELECT ctid, xmin INTO v_ctid_after, v_xmin_after
    FROM job_listings WHERE source = 'test_src' AND source_id = 'u-1';
    IF v_ctid_before <> v_ctid_after OR v_xmin_before <> v_xmin_after THEN
        RAISE EXCEPTION 'MVCC rewrite detected on unchanged batch upsert!';
    END IF;

    -- Out-of-order older update must be ignored.
    SELECT * INTO v_res FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-1',
            'title', 'Stale Title',
            'source_updated_at', '2026-11-28T00:00:00Z'
        )
    ));
    IF v_res.updated_count <> 0 OR v_res.skipped_count <> 1 THEN
        RAISE EXCEPTION 'Out-of-order update was not ignored: %', v_res;
    END IF;

    -- Newer content change updates row while preserving first_seen.
    SELECT * INTO v_res FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-1',
            'title', 'Senior Backend Engineer',
            'company', 'Acme Corp',
            'location', 'Remote, US',
            'description', 'Updated description',
            'source_updated_at', '2026-11-29T12:00:00Z'
        )
    ));
    IF v_res.updated_count <> 1 THEN
        RAISE EXCEPTION 'Changed update did not apply: %', v_res;
    END IF;
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'test_src' AND source_id = 'u-1';
    IF v_row.first_seen <> v_first_seen OR v_row.seniority <> 'Senior' OR v_row.seniority_source <> 'title_rule' THEN
        RAISE EXCEPTION 'Updated row lost first_seen or failed recompute: sen=%, src=%', v_row.seniority, v_row.seniority_source;
    END IF;

    -- Regression: "more than 5 years of experience" must be captured, not stripped as company age.
    IF extract_min_years_experience('In business for over 20 years. Candidate needs more than 5 years of experience in Go.') <> 5 THEN
        RAISE EXCEPTION 'extract_min_years_experience failed on "more than 5 years of experience"';
    END IF;

    -- Regression: UPDATE changing location without touching work_mode must re-derive work_mode cleanly.
    UPDATE job_listings SET location = 'On-site, Berlin, Germany' WHERE source = 'test_src' AND source_id = 'u-1';
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'test_src' AND source_id = 'u-1';
    IF v_row.work_mode <> 'Onsite' OR v_row.country_or_area <> 'Germany' THEN
        RAISE EXCEPTION 'Location update pinned stale work_mode/country: wm=%, geo=%', v_row.work_mode, v_row.country_or_area;
    END IF;

    -- Regression: partial batch-upsert omitting location/description preserves existing values and skips MVCC rewrite.
    SELECT * INTO v_res FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object(
            'source', 'test_src',
            'source_board', 'board_a',
            'source_id', 'u-1',
            'title', 'Senior Backend Engineer',
            'source_updated_at', '2026-11-29T12:00:00Z'
        )
    ));
    IF v_res.updated_count <> 0 OR v_res.skipped_count <> 1 THEN
        RAISE EXCEPTION 'Partial unchanged batch upsert clobbered fields or triggered update: %', v_res;
    END IF;

    -- Regression: legacy Greenhouse insert without source_board defaults to gitlab for v_source_health accuracy.
    INSERT INTO job_listings (source, source_id, title, company) VALUES ('greenhouse', 'legacy-gh-1', 'Engineer', 'GitLab');
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'greenhouse' AND source_id = 'legacy-gh-1';
    IF v_row.source_board <> 'gitlab' THEN
        RAISE EXCEPTION 'Legacy greenhouse insert did not default source_board to gitlab: %', v_row.source_board;
    END IF;
END
$$;

ROLLBACK;
SQL
pass "CHECK constraints, Compute-on-Write, and zero-MVCC-churn batch-upsert verified (rolled back cleanly)"

echo "=== 5. Grafana dashboard sqlstring escaping & live grafana_reader query execution ==="
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)

sql_queries = []
for var in dash.get("templating", {}).get("list", []):
    if var.get("type") == "query" and var.get("query"):
        sql_queries.append((f"var:{var['name']}", var["query"]))

for panel in dash.get("panels", []):
    for t in panel.get("targets", []):
        if t.get("rawSql"):
            sql_queries.append((f"panel:{panel['id']}:{panel.get('title','')}", t["rawSql"]))

# Ensure every template variable inside SQL uses :sqlstring
for name, sql in sql_queries:
    for m in re.finditer(r"\$\{([^}]+)\}", sql):
        expr = m.group(1)
        if not expr.endswith(":sqlstring"):
            sys.exit(f"Unescaped SQL template variable ${{{expr}}} in {name}")
    if re.search(r"'\$\{[^}]+\}'", sql):
        sys.exit(f"Quoted raw variable found in {name}")

# Execute every query as grafana_reader across normal and quote-injection-like values
def substitute(sql, status_val):
    def sqlstr(val):
        return "'" + val.replace("'", "''") + "'"
    s = sql
    s = s.replace("${source:sqlstring}", "'greenhouse','jobstream'")
    s = s.replace("${company:sqlstring}", "'GitLab','O''Reilly'")
    s = s.replace("${seniority:sqlstring}", "'Senior','Junior / Entry','Not specified'")
    s = s.replace("${seniority_source:sqlstring}", "'api_native','title_rule','years_regex','unclassified'")
    s = s.replace("${work_mode:sqlstring}", "'Remote','Hybrid','Onsite','Not specified'")
    s = s.replace("${role_domain:sqlstring}", "'IT','Non-IT'")
    s = s.replace("${salary_band:sqlstring}", "'Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+'")
    s = s.replace("${search:sqlstring}", "''")
    s = s.replace("${status:sqlstring}", sqlstr(status_val))
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", r"\1 >= NOW() - INTERVAL '90 days'", s)
    return s

for status_val in ("active", "all", "removed", "' OR '1'='1"):
    bundle = "\n".join(substitute(sql, status_val) for _, sql in sql_queries)
    proc = subprocess.run(
        [
            "docker", "exec", "-i", "jobs-db", "sh", "-c",
            'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs >/dev/null'
        ],
        input=bundle,
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"Dashboard SQL failed for status={status_val!r}: {proc.stderr}")

print(f"Executed {len(sql_queries)} dashboard/variable queries x 4 status modes as grafana_reader cleanly.")
PY
pass "All Grafana dashboard queries verified with sqlstring escaping under grafana_reader"

echo "ALL PREFACTOR VERIFICATION CHECKS PASSED."
