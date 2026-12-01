#!/usr/bin/env bash
# Ticket #12: English daily digest generator, single-call configurable LLM with
# verified fallback, report store, privacy, idempotency, and fact-drift guards.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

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

psql_reader() {
    docker exec -i jobs-db sh -c \
        'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -At -F "|" -U grafana_reader -d jobs'
}

MOCK_PID=""
TMP_DIR=""

cleanup_db() {
    docker exec -i -e PGOPTIONS="-c client_min_messages=warning" jobs-db \
        psql -v ON_ERROR_STOP=1 -q -U jobs -d jobs <<'SQL' >/dev/null 2>&1 || true
DELETE FROM daily_junior_it_digests
WHERE report_date BETWEEN DATE '2024-08-10' AND DATE '2024-08-19';
DELETE FROM ingestion_source_daily_status
WHERE source_key LIKE 'tdd12:%'
   OR report_date BETWEEN DATE '2024-08-10' AND DATE '2024-08-19';
DELETE FROM ingestion_sources
WHERE source_key LIKE 'tdd12:%';
DELETE FROM job_listings
WHERE source LIKE 'tdd_12%';
SQL
}

cleanup() {
    local rc=$?
    if [[ -n "$MOCK_PID" ]]; then
        kill "$MOCK_PID" 2>/dev/null || true
        wait "$MOCK_PID" 2>/dev/null || true
    fi
    cleanup_db
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
    exit "$rc"
}
trap cleanup EXIT

echo "=== 0. Apply idempotent schema ==="
psql_owner < postgres/init/02-schema.sql >/dev/null
pass "02-schema.sql applied idempotently"

echo "=== 1. SQL seam (BEGIN ... ROLLBACK): store, views, SECURITY INVOKER, template, verifier, claim APIs ==="
psql_owner <<'SQL'
BEGIN;

DO $$
DECLARE
    v_bad_funcs TEXT;
    v_failed BOOLEAN;
    v_check RECORD;
    v_prep RECORD;
    v_prep2 RECORD;
    v_fin RECORD;
    v_deliv RECORD;
    v_summary JSONB;
    v_rendered TEXT;
    v_today DATE := (NOW() AT TIME ZONE 'Europe/Rome')::date;
