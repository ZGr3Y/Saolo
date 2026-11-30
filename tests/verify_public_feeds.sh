#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

echo "=== 1. SQL seam: source registry, 304 tracking, expiration sweep, HEAD checks & attribution ==="
docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs <<'SQL'
BEGIN;

DO $$
DECLARE
    v_src RECORD;
    v_up RECORD;
    v_sweep RECORD;
    v_head RECORD;
    v_row RECORD;
    v_stale_count INTEGER;
    v_ctid_before TID;
    v_xmin_before XID;
    v_ctid_after TID;
    v_xmin_after XID;
    v_removed_at TIMESTAMPTZ;
    v_first_seen TIMESTAMPTZ;
    v_i INTEGER;
BEGIN
    -- 1a. Verify ingestion_sources configuration for the 3 hourly public feeds.
    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'jobicy';
    IF v_src.endpoint_url <> 'https://jobicy.com/api/jobs'
       OR v_src.poll_interval_minutes <> 60
       OR v_src.enabled IS NOT TRUE THEN
        RAISE EXCEPTION 'Jobicy source config mismatch: url=%, interval=%, enabled=%',
            v_src.endpoint_url, v_src.poll_interval_minutes, v_src.enabled;
    END IF;

    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'himalayas';
    IF v_src.endpoint_url <> 'https://himalayas.app/jobs/api'
       OR v_src.poll_interval_minutes <> 60
       OR v_src.enabled IS NOT TRUE THEN
        RAISE EXCEPTION 'Himalayas source config mismatch: url=%, interval=%, enabled=%',
            v_src.endpoint_url, v_src.poll_interval_minutes, v_src.enabled;
    END IF;

    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'arbeitnow';
    IF v_src.endpoint_url <> 'https://www.arbeitnow.com/api/job-board-api'
       OR v_src.poll_interval_minutes <> 60
       OR v_src.enabled IS NOT TRUE THEN
        RAISE EXCEPTION 'Arbeitnow source config mismatch: url=%, interval=%, enabled=%',
            v_src.endpoint_url, v_src.poll_interval_minutes, v_src.enabled;
    END IF;

    -- 1b. Verify record_ingestion_source_success & record_ingestion_source_304.
    UPDATE ingestion_sources
    SET consecutive_failures = 2, last_status = 'error', http_304_hits = 0, total_runs = 10
    WHERE source_key = 'himalayas';

    PERFORM record_ingestion_source_success(
        'himalayas',
        60,
        '"etag-him-v1"',
        'Sun, 29 Nov 2026 12:00:00 GMT'
    );
    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'himalayas';
    IF v_src.last_status <> 'ok'
       OR v_src.last_count <> 60
       OR v_src.total_runs <> 11
       OR v_src.consecutive_failures <> 0
       OR v_src.etag <> '"etag-him-v1"'
       OR v_src.last_modified <> 'Sun, 29 Nov 2026 12:00:00 GMT' THEN
        RAISE EXCEPTION 'record_ingestion_source_success mismatch: %', v_src;
    END IF;

    PERFORM record_ingestion_source_304('himalayas', NULL, NULL);
    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'himalayas';
    IF v_src.last_status <> 'not_modified'
       OR v_src.last_count <> 0
       OR v_src.total_runs <> 12
       OR v_src.http_304_hits <> 1
       OR v_src.consecutive_failures <> 0
       OR v_src.etag <> '"etag-him-v1"'
       OR v_src.last_modified <> 'Sun, 29 Nov 2026 12:00:00 GMT' THEN
        RAISE EXCEPTION 'record_ingestion_source_304 mismatch: %', v_src;
    END IF;

    -- 1c. Batch upsert structured native fields across Jobicy, Himalayas, Arbeitnow;
    --     already-expired Himalayas offer must be ignored and never inserted.
    SELECT * INTO v_up FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object(
            'source', 'jobicy',
            'source_board', '',
            'source_id', 'tdd-jobicy-1',
            'title', 'Backend Engineer',
            'company', 'RemoteCo',
            'location', 'Germany; Portugal',
            'description', '<p>Build APIs with Go and PostgreSQL.</p>',
            'url', 'https://jobicy.com/jobs/tdd-jobicy-1',
            'published_at', '2026-11-29T09:00:00Z',
            'source_updated_at', '2026-11-29T09:00:00Z',
            'raw_seniority', 'Entry-Level, Junior',
            'work_mode', 'Remote'
        ),
        jsonb_build_object(
            'source', 'himalayas',
            'source_board', '',
            'source_id', 'tdd-him-active',
            'title', 'Platform Engineer',
            'company', 'CloudPeak',
            'location', 'Germany; Netherlands',
            'description', '<p>Kubernetes and Terraform platform.</p>',
            'url', 'https://himalayas.app/companies/cloudpeak/jobs/platform-engineer?utm_source=api',
            'published_at', '2026-11-28T10:00:00Z',
            'expires_at', (NOW() + INTERVAL '5 days')::TEXT,
            'source_updated_at', '2026-11-28T10:00:00Z',
            'raw_seniority', 'Mid-level',
            'work_mode', 'Remote'
        ),
        jsonb_build_object(
            'source', 'himalayas',
            'source_board', '',
            'source_id', 'tdd-him-already-expired',
            'title', 'Stale Expired Listing',
            'company', 'CloudPeak',
            'location', 'Worldwide',
            'description', 'Already expired at fetch time.',
            'url', 'https://himalayas.app/companies/cloudpeak/jobs/stale?utm_source=api',
            'published_at', '2026-10-01T10:00:00Z',
            'expires_at', (NOW() - INTERVAL '10 minutes')::TEXT,
            'raw_seniority', 'Senior',
            'work_mode', 'Remote'
        ),
        jsonb_build_object(
            'source', 'arbeitnow',
            'source_board', '',
            'source_id', 'tdd-ab-1',
            'title', 'Werkstudent Software Engineering',
            'company', 'BerlinTech GmbH',
            'location', 'Darmstadt, DE',
            'description', '<p>Python and TypeScript role.</p>',
            'url', 'https://www.arbeitnow.com/jobs/companies/berlintech/tdd-ab-1',
            'published_at', '2026-11-29T08:00:00Z',
            'source_updated_at', '2026-11-29T08:00:00Z',
            'work_mode', 'Remote'
        )
    ));
    IF v_up.inserted_count <> 3 THEN
        RAISE EXCEPTION 'Expected 3 active inserts (1 expired ignored), got %', v_up;
    END IF;
    IF EXISTS (SELECT 1 FROM job_listings WHERE source = 'himalayas' AND source_id = 'tdd-him-already-expired') THEN
        RAISE EXCEPTION 'Already-expired Himalayas listing must never be inserted';
    END IF;

    -- 1c-bis. Regression: Himalayas NULL or non-numeric expiryDate must never be dropped or raise a cast error.
    WITH sample(item) AS (
        VALUES
            (jsonb_build_object('guid', 'h-null', 'expiryDate', NULL)),
            (jsonb_build_object('guid', 'h-bad', 'expiryDate', 'not-a-timestamp')),
            (jsonb_build_object('guid', 'h-future', 'expiryDate', EXTRACT(EPOCH FROM NOW() + INTERVAL '2 days')::bigint)),
            (jsonb_build_object('guid', 'h-past', 'expiryDate', EXTRACT(EPOCH FROM NOW() - INTERVAL '2 hours')::bigint))
    ),
    kept AS (
        SELECT item->>'guid' AS guid
        FROM sample
        WHERE CASE
            WHEN COALESCE(item->>'expiryDate', '') ~ '^\d+(\.\d+)?$'
                THEN to_timestamp((item->>'expiryDate')::double precision) > NOW()
            ELSE TRUE
        END
    )
    SELECT COUNT(*) INTO v_stale_count FROM kept;
    IF v_stale_count <> 3 THEN
        RAISE EXCEPTION 'Expected 3 kept Himalayas items (null, non-numeric, future) and 1 expired dropped, got %', v_stale_count;
    END IF;

    -- Verify native fields & derived columns via public views.
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'jobicy' AND source_id = 'tdd-jobicy-1';
    IF v_row.seniority <> 'Junior / Entry' OR v_row.seniority_source <> 'api_native'
       OR v_row.work_mode <> 'Remote' OR v_row.country_or_area <> 'Germany' THEN
        RAISE EXCEPTION 'Jobicy derived mismatch: sen=%, src=%, wm=%, geo=%',
            v_row.seniority, v_row.seniority_source, v_row.work_mode, v_row.country_or_area;
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'himalayas' AND source_id = 'tdd-him-active';
    IF v_row.seniority <> 'Mid / Intermediate' OR v_row.seniority_source <> 'api_native'
       OR v_row.work_mode <> 'Remote' OR v_row.expires_at IS NULL THEN
        RAISE EXCEPTION 'Himalayas derived mismatch: sen=%, src=%, wm=%, exp=%',
            v_row.seniority, v_row.seniority_source, v_row.work_mode, v_row.expires_at;
    END IF;
    v_first_seen := v_row.first_seen;

    -- 1d. SQL expiration sweep transitions previously active Himalayas row when expires_at passes.
    UPDATE job_listings
    SET expires_at = NOW() - INTERVAL '5 minutes'
    WHERE source = 'himalayas' AND source_id = 'tdd-him-active';

    SELECT * INTO v_sweep FROM sweep_expired_job_listings();
    IF v_sweep.expired_count < 1 THEN
        RAISE EXCEPTION 'Expected >= 1 expired listing swept, got %', v_sweep.expired_count;
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'himalayas' AND source_id = 'tdd-him-active';
    IF v_row.removed IS NOT TRUE
       OR v_row.removed_at IS NULL
       OR v_row.description <> '<p>Kubernetes and Terraform platform.</p>'
       OR v_row.first_seen <> v_first_seen THEN
        RAISE EXCEPTION 'Swept Himalayas row did not transition cleanly or lost data';
    END IF;
    v_removed_at := v_row.removed_at;

    -- Re-running sweep must be a zero-MVCC-churn no-op for already-removed rows.
    SELECT ctid, xmin INTO v_ctid_before, v_xmin_before
    FROM job_listings WHERE source = 'himalayas' AND source_id = 'tdd-him-active';

    SELECT * INTO v_sweep FROM sweep_expired_job_listings();
    IF v_sweep.expired_count <> 0 THEN
        RAISE EXCEPTION 'Expected 0 swept on immediate re-run, got %', v_sweep.expired_count;
    END IF;

    SELECT ctid, xmin INTO v_ctid_after, v_xmin_after
    FROM job_listings WHERE source = 'himalayas' AND source_id = 'tdd-him-active';
    IF v_ctid_before <> v_ctid_after OR v_xmin_before <> v_xmin_after THEN
        RAISE EXCEPTION 'Second expiration sweep rewrote already-removed tuple';
    END IF;

    -- 1e. Bounded HTTP HEAD selection (max 15 stale active jobicy/arbeitnow URLs) & result application.
    -- Mark all pre-existing jobicy/arbeitnow rows as checked 1h ago so only our test rows are stale.
    UPDATE job_listings
    SET last_checked_at = NOW() - INTERVAL '1 hour'
    WHERE source IN ('jobicy', 'arbeitnow')
      AND source_id NOT LIKE 'tdd-%';

    FOR v_i IN 1..20 LOOP
        INSERT INTO job_listings (source, source_id, title, company, url, last_checked_at)
        VALUES (
            CASE WHEN v_i % 2 = 0 THEN 'jobicy' ELSE 'arbeitnow' END,
            'tdd-head-' || v_i,
            'Role ' || v_i,
            'TestCo',
            'https://example.invalid/jobs/tdd-head-' || v_i,
            CASE WHEN v_i <= 18 THEN NULL ELSE NOW() - INTERVAL '2 hours' END
        );
    END LOOP;

    -- Even if caller asks for 50, select_stale_paginated_urls hard-caps at 15 and only returns jobicy/arbeitnow.
    SELECT COUNT(*) INTO v_stale_count FROM select_stale_paginated_urls(50, INTERVAL '24 hours');
    IF v_stale_count <> 15 THEN
        RAISE EXCEPTION 'Expected hard cap of 15 stale paginated URLs, got %', v_stale_count;
    END IF;

    IF EXISTS (
        SELECT 1 FROM select_stale_paginated_urls(15, INTERVAL '24 hours')
        WHERE source NOT IN ('jobicy', 'arbeitnow')
    ) THEN
        RAISE EXCEPTION 'select_stale_paginated_urls returned non-paginated source';
    END IF;

    -- Apply mixed HTTP HEAD results: 200 -> alive + last_checked_at; 404/410 -> removed + removed_at; 302/503 -> ignored.
    SELECT * INTO v_head FROM apply_head_check_results_batch(jsonb_build_array(
        jsonb_build_object('source', 'jobicy',    'source_id', 'tdd-head-2', 'status_code', 200),
        jsonb_build_object('source', 'jobicy',    'source_id', 'tdd-head-4', 'status_code', 404),
        jsonb_build_object('source', 'arbeitnow', 'source_id', 'tdd-head-1', 'status_code', 410),
        jsonb_build_object('source', 'arbeitnow', 'source_id', 'tdd-head-3', 'status_code', 302),
        jsonb_build_object('source', 'arbeitnow', 'source_id', 'tdd-head-5', 'status_code', 503)
    ));
    IF v_head.processed_count <> 5 OR v_head.alive_count <> 1 OR v_head.removed_count <> 2 OR v_head.ignored_count <> 2 THEN
        RAISE EXCEPTION 'Unexpected HEAD batch result counts: %', v_head;
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'jobicy' AND source_id = 'tdd-head-2';
    IF v_row.removed IS TRUE OR v_row.last_checked_at IS NULL THEN
        RAISE EXCEPTION 'HTTP 200 HEAD check should stay active and update last_checked_at';
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'jobicy' AND source_id = 'tdd-head-4';
    IF v_row.removed IS NOT TRUE OR v_row.removed_at IS NULL OR v_row.last_checked_at IS NULL THEN
        RAISE EXCEPTION 'HTTP 404 HEAD check should mark removed=true with removed_at and last_checked_at';
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'arbeitnow' AND source_id = 'tdd-head-1';
    IF v_row.removed IS NOT TRUE OR v_row.removed_at IS NULL OR v_row.last_checked_at IS NULL THEN
        RAISE EXCEPTION 'HTTP 410 Gone HEAD check should mark removed=true with removed_at and last_checked_at';
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'arbeitnow' AND source_id = 'tdd-head-3';
    IF v_row.removed IS TRUE OR v_row.last_checked_at IS NOT NULL THEN
        RAISE EXCEPTION 'HTTP 302 redirect must not falsely remove or mark checked';
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'arbeitnow' AND source_id = 'tdd-head-5';
    IF v_row.removed IS TRUE OR v_row.last_checked_at IS NOT NULL THEN
        RAISE EXCEPTION 'HTTP 503 error must not falsely remove or mark checked';
    END IF;

    -- 1f. Verify explicit source_attribution in v_job_listings_table across all 6 sources.
    INSERT INTO job_listings (source, source_board, source_id, title, company, url)
    VALUES
        ('greenhouse', 'gitlab', 'tdd-attr-gh', 'Eng', 'GitLab', 'https://job-boards.greenhouse.io/gitlab/jobs/1'),
        ('lever', 'spotify', 'tdd-attr-lv', 'Eng', 'Spotify', 'https://jobs.lever.co/spotify/1'),
        ('jobstream', '', 'tdd-attr-js', 'Eng', 'Nordic AB', 'https://arbetsformedlingen.se/1')
    ON CONFLICT DO NOTHING;

    FOR v_row IN
        SELECT source, source_attribution, url
        FROM v_job_listings_table
        WHERE source_id IN ('tdd-jobicy-1', 'tdd-him-active', 'tdd-ab-1', 'tdd-attr-gh', 'tdd-attr-lv', 'tdd-attr-js')
    LOOP
        IF v_row.source_attribution IS NULL OR BTRIM(v_row.source_attribution) = '' THEN
            RAISE EXCEPTION 'Missing source_attribution for source=%', v_row.source;
        END IF;
        IF v_row.source = 'jobicy'     AND v_row.source_attribution NOT ILIKE '%Jobicy%'     THEN RAISE EXCEPTION 'Bad Jobicy attribution: %', v_row.source_attribution; END IF;
        IF v_row.source = 'himalayas'  AND v_row.source_attribution NOT ILIKE '%Himalayas%'  THEN RAISE EXCEPTION 'Bad Himalayas attribution: %', v_row.source_attribution; END IF;
        IF v_row.source = 'arbeitnow'  AND v_row.source_attribution NOT ILIKE '%Arbeitnow%'  THEN RAISE EXCEPTION 'Bad Arbeitnow attribution: %', v_row.source_attribution; END IF;
        IF v_row.source = 'jobstream'  AND v_row.source_attribution NOT ILIKE '%JobStream%'  THEN RAISE EXCEPTION 'Bad JobStream attribution: %', v_row.source_attribution; END IF;
        IF v_row.source = 'greenhouse' AND v_row.source_attribution NOT ILIKE '%Greenhouse%' THEN RAISE EXCEPTION 'Bad Greenhouse attribution: %', v_row.source_attribution; END IF;
        IF v_row.source = 'lever'      AND v_row.source_attribution NOT ILIKE '%Lever%'      THEN RAISE EXCEPTION 'Bad Lever attribution: %', v_row.source_attribution; END IF;
    END LOOP;
