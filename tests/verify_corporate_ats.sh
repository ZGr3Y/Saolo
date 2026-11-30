#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

WF_ID="CorpATS30m00001"
LEGACY_WF_ID="GSaqA5IGpEqRNJGl"

echo "=== 1. SQL seam: ATS board snapshot ingest, board-scoped reconciliation & 304 tracking ==="
docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs <<'SQL'
BEGIN;

DO $$
DECLARE
    v_src RECORD;
    v_res RECORD;
    v_row RECORD;
    v_gh_body JSONB;
    v_lv_body JSONB;
    v_first_seen TIMESTAMPTZ;
    v_removed_at TIMESTAMPTZ;
    v_total_before BIGINT;
    v_total_after BIGINT;
    v_live_active_before BIGINT;
    v_live_active_after BIGINT;
    v_n INTEGER;
BEGIN
    -- 1a. Registry: the three corporate ATS boards are enabled with the right connectors.
    FOR v_src IN
        SELECT * FROM (VALUES
            ('greenhouse:gitlab', 'greenhouse', 'gitlab'),
            ('greenhouse:adyen',  'greenhouse', 'adyen'),
            ('lever:spotify',     'lever',      'spotify')
        ) AS t(k, c, b)
    LOOP
        SELECT COUNT(*) INTO v_n FROM ingestion_sources
        WHERE source_key = v_src.k AND connector = v_src.c AND board_token = v_src.b
          AND enabled IS TRUE AND poll_interval_minutes = 30;
        IF v_n <> 1 THEN
            RAISE EXCEPTION 'ATS board % is not an enabled 30m % source for board %', v_src.k, v_src.c, v_src.b;
        END IF;
    END LOOP;

    -- Test-only boards keep this seam independent of live data; real boards must stay untouched.
    INSERT INTO ingestion_sources (source_key, connector, board_token, display_name, attribution_text, endpoint_url, poll_interval_minutes, enabled)
    VALUES
        ('greenhouse:tdd-adyen', 'greenhouse', 'tddadyen',   'Greenhouse (Adyen)', 'Greenhouse — test', 'https://example.invalid/gh', 30, FALSE),
        ('lever:tdd-spotify',    'lever',      'tddspotify', 'Lever (Spotify)',    'Lever — test',      'https://example.invalid/lv', 30, FALSE);

    SELECT COUNT(*) INTO v_total_before FROM job_listings;
    SELECT COUNT(*) INTO v_live_active_before
    FROM job_listings WHERE source IN ('greenhouse', 'lever') AND source_board IN ('gitlab', 'adyen', 'spotify') AND removed IS FALSE;

    -- A foreign row on another Greenhouse board must never be touched by Adyen reconciliation.
    INSERT INTO job_listings (source, source_board, source_id, title, company, url)
    VALUES ('greenhouse', 'otherboard', 'tdd-ats-foreign', 'Eng', 'OtherCo', 'https://example.invalid/foreign');

    -- 1b. Greenhouse snapshot (Adyen) normalisation.
    v_gh_body := jsonb_build_object('jobs', jsonb_build_array(
        jsonb_build_object(
            'id', 9000001,
            'title', 'Backend Engineer - Payments',
            'company_name', 'Adyen',
            'location', jsonb_build_object('name', 'Amsterdam'),
            'content', '&lt;p&gt;Build Java and Kotlin services.&lt;/p&gt;',
            'absolute_url', 'https://careers.adyen.com/vacancies/9000001',
            'updated_at', '2026-11-20T10:00:00-05:00',
            'first_published', '2026-11-01T09:00:00-05:00',
            'departments', jsonb_build_array(jsonb_build_object('name', 'Engineering')),
            'offices', jsonb_build_array(jsonb_build_object('name', 'Amsterdam'))
        ),
        jsonb_build_object(
            'id', 9000002,
            'title', 'Data Scientist',
            'company_name', 'Adyen',
            'location', jsonb_build_object('name', 'Madrid'),
            'content', '&lt;p&gt;Python and SQL.&lt;/p&gt;',
            'absolute_url', 'https://careers.adyen.com/vacancies/9000002',
            'updated_at', '2026-11-21T10:00:00Z',
            'first_published', '2026-11-02T09:00:00Z',
            'departments', jsonb_build_array(jsonb_build_object('name', 'Data')),
            'offices', jsonb_build_array()
        ),
        jsonb_build_object(
            'id', 9000003,
            'title', 'Site Reliability Engineer',
            'company_name', 'Adyen',
            'location', jsonb_build_object('name', 'Singapore'),
            'content', '&lt;p&gt;Kubernetes.&lt;/p&gt;',
            'absolute_url', 'https://careers.adyen.com/vacancies/9000003',
            'updated_at', '2026-11-22T10:00:00Z',
            'first_published', '2026-11-03T09:00:00Z',
            'departments', jsonb_build_array(),
            'offices', jsonb_build_array()
        )
    ));

    SELECT * INTO v_res FROM ingest_ats_board_snapshot('greenhouse:tdd-adyen', v_gh_body, 'W/"etag-adyen-1"', '');
    IF v_res.processed_count <> 3 OR v_res.inserted_count <> 3 OR v_res.removed_count <> 0 THEN
        RAISE EXCEPTION 'Adyen first ingest counts mismatch: %', v_res;
    END IF;

    SELECT * INTO v_row FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000001';
    IF v_row.source_board <> 'tddadyen'
       OR v_row.company <> 'Adyen'
       OR v_row.title <> 'Backend Engineer - Payments'
       OR v_row.location <> 'Amsterdam'
       OR v_row.url <> 'https://careers.adyen.com/vacancies/9000001'
       OR v_row.department IS DISTINCT FROM 'Engineering'
       OR v_row.published_at <> '2026-11-01T14:00:00Z'::timestamptz
       OR v_row.source_updated_at <> '2026-11-20T15:00:00Z'::timestamptz
       OR v_row.removed IS NOT FALSE THEN
        RAISE EXCEPTION 'Adyen Greenhouse normalisation mismatch: %', v_row;
    END IF;
    SELECT * INTO v_row FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000003';
    IF v_row.department IS NOT NULL THEN
        RAISE EXCEPTION 'Empty Greenhouse departments must map to NULL department, got %', v_row.department;
    END IF;

    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'greenhouse:tdd-adyen';
    IF v_src.etag IS DISTINCT FROM 'W/"etag-adyen-1"' OR v_src.last_status <> 'ok' OR v_src.last_count <> 3 THEN
        RAISE EXCEPTION 'Adyen source state not recorded after ingest: %', v_src;
    END IF;

    -- 1c. Lever snapshot (Spotify) normalisation.
    v_lv_body := jsonb_build_array(
        jsonb_build_object(
            'id', 'aaaaaaaa-0000-4000-8000-000000000001',
            'text', 'Senior Backend Engineer',
            'categories', jsonb_build_object('department', 'Technology', 'team', 'Platform', 'location', 'Stockholm', 'commitment', 'Permanent'),
            'createdAt', 1764000000000,
            'description', '<div>HTML description</div>',
            'descriptionPlain', 'Plain Go and Scala description',
            'hostedUrl', 'https://jobs.lever.co/spotify/aaaaaaaa-0000-4000-8000-000000000001',
            'workplaceType', 'remote',
            'country', 'SE'
        ),
        jsonb_build_object(
            'id', 'aaaaaaaa-0000-4000-8000-000000000002',
            'text', 'Product Designer',
            'categories', jsonb_build_object('team', 'Design', 'location', 'London'),
            'createdAt', 1764100000000,
            'description', '<div>Figma based design work</div>',
            'descriptionPlain', '',
            'lists', jsonb_build_array(jsonb_build_object('text', 'Who You Are', 'content', '<li>Experience with Kubernetes</li>')),
            'additionalPlain', 'Generous parental leave',
            'hostedUrl', 'https://jobs.lever.co/spotify/aaaaaaaa-0000-4000-8000-000000000002',
            'workplaceType', 'hybrid'
        ),
        jsonb_build_object(
            'id', 'aaaaaaaa-0000-4000-8000-000000000003',
            'text', 'Office Coordinator',
            'categories', jsonb_build_object('department', 'Operations', 'location', 'New York'),
            'createdAt', 1764200000000,
            'descriptionPlain', 'Run the office',
            'hostedUrl', 'https://jobs.lever.co/spotify/aaaaaaaa-0000-4000-8000-000000000003',
            'workplaceType', 'onsite'
        )
    );

    SELECT * INTO v_res FROM ingest_ats_board_snapshot('lever:tdd-spotify', v_lv_body, 'W/"etag-spotify-1"', NULL);
    IF v_res.processed_count <> 3 OR v_res.inserted_count <> 3 THEN
        RAISE EXCEPTION 'Spotify first ingest counts mismatch: %', v_res;
    END IF;

    SELECT * INTO v_row FROM job_listings WHERE source = 'lever' AND source_id = 'aaaaaaaa-0000-4000-8000-000000000001';
    IF v_row.source_board <> 'tddspotify'
       OR v_row.company <> 'Spotify'
       OR v_row.title <> 'Senior Backend Engineer'
       OR v_row.location <> 'Stockholm'
       OR v_row.url <> 'https://jobs.lever.co/spotify/aaaaaaaa-0000-4000-8000-000000000001'
       OR v_row.description <> 'Plain Go and Scala description'
       OR v_row.department IS DISTINCT FROM 'Technology'
       OR v_row.work_mode <> 'Remote'
       OR v_row.published_at <> to_timestamp(1764000000) THEN
        RAISE EXCEPTION 'Spotify Lever normalisation mismatch: %', v_row;
    END IF;

    SELECT * INTO v_row FROM job_listings WHERE source = 'lever' AND source_id = 'aaaaaaaa-0000-4000-8000-000000000002';
    IF v_row.description NOT LIKE '<div>Figma based design work</div>%Who You Are%<li>Experience with Kubernetes</li>%Generous parental leave'
       OR v_row.department IS DISTINCT FROM 'Design'
       OR v_row.work_mode <> 'Hybrid' THEN
        RAISE EXCEPTION 'Lever description fallback+lists+additional / team department / hybrid mismatch: %', v_row;
    END IF;

    SELECT * INTO v_row FROM job_listings WHERE source = 'lever' AND source_id = 'aaaaaaaa-0000-4000-8000-000000000003';
    IF v_row.work_mode <> 'Onsite' THEN
        RAISE EXCEPTION 'Lever onsite workplaceType must map to Onsite, got %', v_row.work_mode;
    END IF;

    -- 1d. Identical re-ingest is a no-op that preserves first_seen.
    SELECT first_seen INTO v_first_seen FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000001';
    SELECT * INTO v_res FROM ingest_ats_board_snapshot('greenhouse:tdd-adyen', v_gh_body, 'W/"etag-adyen-1"', '');
    IF v_res.processed_count <> 3 OR v_res.inserted_count <> 0 OR v_res.updated_count <> 0
       OR v_res.skipped_count <> 3 OR v_res.removed_count <> 0 THEN
        RAISE EXCEPTION 'Identical Adyen re-ingest must skip all rows: %', v_res;
    END IF;
    IF (SELECT first_seen FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000001') <> v_first_seen THEN
        RAISE EXCEPTION 'first_seen changed on re-ingest';
    END IF;

    -- 1e. Smaller snapshot marks only this board's missing ids removed, never deletes.
    SELECT * INTO v_res FROM ingest_ats_board_snapshot(
        'greenhouse:tdd-adyen',
        jsonb_build_object('jobs', jsonb_build_array(v_gh_body->'jobs'->0)),
        'W/"etag-adyen-2"',
        ''
    );
    IF v_res.processed_count <> 1 OR v_res.removed_count <> 2 THEN
        RAISE EXCEPTION 'Adyen shrinking snapshot should remove 2 listings: %', v_res;
    END IF;

    SELECT * INTO v_row FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000002';
    IF v_row.removed IS NOT TRUE OR v_row.removed_at IS NULL OR v_row.title <> 'Data Scientist' THEN
        RAISE EXCEPTION 'Missing Adyen listing not soft-removed cleanly: %', v_row;
    END IF;
    v_removed_at := v_row.removed_at;

    IF (SELECT removed FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000001') IS NOT FALSE THEN
        RAISE EXCEPTION 'Listing still present in snapshot was wrongly removed';
    END IF;
    IF (SELECT removed FROM job_listings WHERE source = 'greenhouse' AND source_board = 'otherboard' AND source_id = 'tdd-ats-foreign') IS NOT FALSE THEN
        RAISE EXCEPTION 'Reconciliation leaked to another Greenhouse board';
    END IF;
    SELECT COUNT(*) INTO v_live_active_after
    FROM job_listings WHERE source IN ('greenhouse', 'lever') AND source_board IN ('gitlab', 'adyen', 'spotify') AND removed IS FALSE;
    IF v_live_active_after <> v_live_active_before THEN
        RAISE EXCEPTION 'Test-board reconciliation touched live GitLab/Adyen/Spotify rows: % -> %', v_live_active_before, v_live_active_after;
    END IF;
    IF (SELECT COUNT(*) FROM job_listings WHERE source = 'lever' AND source_board = 'tddspotify' AND removed IS FALSE
          AND source_id LIKE 'aaaaaaaa-%') <> 3 THEN
        RAISE EXCEPTION 'Adyen reconciliation touched Lever/Spotify rows';
    END IF;

    SELECT COUNT(*) INTO v_total_after FROM job_listings;
    IF v_total_after <> v_total_before + 1 + 3 + 3 THEN
        RAISE EXCEPTION 'Rows must never be deleted: before=% after=%', v_total_before, v_total_after;
    END IF;

    -- 1f. Re-running the shrunken snapshot preserves removed_at (no re-removal churn).
    SELECT * INTO v_res FROM ingest_ats_board_snapshot(
        'greenhouse:tdd-adyen',
        jsonb_build_object('jobs', jsonb_build_array(v_gh_body->'jobs'->0)),
        'W/"etag-adyen-2"',
        ''
    );
    IF v_res.removed_count <> 0 THEN
        RAISE EXCEPTION 'Already-removed listings must not be counted again: %', v_res;
    END IF;
    IF (SELECT removed_at FROM job_listings WHERE source = 'greenhouse' AND source_id = '9000002') <> v_removed_at THEN
        RAISE EXCEPTION 'removed_at was overwritten on rerun';
    END IF;

    -- 1g. Defensive reconcile: empty / null / non-array active ids never mass-remove.
    IF reconcile_board_snapshot('lever', 'tddspotify', '[]'::jsonb) <> 0
       OR reconcile_board_snapshot('lever', 'tddspotify', NULL) <> 0
       OR reconcile_board_snapshot('lever', 'tddspotify', '{}'::jsonb) <> 0 THEN
        RAISE EXCEPTION 'reconcile_board_snapshot must be a no-op for empty/null/non-array ids';
    END IF;
    IF (SELECT COUNT(*) FROM job_listings WHERE source = 'lever' AND source_board = 'tddspotify' AND removed IS FALSE
          AND source_id LIKE 'aaaaaaaa-%') <> 3 THEN
        RAISE EXCEPTION 'Empty reconcile removed Spotify listings';
    END IF;

    -- An empty upstream snapshot must not wipe a board either.
    SELECT * INTO v_res FROM ingest_ats_board_snapshot('lever:tdd-spotify', '[]'::jsonb, NULL, NULL);
    IF v_res.removed_count <> 0 THEN
        RAISE EXCEPTION 'Empty Lever snapshot must not mass-remove: %', v_res;
    END IF;

    -- 1h. Unknown source key is rejected.
    BEGIN
        PERFORM ingest_ats_board_snapshot('greenhouse:does-not-exist', v_gh_body, NULL, NULL);
        RAISE EXCEPTION 'unknown key accepted';
    EXCEPTION WHEN OTHERS THEN
        IF SQLERRM = 'unknown key accepted' THEN
            RAISE EXCEPTION 'ingest_ats_board_snapshot must reject unknown source keys';
        END IF;
    END;

    -- 1i. 304 path increments http_304_hits and keeps etag.
    UPDATE ingestion_sources SET http_304_hits = 0, total_runs = 5 WHERE source_key = 'lever:spotify';
    PERFORM record_ingestion_source_304('lever:spotify', 'W/"etag-spotify-1"', '');
    SELECT * INTO v_src FROM ingestion_sources WHERE source_key = 'lever:spotify';
    IF v_src.http_304_hits <> 1 OR v_src.total_runs <> 6 OR v_src.last_status <> 'not_modified'
       OR v_src.last_run_at IS NULL OR v_src.etag IS DISTINCT FROM 'W/"etag-spotify-1"' THEN
        RAISE EXCEPTION '304 tracking mismatch: %', v_src;
    END IF;
END
$$;

ROLLBACK;
SQL
pass "SQL seam (ATS snapshot normalisation, idempotent upsert, board-scoped soft removal, 304 tracking) verified"

echo "=== 2. Static workflow contract: standalone 30m Corporate ATS Snapshots, legacy retired ==="
python3 - <<'PY'
import json, pathlib, sys

wf_path = pathlib.Path("n8n/workflows/corporate-ats-snapshots.json")
if not wf_path.exists():
    sys.exit(f"Missing standalone workflow file: {wf_path}")
wf = json.loads(wf_path.read_text(encoding="utf-8"))
if wf.get("id") != "CorpATS30m00001" or wf.get("active") is not True:
    sys.exit(f"Unexpected workflow id/active: {wf.get('id')} {wf.get('active')}")

nodes = wf.get("nodes", [])
if any(n["type"] == "n8n-nodes-base.code" for n in nodes):
    sys.exit("Workflow should use native n8n nodes without Code nodes")

sched = next((n for n in nodes if n["type"] == "n8n-nodes-base.scheduleTrigger"), None)
if not sched:
    sys.exit("Missing scheduleTrigger node")
intervals = sched["parameters"].get("rule", {}).get("interval", [])
if not any(i.get("field") == "minutes" and i.get("minutesInterval") == 30 for i in intervals):
    sys.exit(f"Expected 30m schedule trigger, got: {intervals}")

settings = wf.get("settings", {})
if (
    settings.get("saveDataSuccessExecution") != "none"
    or settings.get("saveDataErrorExecution") != "all"
    or settings.get("saveManualExecutions") is not True
):
    sys.exit(f"Unexpected workflow settings: {settings}")

pg_queries = [n["parameters"].get("query", "") for n in nodes if n["type"] == "n8n-nodes-base.postgres"]
sql_texts = "\n".join(pg_queries)

# Boards must be read dynamically from the registry, never hard-coded.
registry_q = next((q for q in pg_queries if "FROM ingestion_sources" in q), "")
for token in ("greenhouse", "lever", "enabled", "endpoint_url", "etag", "last_modified"):
    if token not in registry_q:
        sys.exit(f"Registry query must select enabled greenhouse/lever boards dynamically (missing {token!r}): {registry_q}")
raw = json.dumps(wf)
for hardcoded in ("boards-api.greenhouse.io", "api.lever.co"):
    if hardcoded in raw:
        sys.exit(f"Board endpoint {hardcoded} must come from ingestion_sources, not be hard-coded")

for required_sql in ("ingest_ats_board_snapshot", "record_ingestion_source_304", "record_ingestion_source_error"):
    if required_sql not in sql_texts:
        sys.exit(f"Missing required SQL reference '{required_sql}' in workflow")

http_nodes = [n for n in nodes if n["type"] == "n8n-nodes-base.httpRequest"]
if len(http_nodes) != 1:
    sys.exit(f"Expected a single data-driven HTTP node, found {len(http_nodes)}")
h = http_nodes[0]
params = h["parameters"]
blob = json.dumps(params)
for header in ("User-Agent", "Accept", "If-None-Match", "If-Modified-Since"):
    if header not in blob:
        sys.exit(f"HTTP node missing {header} header")
if "tap-jobmarketanalytics-demo/" not in blob.lower():
    sys.exit("HTTP node missing project User-Agent")
if "$json.endpoint_url" not in params.get("url", ""):
    sys.exit(f"HTTP node URL must come from endpoint_url: {params.get('url')}")
timeout = params.get("options", {}).get("timeout", 0)
if not (1000 <= timeout <= 60000):
    sys.exit(f"HTTP node missing bounded timeout: {timeout}")
resp = params.get("options", {}).get("response", {}).get("response", {})
if resp.get("fullResponse") is not True or resp.get("neverError") is not True:
    sys.exit(f"HTTP node must use fullResponse+neverError to observe 304: {resp}")
if h.get("retryOnFail") is not True or h.get("maxTries", 0) < 2 or h.get("onError") != "continueErrorOutput":
    sys.exit("HTTP node must retry transient failures and isolate errors via continueErrorOutput")

# Per-board isolation: every postgres node handles each item on its own.
for n in nodes:
    if n["type"] == "n8n-nodes-base.postgres" and "FROM ingestion_sources" not in n["parameters"].get("query", ""):
        if n["parameters"].get("options", {}).get("queryBatching") != "independently":
            sys.exit(f"Postgres node '{n['name']}' must use queryBatching=independently for per-board isolation")

legacy = json.loads(pathlib.Path("n8n/workflows/job-market-ingestion.json").read_text(encoding="utf-8"))
if legacy.get("active") is not False:
    sys.exit("Legacy monolithic job-market-ingestion workflow must be retired (active=false)")

print("Corporate ATS workflow JSON contract OK:", wf["id"], wf["name"])
PY

docker exec n8n node -e '
const { DatabaseSync } = require("node:sqlite");
const db = new DatabaseSync("/home/node/.n8n/database.sqlite", { readOnly: true });
const get = db.prepare("SELECT id, name, active, activeVersionId FROM workflow_entity WHERE id = ?");
const wf = get.get("'"$WF_ID"'");
if (!wf) { console.error("Corporate ATS workflow not imported in n8n"); process.exit(1); }
if (wf.active !== 1 || !wf.activeVersionId) { console.error("Corporate ATS workflow not published/active:", wf); process.exit(1); }
const legacy = get.get("'"$LEGACY_WF_ID"'");
if (legacy && legacy.active !== 0) { console.error("Legacy monolithic workflow still active:", legacy); process.exit(1); }
console.log("Live n8n Corporate ATS workflow published & active; legacy retired:", { id: wf.id, activeVersionId: wf.activeVersionId });
'
pass "Standalone 30m Corporate ATS workflow contract & live published state verified"

echo "=== 3. Two consecutive live runs: ATS snapshots ingested, then HTTP 304 on every board ==="
read_ats_counters() {
    docker exec jobs-db psql -At -F $'\t' -U jobs -d jobs -c "
SELECT
    COALESCE((SELECT total_runs FROM ingestion_sources WHERE source_key = 'greenhouse:gitlab'), 0),
    COALESCE((SELECT total_runs FROM ingestion_sources WHERE source_key = 'greenhouse:adyen'), 0),
    COALESCE((SELECT total_runs FROM ingestion_sources WHERE source_key = 'lever:spotify'), 0),
    COALESCE((SELECT http_304_hits FROM ingestion_sources WHERE source_key = 'greenhouse:gitlab'), 0),
    COALESCE((SELECT http_304_hits FROM ingestion_sources WHERE source_key = 'greenhouse:adyen'), 0),
    COALESCE((SELECT http_304_hits FROM ingestion_sources WHERE source_key = 'lever:spotify'), 0);
"
}

read_first_seen() {
    docker exec jobs-db psql -At -U jobs -d jobs -c "
SELECT source || ':' || source_id || '=' || first_seen::text
FROM job_listings
WHERE source IN ('greenhouse', 'lever')
ORDER BY source, source_id;
"
}

read -r g0 a0 s0 gh0 ah0 sh0 <<<"$(read_ats_counters)"

docker exec -e N8N_RUNNERS_BROKER_PORT=5681 n8n n8n execute --id="$WF_ID" >/dev/null \
    || fail "Live Corporate ATS workflow Run 1 failed"
post_r1_first_seen="$(read_first_seen)"
read -r g1 a1 s1 gh1 ah1 sh1 <<<"$(read_ats_counters)"
(( g1 >= g0 + 1 && a1 >= a0 + 1 && s1 >= s0 + 1 )) \
    || fail "Run 1 did not record runs for all 3 boards: ($g0,$a0,$s0) -> ($g1,$a1,$s1)"

docker exec -e N8N_RUNNERS_BROKER_PORT=5681 n8n n8n execute --id="$WF_ID" >/dev/null \
    || fail "Live Corporate ATS workflow Run 2 failed"
read -r g2 a2 s2 gh2 ah2 sh2 <<<"$(read_ats_counters)"
(( g2 >= g1 + 1 && a2 >= a1 + 1 && s2 >= s1 + 1 )) \
    || fail "Run 2 did not record runs for all 3 boards"
(( gh2 > gh1 && ah2 > ah1 && sh2 > sh1 )) \
    || fail "Run 2 did not hit HTTP 304 on every board: gitlab $gh1->$gh2, adyen $ah1->$ah2, spotify $sh1->$sh2"

post_r2_first_seen="$(read_first_seen)"
missing="$(comm -23 <(printf '%s\n' "$post_r1_first_seen" | sort) <(printf '%s\n' "$post_r2_first_seen" | sort))"
[[ -z "$missing" ]] || fail "first_seen changed or rows disappeared across consecutive runs: $missing"

pass "Two consecutive live runs verified (304 hits gitlab $gh1->$gh2, adyen $ah1->$ah2, spotify $sh1->$sh2)"

echo "=== 4. Grafana seam: company / source / technology panels include GitLab, Adyen & Spotify ==="
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)
panels = {p["id"]: p for p in dash.get("panels", [])}

def substitute(raw_sql, companies="'GitLab','Adyen','Spotify'"):
    s = raw_sql
    s = s.replace("${source:sqlstring}", "'greenhouse','jobstream','jobicy','himalayas','arbeitnow','lever'")
    s = s.replace("${company:sqlstring}", companies)
    s = s.replace("${seniority:sqlstring}", "'Senior','Junior / Entry','Mid / Intermediate','Not specified'")
    s = s.replace("${seniority_source:sqlstring}", "'api_native','title_rule','years_regex','unclassified'")
    s = s.replace("${work_mode:sqlstring}", "'Remote','Hybrid','Onsite','Not specified'")
    s = s.replace("${role_domain:sqlstring}", "'IT','Non-IT'")
    s = s.replace("${salary_band:sqlstring}", "'Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+'")
    s = s.replace("${search:sqlstring}", "''")
    s = s.replace("${status:sqlstring}", "'active'")
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", r"\1 >= NOW() - INTERVAL '3650 days'", s)
    return s

def run(sql):
    proc = subprocess.run(
        ["docker", "exec", "-i", "jobs-db", "sh", "-c",
         'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -At -F "|" -v ON_ERROR_STOP=1 -U grafana_reader -d jobs'],
        input=sql, text=True, capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"Query failed under grafana_reader: {proc.stderr}\n{sql}")
    return proc.stdout

# Company panel (10): all three corporate boards visible.
companies = run(
    "SELECT DISTINCT company FROM v_job_listings_enriched WHERE removed IS FALSE "
    "AND company IN ('GitLab','Adyen','Spotify');\n"
).split()
for c in ("GitLab", "Adyen", "Spotify"):
    if c not in companies:
        sys.exit(f"Company {c} missing from active listings under grafana_reader: {companies}")

company_rows = run(substitute(panels[10]["targets"][0]["rawSql"]))
if "Adyen" not in company_rows or "Spotify" not in company_rows or "GitLab" not in company_rows:
    sys.exit(f"Company panel (10) filtered to the 3 boards must show all of them:\n{company_rows}")

source_rows = run(substitute(panels[5]["targets"][0]["rawSql"]))
if "greenhouse" not in source_rows.lower() or "lever" not in source_rows.lower():
    sys.exit(f"Source panel (5) must show greenhouse and lever:\n{source_rows}")

for c in ("GitLab", "Adyen", "Spotify"):
    tech_rows = run(substitute(panels[12]["targets"][0]["rawSql"], f"'{c}'"))
    if not tech_rows.strip():
        sys.exit(f"Technology panel (12) returned no rows for {c}")

dups = run(
    "SELECT COUNT(*) FROM (SELECT source, source_id FROM v_job_listings_enriched "
    "GROUP BY 1, 2 HAVING COUNT(*) > 1) d;\n"
).strip()
if dups != "0":
    sys.exit(f"Found {dups} duplicate (source, source_id) keys in v_job_listings_enriched")

print("Company/source/technology panels show GitLab, Adyen & Spotify with zero duplicate keys.")
PY
pass "Grafana panels include GitLab, Adyen & Spotify under grafana_reader with zero duplicate keys"

echo "ALL CORPORATE ATS VERIFICATION CHECKS PASSED."