BEGIN
    -- 1a. Verify SECURITY INVOKER + search_path on all Ticket #12 functions
    SELECT string_agg(proname, ', ')
    INTO v_bad_funcs
    FROM pg_proc
    WHERE pronamespace = 'public'::regnamespace
      AND proname IN (
          'escape_regex_literal',
          'render_daily_junior_it_digest_template',
          'verify_daily_junior_it_digest_text',
          'prepare_daily_junior_it_digest',
          'finalize_daily_junior_it_digest',
          'mark_daily_digest_delivered',
          'mark_daily_digest_delivery_failed'
      )
      AND (
          prosecdef IS TRUE
          OR proconfig IS NULL
          OR NOT ('search_path=public, pg_temp' = ANY(proconfig))
      );
    IF v_bad_funcs IS NOT NULL THEN
        RAISE EXCEPTION 'Ticket #12 functions failed SECURITY INVOKER / search_path check: %', v_bad_funcs;
    END IF;

    -- 1b. Verify v_daily_junior_it_digests has security_invoker=true
    IF NOT EXISTS (
        SELECT 1 FROM pg_class
        WHERE relnamespace = 'public'::regnamespace
          AND relkind = 'v'
          AND relname = 'v_daily_junior_it_digests'
          AND reloptions IS NOT NULL
          AND 'security_invoker=true' = ANY(reloptions)
    ) THEN
        RAISE EXCEPTION 'v_daily_junior_it_digests missing security_invoker=true';
    END IF;

    -- 1c. Verify CHECK constraints on daily_junior_it_digests
    v_failed := FALSE;
    BEGIN
        INSERT INTO daily_junior_it_digests (
            report_date, cohort_size, listings_with_tech, coverage_status,
            cohort_summary, message_text, generation_mode, delivery_status, delivered_at
        ) VALUES (
            DATE '2024-08-18', 1, 0, 'complete',
            '{}'::jsonb, 'bad', 'llm', 'delivered', NULL
        );
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'chk_daily_digest_delivery_consistency allowed delivered with NULL delivered_at';
    END IF;

    v_failed := FALSE;
    BEGIN
        INSERT INTO daily_junior_it_digests (
            report_date, cohort_size, listings_with_tech, coverage_status,
            cohort_summary, message_text, generation_mode, delivery_status, delivered_at
        ) VALUES (
            DATE '2024-08-18', 1, 0, 'complete',
            '{}'::jsonb, 'bad', 'llm', 'pending', NOW()
        );
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'chk_daily_digest_delivery_consistency allowed pending with non-NULL delivered_at';
    END IF;

    v_failed := FALSE;
    BEGIN
        INSERT INTO daily_junior_it_digests (
            report_date, cohort_size, listings_with_tech, coverage_status,
            cohort_summary, message_text, generation_mode, llm_call_count
        ) VALUES (
            DATE '2024-08-18', 1, 0, 'complete',
            '{}'::jsonb, 'bad', 'llm', 2
        );
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'llm_call_count=2 was not rejected';
    END IF;

    -- 1d. Template + verifier positive scenarios
    -- Empty cohort (complete)
    v_summary := jsonb_build_object(
        'report_date', '2024-08-18',
        'timezone', 'Europe/Rome',
        'cohort_size', 0,
        'listings_with_tech', 0,
        'listings_without_tech', 0,
        'sources_enabled', 7,
        'sources_covered', 7,
        'coverage_status', 'complete',
        'incomplete_sources', '[]'::jsonb,
        'ranked_technologies', '[]'::jsonb
    );
    v_rendered := render_daily_junior_it_digest_template(v_summary);
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(v_rendered, v_summary);
    IF NOT v_check.is_valid THEN
        RAISE EXCEPTION 'Empty complete template rejected (%): %', v_check.rejection_reason, v_rendered;
    END IF;

    -- Cohort > 0 with zero recognized technologies (incomplete coverage)
    v_summary := jsonb_build_object(
        'report_date', '2024-08-18',
        'timezone', 'Europe/Rome',
        'cohort_size', 3,
        'listings_with_tech', 0,
        'listings_without_tech', 3,
        'sources_enabled', 7,
        'sources_covered', 5,
        'coverage_status', 'incomplete',
        'incomplete_sources', '["jobicy", "lever:spotify"]'::jsonb,
        'ranked_technologies', '[]'::jsonb
    );
    v_rendered := render_daily_junior_it_digest_template(v_summary);
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(v_rendered, v_summary);
    IF NOT v_check.is_valid THEN
        RAISE EXCEPTION 'Zero-tech incomplete template rejected (%): %', v_check.rejection_reason, v_rendered;
    END IF;

    -- Cohort = 1 must never mention majority
    v_summary := jsonb_build_object(
        'report_date', '2024-08-18',
        'timezone', 'Europe/Rome',
        'cohort_size', 1,
        'listings_with_tech', 1,
        'listings_without_tech', 0,
        'sources_enabled', 7,
        'sources_covered', 7,
        'coverage_status', 'complete',
        'incomplete_sources', '[]'::jsonb,
        'ranked_technologies', '[{"tech_name":"Python","mention_count":1,"cohort_size":1,"is_majority":true,"tech_rank":1}]'::jsonb
    );
    v_rendered := render_daily_junior_it_digest_template(v_summary);
    IF v_rendered ~* 'majority' THEN
        RAISE EXCEPTION 'Cohort=1 template must not say majority: %', v_rendered;
    END IF;
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(v_rendered, v_summary);
    IF NOT v_check.is_valid THEN
        RAISE EXCEPTION 'Cohort=1 template rejected (%): %', v_check.rejection_reason, v_rendered;
    END IF;

    -- Top-5 technology shorter than an overlapping parent dictionary entry (PyTorch=7 chars vs AI / LLM=8 chars)
    v_summary := jsonb_build_object(
        'report_date', '2024-08-18',
        'timezone', 'Europe/Rome',
        'cohort_size', 4,
        'listings_with_tech', 3,
        'listings_without_tech', 1,
        'sources_enabled', 7,
        'sources_covered', 7,
        'coverage_status', 'complete',
        'incomplete_sources', '[]'::jsonb,
        'ranked_technologies', '[{"tech_name":"PyTorch","mention_count":3,"cohort_size":4,"is_majority":true,"tech_rank":1}]'::jsonb
    );
    v_rendered := render_daily_junior_it_digest_template(v_summary);
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(v_rendered, v_summary);
    IF NOT v_check.is_valid THEN
        RAISE EXCEPTION 'PyTorch vs AI / LLM template falsely rejected (%): %', v_check.rejection_reason, v_rendered;
    END IF;

    -- Parent/substring tech names + incomplete source names + generic lowercase prose words
    v_summary := jsonb_build_object(
        'report_date', '2024-08-18',
        'timezone', 'Europe/Rome',
        'cohort_size', 12,
        'listings_with_tech', 10,
        'listings_without_tech', 2,
        'sources_enabled', 7,
        'sources_covered', 5,
        'coverage_status', 'incomplete',
        'incomplete_sources', '["greenhouse:gitlab", "jobicy"]'::jsonb,
        'ranked_technologies', '[
            {"tech_name":"PostgreSQL","mention_count":7,"cohort_size":12,"is_majority":true,"tech_rank":1},
            {"tech_name":"JavaScript","mention_count":5,"cohort_size":12,"is_majority":false,"tech_rank":2},
            {"tech_name":"GitHub","mention_count":4,"cohort_size":12,"is_majority":false,"tech_rank":3},
            {"tech_name":"React Native","mention_count":3,"cohort_size":12,"is_majority":false,"tech_rank":4},
            {"tech_name":"Ruby on Rails","mention_count":2,"cohort_size":12,"is_majority":false,"tech_rank":5}
        ]'::jsonb
    );
    v_rendered := render_daily_junior_it_digest_template(v_summary);
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(v_rendered, v_summary);
    IF NOT v_check.is_valid THEN
        RAISE EXCEPTION 'Substring-parent template rejected (%): %', v_check.rejection_reason, v_rendered;
    END IF;

    -- Lowercase generic prose ("go", "react", "swift", "excel") must be ignored by case-sensitive dictionary rules
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(
        v_rendered || ' Candidates go through onboarding and react to swift excel changes.',
        v_summary
    );
    IF NOT v_check.is_valid THEN
        RAISE EXCEPTION 'Generic lowercase prose falsely rejected (%): %', v_check.rejection_reason, v_rendered;
    END IF;

    -- 1e. Verifier negative cases
    -- Wrong tech attached to majority when PostgreSQL=7/12 (majority) and JavaScript=5/12 (non-majority)
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(
        'Daily Junior IT Digest (2024-08-18, Europe/Rome): 12 junior IT listings collected. Most frequently mentioned technologies: PostgreSQL (7/12), JavaScript (5/12), GitHub (4/12), React Native (3/12), and Ruby on Rails (2/12). JavaScript appears in a majority of listings. Note: source coverage was incomplete (5/7 enabled sources: greenhouse:gitlab, jobicy).',
        v_summary
    );
    IF v_check.is_valid THEN
        RAISE EXCEPTION 'Verifier allowed majority claim attached to non-majority JavaScript';
    END IF;

    -- Code fence, URL, mandatory word, unlisted tech, false incomplete coverage on complete day
    FOR v_rendered IN
        SELECT unnest(ARRAY[
            'short',
            '```Daily Junior IT Digest (2024-08-18, Europe/Rome): 12 junior IT listings. Most frequently mentioned technologies: PostgreSQL (7/12), JavaScript (5/12), GitHub (4/12), React Native (3/12), and Ruby on Rails (2/12). Note: source coverage was incomplete (5/7 sources).```',
            'Daily Junior IT Digest (2024-08-18, Europe/Rome): 12 junior IT listings at https://example.com. Most frequently mentioned technologies: PostgreSQL (7/12), JavaScript (5/12), GitHub (4/12), React Native (3/12), and Ruby on Rails (2/12). Note: source coverage was incomplete (5/7 sources).',
            'Daily Junior IT Digest (2024-08-18, Europe/Rome): 12 junior IT listings. Most frequently mentioned technologies: PostgreSQL (7/12), JavaScript (5/12), GitHub (4/12), React Native (3/12), and Ruby on Rails (2/12). PostgreSQL is a required skill. Note: source coverage was incomplete (5/7 sources).',
            'Daily Junior IT Digest (2024-08-18, Europe/Rome): 12 junior IT listings. Most frequently mentioned technologies: PostgreSQL (7/12), JavaScript (5/12), GitHub (4/12), React Native (3/12), and Ruby on Rails (2/12). Rust was also seen. Note: source coverage was incomplete (5/7 sources).'
        ])
    LOOP
        SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(v_rendered, v_summary);
        IF v_check.is_valid THEN
            RAISE EXCEPTION 'Verifier failed to reject invalid candidate: %', v_rendered;
        END IF;
    END LOOP;

    -- False incomplete coverage claim on complete day
    SELECT * INTO v_check FROM verify_daily_junior_it_digest_text(
        'Daily Junior IT Digest (2024-08-18, Europe/Rome): 1 junior IT listing collected. Most frequently mentioned technologies: Python (1/1). Source coverage was incomplete.',
        jsonb_build_object(
            'report_date', '2024-08-18', 'timezone', 'Europe/Rome', 'cohort_size', 1,
            'listings_with_tech', 1, 'listings_without_tech', 0,
            'sources_enabled', 7, 'sources_covered', 7, 'coverage_status', 'complete',
            'incomplete_sources', '[]'::jsonb,
            'ranked_technologies', '[{"tech_name":"Python","mention_count":1,"cohort_size":1,"is_majority":true,"tech_rank":1}]'::jsonb
        )
    );
    IF v_check.is_valid THEN
        RAISE EXCEPTION 'Verifier failed to reject false incomplete coverage claim on complete day';
    END IF;

    -- 1f. prepare -> finalize -> immutability -> delivery state machine inside rolled-back tx
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_12_sql', 'j1', 'Junior Python Developer', 'TestCo', 'Remote',
        'Work with Python and SQL.', TIMESTAMPTZ '2024-08-18 12:00:00+02', FALSE
    );

    SELECT * INTO v_prep FROM prepare_daily_junior_it_digest(DATE '2024-08-18', TRUE, 'http://localhost:11434/v1', 'mock-model');
    IF v_prep.already_persisted OR NOT v_prep.should_call_llm OR v_prep.llm_call_count <> 1 THEN
        RAISE EXCEPTION 'Unexpected first prepare result: %', v_prep;
    END IF;

    -- Repeat prepare while in flight must NOT grant a second LLM call
    SELECT * INTO v_prep2 FROM prepare_daily_junior_it_digest(DATE '2024-08-18', TRUE, 'http://localhost:11434/v1', 'mock-model');
    IF NOT v_prep2.already_persisted OR v_prep2.should_call_llm OR v_prep2.llm_request_body IS NOT NULL THEN
        RAISE EXCEPTION 'Repeat prepare allowed second LLM call: %', v_prep2;
    END IF;

    v_rendered := render_daily_junior_it_digest_template(v_prep.cohort_summary);
    SELECT * INTO v_fin FROM finalize_daily_junior_it_digest(DATE '2024-08-18', v_rendered, NULL);
    IF v_fin.generation_mode <> 'llm' OR v_fin.fallback_reason IS NOT NULL OR NOT v_fin.is_valid THEN
        RAISE EXCEPTION 'Finalize valid text failed: %', v_fin;
    END IF;

    -- Duplicate finalize must NOT overwrite already-finalized llm report
    SELECT * INTO v_fin FROM finalize_daily_junior_it_digest(DATE '2024-08-18', NULL, 'late error');
    IF v_fin.generation_mode <> 'llm' OR v_fin.message_text <> v_rendered THEN
        RAISE EXCEPTION 'Duplicate finalize overwrote llm report: %', v_fin;
    END IF;

    -- Mark failed then delivered, then verify failed cannot revert delivered
    PERFORM mark_daily_digest_delivery_failed(DATE '2024-08-18', 'timeout');
    SELECT * INTO v_deliv FROM mark_daily_digest_delivered(DATE '2024-08-18', 'chat-1', 'msg-1');
    IF v_deliv.delivery_status <> 'delivered' OR v_deliv.delivered_at IS NULL OR v_deliv.delivery_attempts <> 2 THEN
        RAISE EXCEPTION 'mark_daily_digest_delivered mismatch: %', v_deliv;
    END IF;
    PERFORM mark_daily_digest_delivery_failed(DATE '2024-08-18', 'should_ignore');
    IF NOT EXISTS (
        SELECT 1 FROM v_daily_junior_it_digests
        WHERE report_date = DATE '2024-08-18' AND delivery_status = 'delivered' AND delivered_at IS NOT NULL
    ) THEN
        RAISE EXCEPTION 'mark_daily_digest_delivery_failed clobbered delivered digest';
    END IF;