END
$$;

ROLLBACK;
SQL
pass "SQL seam (registry, 304 tracking, expiration sweep, bounded HEAD checks, source_attribution) verified"

echo "=== 2. Grafana dashboard seam: explicit source attribution & clickable links under grafana_reader ==="
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)

panels = {p["id"]: p for p in dash.get("panels", [])}
table_panel = panels.get(14)
if not table_panel or table_panel.get("type") != "table":
    sys.exit("Missing browsable job listings table panel (id=14)")

sql = table_panel["targets"][0]["rawSql"]
if "source_attribution" not in sql:
    sys.exit("Table panel (id=14) query must select source_attribution")
if "v_job_listings_table" not in sql:
    sys.exit("Table panel (id=14) must query v_job_listings_table")

# Verify clickable Link override
link_override = next(
    (
        o for o in table_panel.get("fieldConfig", {}).get("overrides", [])
        if o.get("matcher", {}).get("options") == "Link"
    ),
    None,
)
if not link_override:
    sys.exit("Missing Link column override in table panel")
links_prop = next((p for p in link_override.get("properties", []) if p.get("id") == "links"), None)
if not links_prop or not any(
    l.get("targetBlank") is True and l.get("url") == "${__value.raw}"
    for l in links_prop.get("value", [])
):
    sys.exit(f"Missing clickable targetBlank link override on Link column: {links_prop}")

# Verify methodology panel credits all 6 sources
intro_content = panels.get(100, {}).get("options", {}).get("content", "")
for src_name in ("Jobicy", "Himalayas", "Arbeitnow", "JobStream", "Greenhouse", "Lever"):
    if src_name not in intro_content:
        sys.exit(f"Methodology panel (id=100) missing source attribution reference for {src_name}")

# Verify sqlstring escaping and run under grafana_reader across status modes
for m in re.finditer(r"\$\{([^}]+)\}", sql):
    if not m.group(1).endswith(":sqlstring"):
        sys.exit(f"Unescaped template variable ${{{m.group(1)}}} in panel 14")

def substitute(raw_sql, status_val):
    def sqlstr(val):
        return "'" + val.replace("'", "''") + "'"
    s = raw_sql
    s = s.replace("${source:sqlstring}", "'greenhouse','jobstream','jobicy','himalayas','arbeitnow','lever'")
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
        sys.exit(f"Panel 14 failed under grafana_reader for status={status_val!r}: {proc.stderr}")

# Verify every currently stored listing produces non-empty attribution under grafana_reader
proc = subprocess.run(
    [
        "docker", "exec", "-i", "jobs-db", "sh", "-c",
        'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -At -v ON_ERROR_STOP=1 -U grafana_reader -d jobs'
    ],
    input="SELECT COUNT(*) FROM v_job_listings_table WHERE source_attribution IS NULL OR BTRIM(source_attribution) = '';\n",
    text=True,
    capture_output=True,
)
if proc.returncode != 0 or proc.stdout.strip() != "0":
    sys.exit(f"Found rows with missing source_attribution under grafana_reader: stdout={proc.stdout!r}, stderr={proc.stderr!r}")