END
$$;

ROLLBACK;
SQL

if ! psql_reader <<<"SELECT COUNT(*) FROM daily_junior_it_digests; SELECT COUNT(*) FROM v_daily_junior_it_digests;" >/dev/null; then
    fail "grafana_reader cannot SELECT from daily_junior_it_digests or v_daily_junior_it_digests"
fi
if docker exec jobs-db sh -c 'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -U grafana_reader -d jobs -c "DELETE FROM daily_junior_it_digests WHERE false;"' >/dev/null 2>&1; then
    fail "grafana_reader was unexpectedly allowed to DELETE from daily_junior_it_digests"
fi
pass "SQL seam (report store, views, SECURITY INVOKER, verifier, claim & delivery APIs) verified"

echo "=== 2. Start ephemeral local OpenAI mock HTTP server & seed synthetic test fixtures ==="
TMP_DIR="$(mktemp -d)"
MOCK_PORT_FILE="$TMP_DIR/mock.port"
MOCK_LOG_FILE="$TMP_DIR/mock_requests.jsonl"
MOCK_MODE_FILE="$TMP_DIR/mock.mode"
printf 'valid_normal' > "$MOCK_MODE_FILE"
: > "$MOCK_LOG_FILE"

python3 -u - "$MOCK_PORT_FILE" "$MOCK_LOG_FILE" "$MOCK_MODE_FILE" >"$TMP_DIR/mock.stdout" 2>"$TMP_DIR/mock.stderr" <<'PY' &
import http.server
import json
import socketserver
import sys
from pathlib import Path