print("Grafana panel 14 source_attribution, clickable links, and methodology attribution verified under grafana_reader.")
PY
pass "Grafana dashboard source attribution & clickable links verified under grafana_reader"

echo "=== 3. Standalone 60m Public Job Feeds workflow contract & live published state ==="
python3 - <<'PY'
import json, pathlib, sys

wf_path = pathlib.Path("n8n/workflows/public-job-feeds.json")
if not wf_path.exists():
    sys.exit(f"Missing standalone workflow file: {wf_path}")

wf = json.loads(wf_path.read_text(encoding="utf-8"))
nodes = wf.get("nodes", [])
nodes_by_name = {n["name"]: n for n in nodes}

# No Code nodes
if any(n["type"] == "n8n-nodes-base.code" for n in nodes):
    sys.exit("Workflow should use native n8n nodes without Code nodes")

# Schedule trigger: 60 minutes / 1 hour interval (max 1 automated run/hour)
sched = next((n for n in nodes if n["type"] == "n8n-nodes-base.scheduleTrigger"), None)
if not sched:
    sys.exit("Missing scheduleTrigger node")
intervals = sched["parameters"].get("rule", {}).get("interval", [])
is_hourly = any(
    (i.get("field") == "hours" and i.get("hoursInterval") == 1)
    or (i.get("field") == "minutes" and i.get("minutesInterval") == 60)
    for i in intervals
)
if not is_hourly:
    sys.exit(f"Expected 60m / 1h schedule trigger, got: {intervals}")

# Execution settings: skip saving success data on scheduled runs
settings = wf.get("settings", {})
if (
    settings.get("saveDataSuccessExecution") != "none"
    or settings.get("saveDataErrorExecution") != "all"
    or settings.get("saveManualExecutions") is not True
):
    sys.exit(f"Unexpected workflow settings: {settings}")

# Verify HTTP Request nodes: RFC User-Agent, bounded timeout, conditional headers, non-redirecting HEAD, no Arbeitnow UK
http_nodes = [n for n in nodes if n["type"] == "n8n-nodes-base.httpRequest"]
if len(http_nodes) < 6:
    sys.exit(f"Expected HTTP nodes for Jobicy (p1+p2), Himalayas (p1+p2+p3), Arbeitnow (p1), and HEAD checks; found {len(http_nodes)}")

raw_wf = json.dumps(wf).lower()
if "arbeitnow.com/api/uk" in raw_wf or "uk-job-board" in raw_wf:
    sys.exit("Workflow must exclude Arbeitnow UK endpoint")
if "jobicy.com/api/v2/remote-jobs" in raw_wf:
    sys.exit("Workflow must use Jobicy unified endpoint, not legacy v2/remote-jobs")

for h in http_nodes:
    params = h["parameters"]
    headers_blob = json.dumps(params.get("headerParameters", {})) + json.dumps(params.get("jsonHeaders", ""))
    if "tap-jobmarketanalytics-demo/" not in headers_blob.lower():
        sys.exit(f"HTTP node '{h['name']}' missing RFC User-Agent header")
    timeout = params.get("options", {}).get("timeout", 0)
    if not (1000 <= timeout <= 60000):
        sys.exit(f"HTTP node '{h['name']}' missing bounded timeout: {timeout}")