port_file = Path(sys.argv[1])
log_file = Path(sys.argv[2])
mode_file = Path(sys.argv[3])


class ThreadingServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


class MockHandler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode("utf-8")
        body = json.loads(raw)
        record = {
            "method": "POST",
            "path": self.path,
            "headers": {k.lower(): v for k, v in self.headers.items()},
            "body": body,
        }
        with log_file.open("a", encoding="utf-8") as f:
            f.write(json.dumps(record, ensure_ascii=False) + "\n")

        mode = mode_file.read_text(encoding="utf-8").strip()
        if mode == "http_429":
            self.send_response(429)
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"rate limit"}}')
            return
        if mode == "http_500":
            self.send_response(500)
            self.end_headers()
            self.wfile.write(b'{"error":{"message":"internal error"}}')
            return
        if mode == "malformed_json":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(b"{not valid json")
            return

        summary = json.loads(body["messages"][1]["content"])
        rdate = summary["report_date"]
        tz = summary["timezone"]
        cs = summary["cohort_size"]
        lwt = summary["listings_with_tech"]
        techs = summary.get("ranked_technologies", [])
        cov_status = summary["coverage_status"]
        cov_done = summary["sources_covered"]
        cov_tot = summary["sources_enabled"]
        inc_srcs = summary.get("incomplete_sources", [])

        parts = [f"{t['tech_name']} ({t['mention_count']}/{cs})" for t in techs]
        tech_list = ", ".join(parts[:-1]) + f", and {parts[-1]}" if len(parts) > 2 else " and ".join(parts)
        maj_names = [t["tech_name"] for t in techs if t.get("is_majority") and cs >= 2]
        maj_sentence = f" {maj_names[0]} appears in a majority of listings." if maj_names else ""
        cov_sentence = (
            f" Note: source coverage was incomplete ({cov_done}/{cov_tot} enabled sources reported cleanly; missing or errored: {', '.join(inc_srcs)})."
            if cov_status == "incomplete"
            else ""
        )

        if mode == "drift_tech_count" and techs:
            bad = [f"{techs[0]['tech_name']} ({techs[0]['mention_count'] + 1}/{cs})"] + parts[1:]
            tech_list = ", ".join(bad[:-1]) + f", and {bad[-1]}" if len(bad) > 2 else " and ".join(bad)
        elif mode == "drift_cohort_size":
            cs = cs + 3
        elif mode == "drift_majority_tie" and techs:
            maj_sentence = f" {techs[0]['tech_name']} appears in a majority of listings."
        elif mode == "drift_mandatory":
            maj_sentence = f" {techs[0]['tech_name']} is a required skill and mandatory for applicants."
        elif mode == "drift_unlisted_tech":
            tech_list = f"{tech_list}, and Rust (1/{cs})"
        elif mode == "drift_missing_coverage":
            cov_sentence = ""

        noun = "listing" if cs == 1 else "listings"
        text = (
            f"Daily Junior IT Digest ({rdate}, {tz}): {cs} junior IT {noun} collected ({lwt} with recognized technologies). "
            f"Most frequently mentioned technologies: {tech_list}.{maj_sentence} "
            f"Counts reflect listing frequency only.{cov_sentence}"
        )

        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"choices": [{"message": {"content": text}}]}).encode("utf-8"))


server = ThreadingServer(("127.0.0.1", 0), MockHandler)
port_file.write_text(str(server.server_address[1]), encoding="utf-8")
server.serve_forever()
PY
MOCK_PID=$!

for _ in $(seq 1 50); do
    [[ -s "$MOCK_PORT_FILE" ]] && break
    sleep 0.1
done
[[ -s "$MOCK_PORT_FILE" ]] || fail "Mock HTTP server failed to start"
MOCK_PORT="$(cat "$MOCK_PORT_FILE")"

DEAD_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); p=s.getsockname()[1]; s.close(); print(p)')"

cleanup_db

# Seed fixtures across isolated synthetic dates 2024-08-10 .. 2024-08-19
psql_owner <<'SQL'
-- Helper: mark all enabled sources cleanly covered on complete test dates
INSERT INTO ingestion_source_daily_status (report_date, source_key, success_runs, error_runs, last_status, last_error)
SELECT d::date, s.source_key, 1, 0, 'ok', NULL
FROM unnest(ARRAY[
    DATE '2024-08-10',
    DATE '2024-08-11',
    DATE '2024-08-12',
    DATE '2024-08-15',
    DATE '2024-08-16',
    DATE '2024-08-19'
]) AS d
CROSS JOIN ingestion_sources s
WHERE s.enabled IS TRUE;

-- Incomplete coverage on 2024-08-13 & 2024-08-14 (jobicy errored, lever:spotify missing)
INSERT INTO ingestion_source_daily_status (report_date, source_key, success_runs, error_runs, last_status, last_error)
SELECT d::date, s.source_key,
       CASE WHEN s.source_key = 'jobicy' THEN 0 ELSE 1 END,
       CASE WHEN s.source_key = 'jobicy' THEN 1 ELSE 0 END,
       CASE WHEN s.source_key = 'jobicy' THEN 'error' ELSE 'ok' END,
       CASE WHEN s.source_key = 'jobicy' THEN 'simulated upstream error' ELSE NULL END
FROM unnest(ARRAY[DATE '2024-08-13', DATE '2024-08-14']) AS d
CROSS JOIN ingestion_sources s
WHERE s.enabled IS TRUE
  AND s.source_key <> 'lever:spotify';

-- 2024-08-10: Normal 12-listing Junior IT cohort (SQL 5/12, Python 4/12, Docker 3/12, Git 2/12, Kubernetes 2/12, Redis 1/12; 5 with tech, 7 zero-tech)
-- Includes privacy canary strings in title, company, url, description, and cv.md references that MUST NEVER reach the LLM.
INSERT INTO job_listings (source, source_id, title, company, location, description, url, first_seen, removed)
VALUES
    ('tdd_12', 'n1',  'Junior Backend Engineer SECRET_CANARY_TITLE_1', 'SECRET_CANARY_COMPANY_1', 'Remote', 'SECRET_CANARY_DESC_1 cv.md SQL Python Docker Kubernetes Git Redis', 'https://secret-canary.invalid/1',  TIMESTAMPTZ '2024-08-10 09:00:00+02', FALSE),
    ('tdd_12', 'n2',  'Junior Data Engineer SECRET_CANARY_TITLE_2',    'SECRET_CANARY_COMPANY_2', 'Berlin', 'SECRET_CANARY_DESC_2 cv.md SQL Python Docker Kubernetes Git',       'https://secret-canary.invalid/2',  TIMESTAMPTZ '2024-08-10 10:00:00+02', FALSE),
    ('tdd_12', 'n3',  'Junior Platform Developer',                     'SECRET_CANARY_COMPANY_3', 'Remote', 'SECRET_CANARY_DESC_3 SQL Python Docker',                            'https://secret-canary.invalid/3',  TIMESTAMPTZ '2024-08-10 11:00:00+02', FALSE),
    ('tdd_12', 'n4',  'Data Analyst Intern',                           'SECRET_CANARY_COMPANY_4', 'Remote', 'SECRET_CANARY_DESC_4 SQL Python',                                   'https://secret-canary.invalid/4',  TIMESTAMPTZ '2024-08-10 12:00:00+02', FALSE),
    ('tdd_12', 'n5',  'Junior Database Developer',                     'SECRET_CANARY_COMPANY_5', 'Remote', 'SECRET_CANARY_DESC_5 SQL',                                          'https://secret-canary.invalid/5',  TIMESTAMPTZ '2024-08-10 13:00:00+02', FALSE),
    ('tdd_12', 'n6',  'Junior Software Developer',                     'SECRET_CANARY_COMPANY_6', 'Remote', 'Great starter team.',                                               'https://secret-canary.invalid/6',  TIMESTAMPTZ '2024-08-10 14:00:00+02', FALSE),
    ('tdd_12', 'n7',  'Software Engineering Intern',                   'SECRET_CANARY_COMPANY_7', 'Remote', 'Mentorship and onboarding.',                                        'https://secret-canary.invalid/7',  TIMESTAMPTZ '2024-08-10 15:00:00+02', FALSE),
    ('tdd_12', 'n8',  'Junior Backend Developer',                      'SECRET_CANARY_COMPANY_8', 'Remote', 'Agile engineering.',                                                'https://secret-canary.invalid/8',  TIMESTAMPTZ '2024-08-10 16:00:00+02', FALSE),
    ('tdd_12', 'n9',  'Cloud Engineering Intern',                      'SECRET_CANARY_COMPANY_9', 'Remote', 'Cloud fundamentals.',                                               'https://secret-canary.invalid/9',  TIMESTAMPTZ '2024-08-10 17:00:00+02', FALSE),
    ('tdd_12', 'n10', 'Graduate Software Engineer',                    'SECRET_CANARY_COMPANY_10','Remote', 'Backend services.',                                                 'https://secret-canary.invalid/10', TIMESTAMPTZ '2024-08-10 18:00:00+02', FALSE),
    ('tdd_12', 'n11', 'Junior QA Automation Engineer',                 'SECRET_CANARY_COMPANY_11','Remote', 'Testing fundamentals.',                                             'https://secret-canary.invalid/11', TIMESTAMPTZ '2024-08-10 19:00:00+02', FALSE),
    ('tdd_12', 'n12', 'Junior Systems Engineer',                       'SECRET_CANARY_COMPANY_12','Remote', 'Systems basics.',                                                   'https://secret-canary.invalid/12', TIMESTAMPTZ '2024-08-10 20:00:00+02', FALSE),
    -- Excluded Non-IT junior and Senior IT on 2024-08-10
    ('tdd_12', 'excl-sales',  'Junior Sales Development Representative', 'SalesCo', 'Remote', 'Rust and Salesforce.', 'https://secret-canary.invalid/excl-sales',  TIMESTAMPTZ '2024-08-10 12:00:00+02', FALSE),
    ('tdd_12', 'excl-senior', 'Senior Rust Engineer',                  'RustCo',  'Remote', 'Rust systems.',        'https://secret-canary.invalid/excl-senior', TIMESTAMPTZ '2024-08-10 12:00:00+02', FALSE);

-- 2024-08-11: Empty cohort (0 rows)