# Verify non-redirecting HTTP HEAD node exists
head_nodes = [h for h in http_nodes if h["parameters"].get("method") == "HEAD"]
if len(head_nodes) != 1:
    sys.exit(f"Expected exactly 1 HTTP HEAD node, found {len(head_nodes)}")
head = head_nodes[0]
redirect_cfg = head["parameters"].get("options", {}).get("redirect", {}).get("redirect", {})
if redirect_cfg.get("followRedirects") is not False:
    sys.exit(f"HTTP HEAD node must explicitly set followRedirects=false, got: {redirect_cfg}")
if head["parameters"].get("options", {}).get("response", {}).get("response", {}).get("neverError") is not True:
    sys.exit("HTTP HEAD node must set neverError=true to observe 404/410 status codes cleanly")

# Verify conditional headers (If-None-Match / If-Modified-Since) on feed page 1 nodes
for feed_node_name in ("HTTP GET Jobicy Page 1", "HTTP GET Himalayas Page 1", "HTTP GET Arbeitnow Page 1"):
    node = nodes_by_name.get(feed_node_name)
    if not node:
        sys.exit(f"Missing expected feed HTTP node: {feed_node_name}")
    blob = json.dumps(node["parameters"])
    if "If-None-Match" not in blob or "If-Modified-Since" not in blob:
        sys.exit(f"{feed_node_name} missing conditional If-None-Match / If-Modified-Since headers")
    if node.get("retryOnFail") is not True or node.get("maxTries", 0) < 2:
        sys.exit(f"{feed_node_name} missing transient retryOnFail config")
    if node.get("onError") != "continueErrorOutput":
        sys.exit(f"{feed_node_name} must isolate errors via continueErrorOutput")

# Verify SQL references for batch upsert, 304 recording, error recording, expiration sweep, and bounded HEAD checks
sql_texts = "\n".join(
    n["parameters"].get("query", "")
    for n in nodes
    if n["type"] == "n8n-nodes-base.postgres"
)
for required_sql in (
    "upsert_job_listings_batch",
    "record_ingestion_source_success",
    "record_ingestion_source_304",
    "record_ingestion_source_error",
    "sweep_expired_job_listings",
    "select_stale_paginated_urls",
    "apply_head_check_results_batch",
    "ingestion_sources",
):
    if required_sql not in sql_texts:
        sys.exit(f"Missing required SQL reference '{required_sql}' in workflow")

# Regression: Himalayas expiry filter must use null/cast-safe CASE guard and partial pagination errors must record error
him_upsert_sql = nodes_by_name["Batch Upsert Himalayas"]["parameters"]["query"]
if "COALESCE(item->>'expiryDate', '')" not in him_upsert_sql or "CASE\n          WHEN COALESCE(item->>'expiryDate'" not in him_upsert_sql:
    sys.exit("Batch Upsert Himalayas must use null/cast-safe CASE WHEN COALESCE(item->>'expiryDate', '') guard")
for upsert_name in ("Batch Upsert Jobicy", "Batch Upsert Himalayas"):
    q = nodes_by_name[upsert_name]["parameters"]["query"]
    if "record_ingestion_source_error" not in q:
        sys.exit(f"{upsert_name} must record an error when partial cursor pagination fails")