-- 2024-08-12: Small sample (2 listings: Python 2/2, SQL 1/2)
INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
VALUES
    ('tdd_12', 's1', 'Junior Python Developer', 'SmallCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-12 10:00:00+02', FALSE),
    ('tdd_12', 's2', 'Data Engineer Intern',    'SmallCo', 'Remote', 'Python pipelines.', TIMESTAMPTZ '2024-08-12 14:00:00+02', FALSE);

-- 2024-08-13 & 2024-08-14: Incomplete coverage cohort (4 listings each: Python 3/4, SQL 2/4)
INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
VALUES
    ('tdd_12', 'inc13-1', 'Junior Python Engineer', 'IncCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-13 10:00:00+02', FALSE),
    ('tdd_12', 'inc13-2', 'Junior Python Engineer', 'IncCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-13 11:00:00+02', FALSE),
    ('tdd_12', 'inc13-3', 'Junior Python Engineer', 'IncCo', 'Remote', 'Python.',         TIMESTAMPTZ '2024-08-13 12:00:00+02', FALSE),
    ('tdd_12', 'inc13-4', 'Junior Software Engineer','IncCo','Remote', 'General.',        TIMESTAMPTZ '2024-08-13 13:00:00+02', FALSE),
    ('tdd_12', 'inc14-1', 'Junior Python Engineer', 'IncCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-14 10:00:00+02', FALSE),
    ('tdd_12', 'inc14-2', 'Junior Python Engineer', 'IncCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-14 11:00:00+02', FALSE),
    ('tdd_12', 'inc14-3', 'Junior Python Engineer', 'IncCo', 'Remote', 'Python.',         TIMESTAMPTZ '2024-08-14 12:00:00+02', FALSE),
    ('tdd_12', 'inc14-4', 'Junior Software Engineer','IncCo','Remote', 'General.',        TIMESTAMPTZ '2024-08-14 13:00:00+02', FALSE);

-- 2024-08-15: Model unavailability cohort (3 listings: Python 2/3, SQL 1/3)
INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
VALUES
    ('tdd_12', 'u1', 'Junior Python Engineer', 'UnavailCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-15 10:00:00+02', FALSE),
    ('tdd_12', 'u2', 'Junior Python Engineer', 'UnavailCo', 'Remote', 'Python.',         TIMESTAMPTZ '2024-08-15 11:00:00+02', FALSE),
    ('tdd_12', 'u3', 'Junior Software Engineer','UnavailCo','Remote', 'General.',        TIMESTAMPTZ '2024-08-15 12:00:00+02', FALSE);

-- 2024-08-16: Fact-drift test cohort (4 listings: SQL 2/4 exact tie, Python 1/4, Kubernetes 1/4)
INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
VALUES
    ('tdd_12', 'd1', 'Junior Backend Engineer', 'DriftCo', 'Remote', 'SQL and Python.',     TIMESTAMPTZ '2024-08-16 10:00:00+02', FALSE),
    ('tdd_12', 'd2', 'Junior Backend Engineer', 'DriftCo', 'Remote', 'SQL and Kubernetes.', TIMESTAMPTZ '2024-08-16 11:00:00+02', FALSE),
    ('tdd_12', 'd3', 'Junior Software Engineer','DriftCo', 'Remote', 'General.',            TIMESTAMPTZ '2024-08-16 12:00:00+02', FALSE),
    ('tdd_12', 'd4', 'Junior Software Engineer','DriftCo', 'Remote', 'General.',            TIMESTAMPTZ '2024-08-16 13:00:00+02', FALSE);

-- 2024-08-19: Bearer auth test cohort (3 listings: Python 2/3, SQL 1/3)
INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
VALUES
    ('tdd_12', 'b1', 'Junior Python Engineer', 'AuthCo', 'Remote', 'Python and SQL.', TIMESTAMPTZ '2024-08-19 10:00:00+02', FALSE),
    ('tdd_12', 'b2', 'Junior Python Engineer', 'AuthCo', 'Remote', 'Python.',         TIMESTAMPTZ '2024-08-19 11:00:00+02', FALSE),
    ('tdd_12', 'b3', 'Junior Software Engineer','AuthCo','Remote', 'General.',        TIMESTAMPTZ '2024-08-19 12:00:00+02', FALSE);
SQL
pass "Seeded isolated synthetic fixtures on 2024-08-10..2024-08-19"

echo "=== 3. End-to-end scenarios via scripts/generate_daily_digest.py ==="
python3 - "$MOCK_PORT" "$DEAD_PORT" "$MOCK_LOG_FILE" "$MOCK_MODE_FILE" <<'PY'
import json
import os
import subprocess
import sys
from pathlib import Path

mock_port = sys.argv[1]
dead_port = sys.argv[2]
log_file = Path(sys.argv[3])
mode_file = Path(sys.argv[4])
base_url = f"http://127.0.0.1:{mock_port}/v1"


def read_logs():
    lines = [l for l in log_file.read_text(encoding="utf-8").splitlines() if l.strip()]
    return [json.loads(l) for l in lines]


def run_gen(report_date, llm_url=base_url, api_key="", model="mock-gpt", mode="valid_normal"):
    mode_file.write_text(mode, encoding="utf-8")
    env = os.environ.copy()
    env["DIGEST_LLM_BASE_URL"] = llm_url
    env["DIGEST_LLM_MODEL"] = model
    env["DIGEST_LLM_API_KEY"] = api_key
    env["DIGEST_LLM_TIMEOUT_SECONDS"] = "5"
    proc = subprocess.run(
        [sys.executable, "scripts/generate_daily_digest.py", "--date", report_date, "--json"],
        env=env,
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"generate_daily_digest.py failed ({report_date}, mode={mode}): {proc.stderr}\n{proc.stdout}")
    return json.loads(proc.stdout)


def delete_digest(report_date):
    proc = subprocess.run(
        ["docker", "exec", "-i", "jobs-db", "psql", "-v", "ON_ERROR_STOP=1", "-q", "-U", "jobs", "-d", "jobs"],
        input=f"DELETE FROM daily_junior_it_digests WHERE report_date = DATE '{report_date}';\n",
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"Failed deleting digest {report_date}: {proc.stderr}")