# Regression: the 3-page Himalayas batch must not trust upstream routing alone;
# all_pages_ok and the page-2 items must both be guarded by page 2's own status.
him3 = {a["name"]: a["value"] for a in nodes_by_name["Prepare Himalayas 3-Page Batch"]["parameters"]["assignments"]["assignments"]}
page2_guard = "Number($('HTTP GET Himalayas Page 2').first().json.statusCode) === 200"
if page2_guard not in him3["all_pages_ok"]:
    sys.exit("Prepare Himalayas 3-Page Batch all_pages_ok must also require page 2 HTTP 200")
if page2_guard not in him3["items"]:
    sys.exit("Prepare Himalayas 3-Page Batch must only include page 2 jobs when page 2 returned HTTP 200")

print("Standalone 60m Public Job Feeds workflow JSON contract OK:", wf["id"], wf["name"])
PY

docker exec n8n node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
const wf = db.prepare("SELECT id, name, active, activeVersionId, settings FROM workflow_entity WHERE id = ?").get("PubFeeds60m00001");
if (!wf) { console.error("Standalone Public Job Feeds workflow not imported in n8n"); process.exit(1); }
if (wf.active !== 1 || !wf.activeVersionId) { console.error("Standalone Public Job Feeds workflow not published/active:", wf); process.exit(1); }
const s = JSON.parse(wf.settings || "{}");
if (s.saveDataSuccessExecution !== "none") { console.error("Unexpected live workflow settings:", s); process.exit(1); }
console.log("Live n8n Public Job Feeds workflow published & active:", { id: wf.id, name: wf.name, activeVersionId: wf.activeVersionId });
'
pass "Standalone 60m Public Job Feeds workflow contract & live published state verified"

echo "=== 4. Two consecutive live runs: multi-source ingestion, HTTP 304 cache hits, expiration sweep & bounded HEAD checks ==="
read_feed_counters() {
    docker exec jobs-db psql -At -F $'\t' -U jobs -d jobs -c "
SELECT
    COALESCE((SELECT total_runs FROM ingestion_sources WHERE source_key = 'jobicy'), 0),
    COALESCE((SELECT total_runs FROM ingestion_sources WHERE source_key = 'himalayas'), 0),
    COALESCE((SELECT total_runs FROM ingestion_sources WHERE source_key = 'arbeitnow'), 0),
    COALESCE((SELECT SUM(http_304_hits) FROM ingestion_sources WHERE source_key IN ('jobicy','himalayas','arbeitnow')), 0);
"
}

read_first_seen() {
    docker exec jobs-db psql -At -U jobs -d jobs -c "
SELECT source || ':' || source_id || '=' || first_seen::text
FROM job_listings
WHERE source IN ('jobicy', 'himalayas', 'arbeitnow')
ORDER BY source, source_id;
"
}

read -r j_runs_0 h_runs_0 a_runs_0 hits_304_0 <<<"$(read_feed_counters)"

docker exec -e N8N_RUNNERS_BROKER_PORT=5681 n8n n8n execute --id=PubFeeds60m00001 >/dev/null \
    || fail "Live Public Job Feeds workflow Run 1 failed"

# Capture first_seen snapshot after Run 1 (must remain immutable across Run 2)
post_r1_first_seen="$(read_first_seen)"

read -r j_runs_1 h_runs_1 a_runs_1 hits_304_1 <<<"$(read_feed_counters)"
(( j_runs_1 >= j_runs_0 + 1 && h_runs_1 >= h_runs_0 + 1 && a_runs_1 >= a_runs_0 + 1 )) \
    || fail "Run 1 did not record runs for all 3 feeds: ($j_runs_0,$h_runs_0,$a_runs_0) -> ($j_runs_1,$h_runs_1,$a_runs_1)"

# Count checked paginated rows before Run 2
checked_before_r2="$(docker exec jobs-db psql -At -U jobs -d jobs -c "
SELECT COUNT(*) FROM job_listings
WHERE source IN ('jobicy', 'arbeitnow') AND last_checked_at IS NOT NULL;
")"

# Run 2 immediately to verify conditional HTTP 304 short-circuit & bounded HTTP HEAD check (<= 15 newly checked)
docker exec -e N8N_RUNNERS_BROKER_PORT=5681 n8n n8n execute --id=PubFeeds60m00001 >/dev/null \
    || fail "Live Public Job Feeds workflow Run 2 failed"

read -r j_runs_2 h_runs_2 a_runs_2 hits_304_2 <<<"$(read_feed_counters)"
(( j_runs_2 >= j_runs_1 + 1 && h_runs_2 >= h_runs_1 + 1 && a_runs_2 >= a_runs_1 + 1 )) \
    || fail "Run 2 did not record runs for all 3 feeds"