def fetch_db_row(report_date):
    proc = subprocess.run(
        ["docker", "exec", "-i", "jobs-db", "psql", "-v", "ON_ERROR_STOP=1", "-At", "-U", "jobs", "-d", "jobs"],
        input=f"SELECT row_to_json(d)::text FROM daily_junior_it_digests d WHERE d.report_date = DATE '{report_date}';\n",
        text=True,
        capture_output=True,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        sys.exit(f"Failed reading persisted digest {report_date}: {proc.stderr}")
    return json.loads(proc.stdout.strip())


# Scenario 2: Normal 12-listing cohort + strict payload privacy + keyless auth
res_10 = run_gen("2024-08-10", api_key="", mode="valid_normal")
assert res_10["generation_mode"] == "llm", res_10
assert res_10["llm_call_count"] == 1, res_10
assert res_10["fallback_reason"] is None, res_10
assert "SQL (5/12)" in res_10["message_text"], res_10
assert "Python (4/12)" in res_10["message_text"], res_10
assert "Docker (3/12)" in res_10["message_text"], res_10
assert "Redis" not in res_10["message_text"], res_10

logs = read_logs()
assert len(logs) == 1, f"Expected 1 HTTP call, got {len(logs)}"
req0 = logs[0]
assert req0["path"] == "/v1/chat/completions", req0["path"]
assert "authorization" not in req0["headers"], f"Unexpected Authorization header for keyless server: {req0['headers']}"

raw_req_str = json.dumps(req0["body"])
for forbidden in ("SECRET_CANARY_", "secret-canary.invalid", "tdd_12", "cv.md", "Redis", "Rust", "SalesCo", "RustCo"):
    assert forbidden not in raw_req_str, f"Privacy leak in LLM request: found {forbidden!r}"

sent_summary = json.loads(req0["body"]["messages"][1]["content"])
expected_summary_keys = {
    "report_date", "timezone", "cohort_size", "listings_with_tech",
    "listings_without_tech", "sources_enabled", "sources_covered",
    "coverage_status", "incomplete_sources", "ranked_technologies",
}
assert set(sent_summary.keys()) == expected_summary_keys, sent_summary.keys()
assert len(sent_summary["ranked_technologies"]) == 5, sent_summary["ranked_technologies"]
for item in sent_summary["ranked_technologies"]:
    assert set(item.keys()) == {"tech_name", "mention_count", "cohort_size", "is_majority", "tech_rank"}, item
print("[PASS] Scenario 2: Normal cohort, top-5 cap, strict payload privacy, and keyless request verified")

# Scenario 3: Single-call idempotency on repeat invocation
res_10_repeat = run_gen("2024-08-10", api_key="should-not-be-called", mode="valid_normal")
assert res_10_repeat["already_persisted"] is True, res_10_repeat
assert res_10_repeat["generation_mode"] == "llm", res_10_repeat
assert res_10_repeat["message_text"] == res_10["message_text"], res_10_repeat
assert len(read_logs()) == 1, f"Repeat invocation made an extra HTTP call: {len(read_logs())}"
print("[PASS] Scenario 3: Single-call idempotency verified (0 extra HTTP calls)")

# Scenario 4: Bearer auth header when DIGEST_LLM_API_KEY is non-empty
res_19 = run_gen("2024-08-19", api_key="secret-test-key", mode="valid_normal")
assert res_19["generation_mode"] == "llm", res_19
logs = read_logs()
assert len(logs) == 2
assert logs[1]["headers"].get("authorization") == "Bearer secret-test-key", logs[1]["headers"]
print("[PASS] Scenario 4: Bearer Authorization header sent when DIGEST_LLM_API_KEY is configured")

# Scenario 5: Small sample (2 listings: Python 2/2 majority, SQL 1/2 non-majority)
res_12 = run_gen("2024-08-12", mode="valid_normal")
assert res_12["generation_mode"] == "llm", res_12
assert "Python (2/2)" in res_12["message_text"] and "SQL (1/2)" in res_12["message_text"], res_12["message_text"]
assert "Python appears in a majority" in res_12["message_text"], res_12["message_text"]
assert "SQL appears in a majority" not in res_12["message_text"], res_12["message_text"]
assert "%" not in res_12["message_text"], res_12["message_text"]
assert len(read_logs()) == 3
print("[PASS] Scenario 5: Small-sample exact counts (2/2, 1/2) verified")

# Scenario 6: Zero-result empty day (0 listings -> template_fallback, 0 HTTP calls)
res_11 = run_gen("2024-08-11", mode="valid_normal")
assert res_11["generation_mode"] == "template_fallback", res_11
assert res_11["fallback_reason"] == "empty_cohort", res_11
assert res_11["llm_call_count"] == 0, res_11
assert "2024-08-11" in res_11["message_text"] and "0 junior IT listings" in res_11["message_text"], res_11["message_text"]
assert len(read_logs()) == 3, "Empty cohort unexpectedly called LLM"
print("[PASS] Scenario 6: Zero-result empty day verified (0 HTTP calls)")

# Scenario 7: Incomplete source coverage (omitted warning -> fallback; included warning -> llm)
res_13 = run_gen("2024-08-13", mode="drift_missing_coverage")
assert res_13["generation_mode"] == "template_fallback", res_13
assert res_13["fallback_reason"] == "fact_drift: missing_incomplete_coverage_warning", res_13
assert res_13["llm_call_count"] == 1, res_13
for token in ("incomplete", "5/7", "jobicy", "lever:spotify"):
    assert token in res_13["message_text"], f"Missing {token!r} in fallback text: {res_13['message_text']}"

res_14 = run_gen("2024-08-14", mode="valid_normal")
assert res_14["generation_mode"] == "llm", res_14
assert "incomplete" in res_14["message_text"] and "5/7" in res_14["message_text"], res_14["message_text"]
assert len(read_logs()) == 5
print("[PASS] Scenario 7: Incomplete source coverage enforcement verified")

# Scenario 8: Model unavailability modes
res_unconf = run_gen("2024-08-15", llm_url="")
assert res_unconf["generation_mode"] == "template_fallback"
assert res_unconf["fallback_reason"] == "llm_not_configured"
assert res_unconf["llm_call_count"] == 0
assert len(read_logs()) == 5

delete_digest("2024-08-15")
res_unconf_model = run_gen("2024-08-15", llm_url=base_url, model="")
assert res_unconf_model["generation_mode"] == "template_fallback"
assert res_unconf_model["fallback_reason"] == "llm_not_configured"
assert res_unconf_model["llm_call_count"] == 0
assert len(read_logs()) == 5

delete_digest("2024-08-15")
res_unreach = run_gen("2024-08-15", llm_url=f"http://127.0.0.1:{dead_port}/v1")
assert res_unreach["generation_mode"] == "template_fallback"
assert res_unreach["fallback_reason"].startswith("llm_error:"), res_unreach
assert res_unreach["llm_call_count"] == 1
assert len(read_logs()) == 5

for mode_name, err_prefix in (
    ("http_429", "llm_error: http_429"),
    ("http_500", "llm_error: http_500"),
    ("malformed_json", "llm_error: invalid_llm_response"),
):
    before_calls = len(read_logs())
    delete_digest("2024-08-15")
    res_err = run_gen("2024-08-15", mode=mode_name)
    assert res_err["generation_mode"] == "template_fallback", res_err
    assert res_err["fallback_reason"].startswith(err_prefix), res_err
    assert res_err["llm_call_count"] == 1, res_err
    assert len(read_logs()) == before_calls + 1, f"Retry detected on {mode_name}"
    db_row = fetch_db_row("2024-08-15")
    assert db_row["generation_mode"] == "template_fallback"
    assert db_row["llm_call_count"] == 1
print("[PASS] Scenario 8: All 5 model unavailability modes verified with <=1 LLM call and deterministic fallback")

# Scenario 9: All 5 LLM fact-drift modes on 2024-08-16 (SQL=2/4 tie, Python=1/4, Kubernetes=1/4)
for drift_mode, expected_reason in (
    ("drift_tech_count", "fact_drift: altered_tech_count: SQL"),
    ("drift_cohort_size", "fact_drift: altered_cohort_size"),
    ("drift_majority_tie", "fact_drift: false_majority_claim"),
    ("drift_mandatory", "fact_drift: mandatory_skill_claim"),
    ("drift_unlisted_tech", "fact_drift: unexpected_technology: Rust"),
):
    before_calls = len(read_logs())
    delete_digest("2024-08-16")
    res_drift = run_gen("2024-08-16", mode=drift_mode)
    assert res_drift["generation_mode"] == "template_fallback", (drift_mode, res_drift)
    assert res_drift["fallback_reason"] == expected_reason, (drift_mode, expected_reason, res_drift)
    assert res_drift["llm_call_count"] == 1, (drift_mode, res_drift)
    assert len(read_logs()) == before_calls + 1, (drift_mode, len(read_logs()))
    assert "SQL (2/4)" in res_drift["message_text"], res_drift["message_text"]
    assert "majority" not in res_drift["message_text"].lower(), res_drift["message_text"]
    db_row = fetch_db_row("2024-08-16")
    assert db_row["generation_mode"] == "template_fallback"
    assert db_row["message_text"] == res_drift["message_text"]
print("[PASS] Scenario 9: All 5 LLM fact-drift modes rejected and replaced with deterministic English template")
PY

echo "=== 4. Delivery tracking & grafana_reader visibility check ==="
psql_owner <<'SQL'
SELECT * FROM mark_daily_digest_delivered(DATE '2024-08-10', 'tg-chat-1', 'tg-msg-101');
DO $$
DECLARE
    v_prep RECORD;
BEGIN
    SELECT * INTO v_prep FROM prepare_daily_junior_it_digest(DATE '2024-08-10', TRUE, 'http://127.0.0.1:1/v1', 'mock');
    IF NOT v_prep.already_persisted OR v_prep.should_call_llm OR v_prep.should_deliver THEN
        RAISE EXCEPTION 'Delivered digest should have already_persisted=true, should_call_llm=false, should_deliver=false: %', v_prep;
    END IF;
END
$$;
SQL

reader_row="$(psql_reader <<< "SELECT report_date, generation_mode, delivery_status FROM v_daily_junior_it_digests WHERE report_date = DATE '2024-08-10';")"
[[ "$reader_row" == "2024-08-10|llm|delivered" ]] || fail "Unexpected v_daily_junior_it_digests row as grafana_reader: $reader_row"
pass "Delivery state transition and grafana_reader view verified"

echo "=== 5. Cleanup & zero-leak verification ==="
cleanup_db
leak_counts="$(psql_owner_at <<'SQL'
SELECT
    (SELECT COUNT(*) FROM job_listings WHERE source LIKE 'tdd_12%')
    || ',' || (SELECT COUNT(*) FROM ingestion_sources WHERE source_key LIKE 'tdd12:%')
    || ',' || (SELECT COUNT(*) FROM ingestion_source_daily_status WHERE source_key LIKE 'tdd12:%' OR report_date BETWEEN DATE '2024-08-10' AND DATE '2024-08-19')
    || ',' || (SELECT COUNT(*) FROM daily_junior_it_digests WHERE report_date BETWEEN DATE '2024-08-10' AND DATE '2024-08-19');
SQL
)"
[[ "$leak_counts" == "0,0,0,0" ]] || fail "Synthetic test rows leaked after cleanup: $leak_counts"
pass "Zero synthetic rows leaked"

echo "ALL DAILY DIGEST VERIFICATION CHECKS PASSED."