(( hits_304_2 > hits_304_1 )) \
    || fail "Run 2 did not register any HTTP 304 Not Modified cache hits ($hits_304_1 -> $hits_304_2)"

checked_after_r2="$(docker exec jobs-db psql -At -U jobs -d jobs -c "
SELECT COUNT(*) FROM job_listings
WHERE source IN ('jobicy', 'arbeitnow') AND last_checked_at IS NOT NULL;
")"
delta_checked=$(( checked_after_r2 - checked_before_r2 ))
(( checked_after_r2 > 0 && delta_checked <= 15 )) \
    || fail "Unexpected HTTP HEAD checked count: before=$checked_before_r2, after=$checked_after_r2, delta=$delta_checked"

# Verify live DB contents through public analytical views under grafana_reader
docker exec jobs-db sh -c 'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs <<'\''SQL'\''
DO $$
DECLARE
    v_j_cnt INTEGER;
    v_h_cnt INTEGER;
    v_a_cnt INTEGER;
    v_h_exp INTEGER;
    v_expired_active INTEGER;
    v_bad_attr INTEGER;
    v_bad_url INTEGER;
    v_native_sen INTEGER;
BEGIN
    SELECT COUNT(*) INTO v_j_cnt FROM v_job_listings_enriched WHERE source = '\''jobicy'\'' AND removed IS FALSE;
    SELECT COUNT(*) INTO v_h_cnt FROM v_job_listings_enriched WHERE source = '\''himalayas'\'' AND removed IS FALSE;
    SELECT COUNT(*) INTO v_a_cnt FROM v_job_listings_enriched WHERE source = '\''arbeitnow'\'' AND removed IS FALSE;

    IF v_j_cnt = 0 OR v_h_cnt = 0 OR v_a_cnt = 0 THEN
        RAISE EXCEPTION '\''Expected active listings from all 3 public feeds, got jobicy=%, himalayas=%, arbeitnow=%'\'', v_j_cnt, v_h_cnt, v_a_cnt;
    END IF;

    SELECT COUNT(*) INTO v_h_exp FROM v_job_listings_enriched WHERE source = '\''himalayas'\'' AND expires_at IS NOT NULL;
    IF v_h_exp = 0 THEN
        RAISE EXCEPTION '\''Expected Himalayas listings with native expires_at populated'\'';
    END IF;

    SELECT COUNT(*) INTO v_expired_active
    FROM v_job_listings_enriched
    WHERE removed IS FALSE AND expires_at IS NOT NULL AND expires_at <= NOW();
    IF v_expired_active <> 0 THEN
        RAISE EXCEPTION '\''Found % active listings with expires_at <= NOW() after expiration sweep'\'', v_expired_active;
    END IF;

    SELECT COUNT(*) INTO v_native_sen
    FROM v_job_listings_enriched
    WHERE source IN ('\''jobicy'\'', '\''himalayas'\'') AND seniority_source = '\''api_native'\'';
    IF v_native_sen = 0 THEN
        RAISE EXCEPTION '\''Expected api_native seniority classifications from Jobicy/Himalayas'\'';
    END IF;

    SELECT COUNT(*) INTO v_bad_attr
    FROM v_job_listings_table
    WHERE source IN ('\''jobicy'\'', '\''himalayas'\'', '\''arbeitnow'\'')
      AND (source_attribution IS NULL OR BTRIM(source_attribution) = '\'''\'');
    IF v_bad_attr <> 0 THEN
        RAISE EXCEPTION '\''Found % public-feed rows missing source_attribution'\'', v_bad_attr;
    END IF;

    SELECT COUNT(*) INTO v_bad_url
    FROM v_job_listings_table
    WHERE source IN ('\''jobicy'\'', '\''himalayas'\'', '\''arbeitnow'\'')
      AND (url IS NULL OR url NOT LIKE '\''https://%'\'');
    IF v_bad_url <> 0 THEN
        RAISE EXCEPTION '\''Found % public-feed rows without https:// original URL'\'', v_bad_url;
    END IF;
END
$$;
SQL'

# Verify first_seen immutability across Run 1 -> Run 2
post_r2_first_seen="$(read_first_seen)"
missing="$(comm -23 <(printf '%s\n' "$post_r1_first_seen" | sort) <(printf '%s\n' "$post_r2_first_seen" | sort))"
[[ -z "$missing" ]] || fail "first_seen changed or rows disappeared across consecutive runs: $missing"

pass "Two consecutive live Public Job Feeds runs verified (304 hits: $hits_304_1 -> $hits_304_2, HEAD checked: $checked_before_r2 -> $checked_after_r2)"
echo "ALL PUBLIC JOB FEEDS VERIFICATION CHECKS PASSED."
