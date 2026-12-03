#!/usr/bin/env bash
# Issue #10: Junior IT cohort classification (role_domain), daily source coverage,
# Europe/Rome daily technology counts, and Grafana parity verified against jobs-db.
# Every synthetic fixture runs inside BEGIN ... ROLLBACK: zero data is leaked.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

psql_owner() {
    docker exec -i -e PGOPTIONS="-c client_min_messages=warning" jobs-db \
        psql -v ON_ERROR_STOP=1 -q -U jobs -d jobs "$@"
}

psql_reader() {
    docker exec -i jobs-db sh -c \
        'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -v ON_ERROR_STOP=1 -At -F "|" -U grafana_reader -d jobs'
}

echo "=== 0. Apply idempotent schema ==="
psql_owner < postgres/init/02-schema.sql >/dev/null
pass "02-schema.sql applied idempotently"

echo "=== 1. Seam: role_domain schema, classify_job_role_domain, trigger & analytical views ==="
psql_owner <<'SQL'
BEGIN;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'job_listings' AND column_name = 'role_domain'
    ) THEN
        RAISE EXCEPTION 'Missing column job_listings.role_domain';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'chk_job_listings_role_domain'
    ) THEN
        RAISE EXCEPTION 'Missing constraint chk_job_listings_role_domain';
    END IF;
END
$$;

-- Reject invalid role_domain values
DO $$
DECLARE
    v_failed BOOLEAN := FALSE;
BEGIN
    ALTER TABLE job_listings DISABLE TRIGGER trg_job_listings_compute_derived;
    BEGIN
        INSERT INTO job_listings (source, source_id, title, role_domain)
        VALUES ('tdd_10', 'bad-rd', 'Engineer', 'Other');
    EXCEPTION WHEN check_violation THEN
        v_failed := TRUE;
    END;
    ALTER TABLE job_listings ENABLE TRIGGER trg_job_listings_compute_derived;
    IF NOT v_failed THEN
        RAISE EXCEPTION 'chk_job_listings_role_domain did not reject invalid value';
    END IF;
END
$$;

-- Positive IT vs Non-IT classification cases (title + department fallback, never description)
CREATE TEMP TABLE role_domain_cases (
    label TEXT,
    title TEXT,
    department TEXT,
    want_domain TEXT
) ON COMMIT DROP;

INSERT INTO role_domain_cases VALUES
    -- Positive IT: Software development / engineering (multilingual)
    ('sw dev',             'Junior Software Engineer',                         NULL, 'IT'),
    ('backend dev',        'Backend Developer (Node.js)',                      NULL, 'IT'),
    ('fullstack',          'Full-Stack Developer',                             NULL, 'IT'),
    ('cloud ran sw',       'Junior Cloud RAN Layer 1 SW Developer',            NULL, 'IT'),
    ('entry developer',    'Entry level: Developer',                           NULL, 'IT'),
    ('power platform dev', 'Power Platform Developer - 21107',                 NULL, 'IT'),
    ('sys integration',    'Junior Business System Integrations Engineer',     NULL, 'IT'),
    ('de dev',             'Junior Softwareentwickler (m/w/d)',                NULL, 'IT'),
    ('fr dev',             'Développeur Web Junior (H/F)',                     NULL, 'IT'),
    ('sv dev',             'Junior Systemutvecklare',                           NULL, 'IT'),
    ('it dev',             'Sviluppatore Software Junior',                     NULL, 'IT'),
    ('stage ai dev',       'Stage AI Developer',                               NULL, 'IT'),
    ('rust eng',           'Junior Rust Engineer',                             NULL, 'IT'),
    ('python eng',         'Python Engineer',                                  NULL, 'IT'),
    ('cpp eng',            'C++ Engineer',                                     NULL, 'IT'),
    ('dotnet eng',         '.NET Engineer',                                    NULL, 'IT'),
    ('k8s eng',            'Kubernetes Engineer',                              NULL, 'IT'),
    ('spring intern',      'Spring Intern',                                    NULL, 'Non-IT'),
    -- Positive IT: Data / BI / AI-ML / Analytics
    ('data eng intern',    'Data Engineer Intern',                             NULL, 'IT'),
    ('data eng gerund',    'Working Student – Data Engineering',               NULL, 'IT'),
    ('data & bi',          'Data & BI Intern',                                 NULL, 'IT'),
    ('data & ai finance',  'Junior Data & AI Engineer (Finance)',              NULL, 'IT'),
    ('data scientist',     'INTESCIA - DATA SCIENTIST (H/F) - Stage MASTER II',NULL, 'IT'),
    ('business data',      'Stage - Business Data Analyst (x/f/m)',            NULL, 'IT'),
    ('product data',       'Product Data Analyst - Midcore & Puzzle Games - Internship', NULL, 'IT'),
    ('analytics grad',     'Analytics - Future Leaders Graduate Program',      NULL, 'IT'),
    ('gen ai intern',      'Unpaid Internship- AI-Stable diffusion & Generative AI Image generation', NULL, 'IT'),
    -- Positive IT: Robotics / Control / Vision / Graphics
    ('3d graphics',        'Internship - 3D Graphics for Robotics',            NULL, 'IT'),
    ('3d vision',          'Internship - 3D Vision for Robotics',              NULL, 'IT'),
    ('flight control',     'Flight Control Intern - Stabilizing Unstable Aircraft', NULL, 'IT'),
    ('gnc intern',         'GNC Engineer Intern - Robust RL',                  NULL, 'IT'),
    ('inertial nav',       'Inertial Navigation Engineer Intern',              NULL, 'IT'),
    ('drone validation',   'Drone System Validation Engineer Intern',          NULL, 'IT'),
    ('terrain follow',     'Terrain Following and Collision Avoidance Intern', NULL, 'IT'),
    -- Positive IT: Infra / Cloud / DevOps / Security / QA / Support / Sysadmin
    ('platform eng',       'Platform Engineer',                                NULL, 'IT'),
    ('sysadmin',           'Junior / Middle System Administrator (all genders)', NULL, 'IT'),
    ('quality eng',        'Quality Engineer',                                 NULL, 'IT'),
    ('rf test eng',        'Radio Frequency Test Engineer',                    NULL, 'IT'),
    ('sec comp analyst',   'Junior Security Compliance and Implementation Analyst', NULL, 'IT'),
    ('isb german',         '(Junior-) Informationssicherheitsbeauftragter - ISB (m/w/d)', NULL, 'IT'),
    ('it support',         'Junior IT Support Specialist',                     NULL, 'IT'),
    -- Structured IT department fallback for generic titles
    ('dept eng fallback',  'Graduate Engineer',                                'Engineering', 'IT'),
    ('dept dev fallback',  'Summer Intern',                                    'Development', 'IT'),
    ('dept data fallback', 'Associate Analyst',                                'Data and Analytics', 'IT'),
    ('dept sales blocked', 'Graduate Intern',                                  'Sales', 'Non-IT'),
    -- Non-IT vetoes (even with technical words or department)
    ('sales sdr',          'Enterprise Sales Development Representative',        NULL, 'Non-IT'),
    ('bdr',                'Business Development Representative',                NULL, 'Non-IT'),
    ('bizdev de',          'Business Developer Junior Romandie – Healthtech',  NULL, 'Non-IT'),
    ('sales acct mgr',     'Digital Sales Account Manager Intern',             NULL, 'Non-IT'),
    ('sales key acct',     'Stage Sales & Key Account',                        NULL, 'Non-IT'),
    ('commercial sales',   'Commercial Sales Engineer',                        NULL, 'Non-IT'),
    ('cust success',       'Customer Success Internship (f/m/d)',              NULL, 'Non-IT'),
    ('cust support',       'Customer Support Agent (Fluent in Spanish)',       NULL, 'Non-IT'),
    ('cx insights',        'CUSTOMER INSIGHTS ANALYST',                        NULL, 'Non-IT'),
    ('lifecycle mktg',     'Lifecycle Marketing Automation Specialist',        NULL, 'Non-IT'),
    ('mktg france',        'Marketing France - Internship',                    NULL, 'Non-IT'),
    ('mktg ai',            'Marketing & AI Intern',                            NULL, 'Non-IT'),
    ('founders assoc',     'Founder''s Associate (Engineering, Product & Operations) - Internship', NULL, 'Non-IT'),
    ('founders curly',     'Founder’s Associate Werkstudent:in',               NULL, 'Non-IT'),
    ('talent ops',         'Junior Talent Operations Specialist',              'Talent Acquisition', 'Non-IT'),
    ('people culture',     'People & Culture Coordinator (P/T Student Role)',  NULL, 'Non-IT'),
    ('french rh',          'Stage - Assistant RH (F/H/X)',                     NULL, 'Non-IT'),
    ('fin risk',           'Financial Risk Analyst',                           'Merchant Operations', 'Non-IT'),
    ('royalty ops',        'Analyst, Royalty Operations',                      'Finance', 'Non-IT'),
    ('credit ops auto',    'Intern Credit Operations & Automation (f/m/x)',    NULL, 'Non-IT'),
    ('work student fin',   'Working Student Finance (f/m/d)',                  NULL, 'Non-IT'),
    ('aml compliance',     'Senior AML Compliance Data Specialist',            'Compliance', 'Non-IT'),
    ('reg counsel',        'Junior Regulatory Counsel - Malta',                NULL, 'Non-IT'),
    ('fitting quality',    'Stage Fitting & Quality control',                  NULL, 'Non-IT'),
    ('energy eff eng',     'Energy Efficiency Engineer Intern',                NULL, 'Non-IT'),
    ('ai trainer lang',    'English (Singapore) Language Specialist - Freelance AI Trainer Project', NULL, 'Non-IT');

DO $$
DECLARE
    v_bad TEXT;
BEGIN
    SELECT string_agg(
        format('%s (%s, dept=%s -> %s want %s)',
            label, title, COALESCE(department, 'NULL'),
            classify_job_role_domain(title, department), want_domain),
        E'\n'
    )
    INTO v_bad
    FROM role_domain_cases
    WHERE classify_job_role_domain(title, department) IS DISTINCT FROM want_domain;

    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'classify_job_role_domain mismatches:%', E'\n' || v_bad;
    END IF;
END
$$;

-- Trigger recomputes role_domain on INSERT, on department UPDATE, and never from description tech mentions.
INSERT INTO job_listings (source, source_id, title, department, description)
VALUES
    ('tdd_10', 'sales-with-tech', 'Junior Account Manager', NULL,
     'Must know Python, SQL, Kubernetes, Docker, PostgreSQL and Salesforce.'),
    ('tdd_10', 'generic-intern', 'Summer Intern', NULL,
     'Join our team.'),
    ('tdd_10', 'junior-it-zero', 'Junior Data Engineer', NULL,
     'Work on reliable pipelines and data modeling.');

DO $$
DECLARE
    v_row RECORD;
BEGIN
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'tdd_10' AND source_id = 'sales-with-tech';
    IF v_row.role_domain <> 'Non-IT' THEN
        RAISE EXCEPTION 'Sales role mentioning tech in description leaked to IT: %', v_row.role_domain;
    END IF;

    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'tdd_10' AND source_id = 'generic-intern';
    IF v_row.role_domain <> 'Non-IT' THEN
        RAISE EXCEPTION 'Generic intern without IT department expected Non-IT, got %', v_row.role_domain;
    END IF;

    UPDATE job_listings SET department = 'Engineering' WHERE source = 'tdd_10' AND source_id = 'generic-intern';
    SELECT * INTO v_row FROM v_job_listings_enriched WHERE source = 'tdd_10' AND source_id = 'generic-intern';
    IF v_row.role_domain <> 'IT' THEN
        RAISE EXCEPTION 'Department update to Engineering did not recompute role_domain to IT: %', v_row.role_domain;
    END IF;

    PERFORM role_domain FROM v_job_listings_enriched WHERE source = 'tdd_10' LIMIT 1;
    PERFORM role_domain FROM v_job_locations WHERE source = 'tdd_10' LIMIT 1;
    PERFORM role_domain FROM v_job_technologies WHERE source = 'tdd_10' LIMIT 1;
    PERFORM role_domain FROM v_job_listings_table WHERE source = 'tdd_10' LIMIT 1;
END
$$;

ROLLBACK;
SQL
pass "role_domain schema, classify_job_role_domain, department trigger, and analytical views verified"

echo "=== 2. Seam: Daily source coverage & ingestion_source_daily_status ==="
psql_owner <<'SQL'
BEGIN;

DO $$
DECLARE
    v_today DATE := (NOW() AT TIME ZONE 'Europe/Rome')::date;
    v_cov RECORD;
    v_hist_date DATE := DATE '2025-02-10';
    v_enabled_cnt INTEGER;
BEGIN
    -- Verify SECURITY INVOKER + search_path on all new Ticket #10 functions
    IF EXISTS (
        SELECT 1 FROM pg_proc
        WHERE pronamespace = 'public'::regnamespace
          AND proname IN (
              'classify_job_role_domain',
              'record_ingestion_source_daily_status',
              'get_daily_source_coverage',
              'get_daily_junior_it_tech_counts',
              'get_daily_junior_it_cohort_summary'
          )
          AND (
              prosecdef IS TRUE
              OR proconfig IS NULL
              OR NOT ('search_path=public, pg_temp' = ANY(proconfig))
          )
    ) THEN
        RAISE EXCEPTION 'New Ticket #10 functions failed SECURITY INVOKER / search_path check';
    END IF;

    -- Clean slate for today's coverage test inside this rolled-back transaction
    DELETE FROM ingestion_source_daily_status WHERE report_date = v_today;

    -- Register an isolated synthetic enabled source
    INSERT INTO ingestion_sources (
        source_key, connector, board_token, display_name, attribution_text, endpoint_url, poll_interval_minutes, enabled
    ) VALUES (
        'tdd10:mock', 'tdd10', 'mock', 'TDD 10 Mock', 'TDD 10', 'https://example.invalid', 60, TRUE
    );

    -- Cover all real enabled sources via success/304/jobstream, leave tdd10:mock uncovered
    UPDATE ingestion_sources SET enabled = TRUE WHERE source_key = 'tdd10:mock';
    PERFORM record_ingestion_source_success(source_key, 0, NULL, NULL)
    FROM ingestion_sources
    WHERE enabled IS TRUE AND source_key NOT IN ('tdd10:mock', 'jobstream');
    PERFORM record_ingestion_source_304('arbeitnow', NULL, NULL);
    PERFORM advance_jobstream_checkpoint(NOW(), NOW(), 0);

    SELECT * INTO v_cov FROM get_daily_source_coverage(v_today);
    IF v_cov.coverage_status <> 'incomplete'
       OR NOT ('tdd10:mock' = ANY(v_cov.incomplete_sources))
       OR v_cov.sources_covered <> v_cov.sources_enabled - 1 THEN
        RAISE EXCEPTION 'Expected incomplete coverage with tdd10:mock missing, got %', v_cov;
    END IF;

    -- Success then error on same day -> incomplete (last_status = 'error')
    PERFORM record_ingestion_source_success('tdd10:mock', 2, NULL, NULL);
    PERFORM record_ingestion_source_error('tdd10:mock', 'timeout');
    SELECT * INTO v_cov FROM get_daily_source_coverage(v_today);
    IF v_cov.coverage_status <> 'incomplete' OR NOT ('tdd10:mock' = ANY(v_cov.incomplete_sources)) THEN
        RAISE EXCEPTION 'Source ending day in error should be incomplete, got %', v_cov;
    END IF;

    -- Recovery (304 or success) on same day -> complete
    PERFORM record_ingestion_source_304('tdd10:mock', NULL, NULL);
    SELECT * INTO v_cov FROM get_daily_source_coverage(v_today);
    IF v_cov.coverage_status <> 'complete'
       OR v_cov.sources_covered <> v_cov.sources_enabled
       OR cardinality(v_cov.incomplete_sources) <> 0 THEN
        RAISE EXCEPTION 'Expected complete coverage after recovery, got %', v_cov;
    END IF;

    -- Historical fallback (no ingestion_source_daily_status row for v_hist_date)
    SELECT COUNT(*)::INTEGER INTO v_enabled_cnt FROM ingestion_sources WHERE enabled IS TRUE;
    INSERT INTO job_listings (source, source_board, source_id, title, first_seen)
    VALUES ('tdd10', 'mock', 'hist-1', 'Junior Python Developer', (v_hist_date::timestamp + TIME '12:00') AT TIME ZONE 'Europe/Rome');
    SELECT * INTO v_cov FROM get_daily_source_coverage(v_hist_date);
    IF v_cov.coverage_status <> 'incomplete'
       OR v_cov.sources_enabled <> v_enabled_cnt
       OR v_cov.sources_covered < 1
       OR ('tdd10:mock' = ANY(v_cov.incomplete_sources)) THEN
        RAISE EXCEPTION 'Historical fallback should mark tdd10:mock covered via first_seen and others uncovered: %', v_cov;
    END IF;
END
$$;

ROLLBACK;
SQL

if ! psql_reader <<<"SELECT COUNT(*) FROM ingestion_source_daily_status;" >/dev/null; then
    fail "grafana_reader cannot SELECT from ingestion_source_daily_status"
fi
pass "Daily source coverage, ingestion_source_daily_status, and historical fallback verified"

echo "=== 3. Seam: Europe/Rome daily junior IT cohort, tech deduplication, denominator & Grafana parity ==="
psql_owner <<'SQL'
BEGIN;

-- Use a far-past isolated Europe/Rome date with zero live rows, plus DST transition test.
DO $$
DECLARE
    v_day DATE := DATE '2024-07-15';          -- CEST (+02:00): 2024-07-14 22:00Z .. 2024-07-15 22:00Z
    v_dst_day DATE := DATE '2024-03-31';      -- DST spring-forward in Europe/Rome (+01 -> +02)
    v_empty_day DATE := DATE '2024-01-05';
    v_sum RECORD;
    v_empty RECORD;
    v_dst RECORD;
    v_py RECORD;
    v_sql RECORD;
    v_k8s RECORD;
    v_rust RECORD;
    v_p1 INTEGER;
    v_p3 INTEGER;
    v_p12_py INTEGER;
    v_p13_py INTEGER;
BEGIN
    -- Empty day must return cohort_size=0, empty technologies JSON array, and 0 tech rows.
    SELECT * INTO v_empty FROM get_daily_junior_it_cohort_summary(v_empty_day);
    IF v_empty.cohort_size <> 0 OR v_empty.listings_with_tech <> 0 OR v_empty.listings_without_tech <> 0
       OR v_empty.technologies <> '[]'::jsonb OR v_empty.timezone <> 'Europe/Rome' THEN
        RAISE EXCEPTION 'Empty day cohort summary mismatch: %', v_empty;
    END IF;
    IF EXISTS (SELECT 1 FROM get_daily_junior_it_tech_counts(v_empty_day)) THEN
        RAISE EXCEPTION 'Empty day get_daily_junior_it_tech_counts should return 0 rows';
    END IF;

    -- Fixture cohort on 2024-07-15 (Europe/Rome):
    -- 1. Active Junior IT with repeated Python (x4) + SQL -> Python=1, SQL=1
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'c1', 'Junior Backend Engineer', 'Acme', 'Remote',
        'Python, Python, Python, and more Python! Also PostgreSQL and SQL required.',
        TIMESTAMPTZ '2024-07-15 10:00:00+02', FALSE
    );
    -- 2. Removed Junior IT near midnight UTC (2024-07-14 23:30:00Z == 2024-07-15 01:30:00+02 in Rome!)
    --    Must be INCLUDED on 2024-07-15 (both Status=All and Rome calendar day)!
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed, removed_at)
    VALUES (
        'tdd_10', 'c2', 'Data Engineer Intern', 'Acme', 'Remote',
        'Build pipelines with Python and SQL.',
        TIMESTAMPTZ '2024-07-14 23:30:00Z', TRUE, TIMESTAMPTZ '2024-07-16 09:00:00+02'
    );
    -- 3. Active Junior IT with ZERO recognized technologies -> MUST stay in cohort_size denominator!
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'c3', 'Junior Software Developer', 'Acme', 'Berlin',
        'Great learning environment for object-oriented software engineering.',
        TIMESTAMPTZ '2024-07-15 14:00:00+02', FALSE
    );
    -- 4. Active Junior IT with Python and Kubernetes -> makes Python=3/4 (majority TRUE), SQL=2/4 (FALSE), K8s=1/4
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'c4', 'Cloud DevOps Intern', 'Acme', 'Remote',
        'Learn Python and Kubernetes orchestration.',
        TIMESTAMPTZ '2024-07-15 20:00:00+02', FALSE
    );
    -- 5. NON-IT Junior role mentioning Salesforce, Python, Kubernetes -> MUST be EXCLUDED!
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'non-it-sales', 'Junior Sales Development Representative', 'Acme', 'Remote',
        'Sell our platform to teams using Salesforce, Python and Kubernetes.',
        TIMESTAMPTZ '2024-07-15 12:00:00+02', FALSE
    );
    -- 6. Senior IT role on same day -> MUST be EXCLUDED!
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'senior-it', 'Senior Software Engineer', 'Acme', 'Remote',
        'Python, Rust, Kubernetes.',
        TIMESTAMPTZ '2024-07-15 12:00:00+02', FALSE
    );
    -- 7. Junior IT on previous Rome day (2024-07-14 21:59:59Z == 2024-07-14 23:59:59+02) -> MUST be EXCLUDED from 2024-07-15!
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'prev-day', 'Junior Backend Developer', 'Acme', 'Remote',
        'Rust and Go.',
        TIMESTAMPTZ '2024-07-14 21:59:59Z', FALSE
    );
    -- 8. DST spring-forward boundary (2024-03-31 in Europe/Rome: 2024-03-30 23:00Z .. 2024-03-31 22:00Z)
    INSERT INTO job_listings (source, source_id, title, company, location, description, first_seen, removed)
    VALUES (
        'tdd_10', 'dst-in', 'Junior Rust Engineer', 'Acme', 'Remote',
        'Rust systems programming.',
        TIMESTAMPTZ '2024-03-31 21:30:00Z', FALSE
    ), (
        'tdd_10', 'dst-out', 'Junior Rust Engineer', 'Acme', 'Remote',
        'Rust systems programming.',
        TIMESTAMPTZ '2024-03-31 22:05:00Z', FALSE
    );

    SELECT * INTO v_sum FROM get_daily_junior_it_cohort_summary(v_day);
    IF v_sum.cohort_size <> 4 OR v_sum.listings_with_tech <> 3 OR v_sum.listings_without_tech <> 1 THEN
        RAISE EXCEPTION 'Cohort summary counts mismatch (want 4/3/1): %', v_sum;
    END IF;

    SELECT * INTO v_py FROM get_daily_junior_it_tech_counts(v_day) WHERE tech_name = 'Python';
    SELECT * INTO v_sql FROM get_daily_junior_it_tech_counts(v_day) WHERE tech_name = 'SQL';
    SELECT * INTO v_k8s FROM get_daily_junior_it_tech_counts(v_day) WHERE tech_name = 'Kubernetes';
    IF v_py.mention_count <> 3 OR v_py.cohort_size <> 4 OR v_py.is_majority IS NOT TRUE OR v_py.tech_rank <> 1 THEN
        RAISE EXCEPTION 'Python count/majority/rank mismatch: %', v_py;
    END IF;
    IF v_sql.mention_count <> 2 OR v_sql.cohort_size <> 4 OR v_sql.is_majority IS NOT FALSE OR v_sql.tech_rank <> 2 THEN
        RAISE EXCEPTION 'SQL count/majority(50%% is not >50%%)/rank mismatch: %', v_sql;
    END IF;
    IF v_k8s.mention_count <> 1 OR v_k8s.tech_rank <> 3 THEN
        RAISE EXCEPTION 'Kubernetes count/rank mismatch: %', v_k8s;
    END IF;

    -- DST boundary check: only dst-in belongs to 2024-03-31 in Europe/Rome (cohort=1 never sets is_majority)
    SELECT * INTO v_dst FROM get_daily_junior_it_cohort_summary(v_dst_day);
    SELECT * INTO v_rust FROM get_daily_junior_it_tech_counts(v_dst_day) WHERE tech_name = 'Rust';
    IF v_dst.cohort_size <> 1 OR v_rust.mention_count <> 1 OR v_rust.is_majority IS NOT FALSE THEN
        RAISE EXCEPTION 'DST day cohort mismatch: sum=%, rust=%', v_dst, v_rust;
    END IF;

    -- Synthetic Grafana parity check under grafana_reader role inside the same transaction
    SET LOCAL ROLE grafana_reader;

    SELECT COUNT(*)::INTEGER INTO v_p1
    FROM v_job_listings_enriched
    WHERE source IN ('tdd_10')
      AND company IN ('Acme')
      AND seniority IN ('Junior / Entry')
      AND seniority_source IN ('api_native','title_rule','years_regex','unclassified')
      AND work_mode IN ('Remote','Hybrid','Onsite','Not specified')
      AND role_domain IN ('IT')
      AND salary_band IN ('Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+')
      AND (numnode(websearch_to_tsquery('simple', '')) = 0 OR search_tsv @@ websearch_to_tsquery('simple', ''))
      AND first_seen >= (v_day::timestamp AT TIME ZONE 'Europe/Rome')
      AND first_seen < ((v_day + 1)::timestamp AT TIME ZONE 'Europe/Rome');

    SELECT COUNT(*)::INTEGER INTO v_p3
    FROM v_job_listings_enriched
    WHERE seniority = 'Junior / Entry'
      AND source IN ('tdd_10')
      AND company IN ('Acme')
      AND seniority_source IN ('api_native','title_rule','years_regex','unclassified')
      AND work_mode IN ('Remote','Hybrid','Onsite','Not specified')
      AND role_domain IN ('IT')
      AND salary_band IN ('Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+')
      AND (numnode(websearch_to_tsquery('simple', '')) = 0 OR search_tsv @@ websearch_to_tsquery('simple', ''))
      AND first_seen >= (v_day::timestamp AT TIME ZONE 'Europe/Rome')
      AND first_seen < ((v_day + 1)::timestamp AT TIME ZONE 'Europe/Rome');

    SELECT total::INTEGER INTO v_p12_py
    FROM (
        SELECT tech_name, COUNT(DISTINCT (source, source_id)) AS total
        FROM v_job_technologies
        WHERE source IN ('tdd_10')
          AND company IN ('Acme')
          AND seniority IN ('Junior / Entry')
          AND seniority_source IN ('api_native','title_rule','years_regex','unclassified')
          AND work_mode IN ('Remote','Hybrid','Onsite','Not specified')
          AND role_domain IN ('IT')
          AND salary_band IN ('Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+')
          AND (numnode(websearch_to_tsquery('simple', '')) = 0 OR search_tsv @@ websearch_to_tsquery('simple', ''))
          AND first_seen >= (v_day::timestamp AT TIME ZONE 'Europe/Rome')
          AND first_seen < ((v_day + 1)::timestamp AT TIME ZONE 'Europe/Rome')
        GROUP BY tech_name
    ) p12
    WHERE tech_name = 'Python';

    SELECT total::INTEGER INTO v_p13_py
    FROM (
        SELECT tech_name, COUNT(DISTINCT (source, source_id)) AS total
        FROM v_job_technologies
        WHERE seniority = 'Junior / Entry'
          AND source IN ('tdd_10')
          AND company IN ('Acme')
          AND seniority_source IN ('api_native','title_rule','years_regex','unclassified')
          AND work_mode IN ('Remote','Hybrid','Onsite','Not specified')
          AND role_domain IN ('IT')
          AND salary_band IN ('Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+')
          AND (numnode(websearch_to_tsquery('simple', '')) = 0 OR search_tsv @@ websearch_to_tsquery('simple', ''))
          AND first_seen >= (v_day::timestamp AT TIME ZONE 'Europe/Rome')
          AND first_seen < ((v_day + 1)::timestamp AT TIME ZONE 'Europe/Rome')
        GROUP BY tech_name
    ) p13
    WHERE tech_name = 'Python';

    RESET ROLE;

    IF v_p1 <> v_sum.cohort_size OR v_p3 <> v_sum.cohort_size THEN
        RAISE EXCEPTION 'Synthetic Grafana Panel 1/3 parity failed: p1=%, p3=%, cohort=%', v_p1, v_p3, v_sum.cohort_size;
    END IF;
    IF v_p12_py <> v_py.mention_count OR v_p13_py <> v_py.mention_count THEN
        RAISE EXCEPTION 'Synthetic Grafana Panel 12/13 parity failed: p12=%, p13=%, fn=%', v_p12_py, v_p13_py, v_py.mention_count;
    END IF;
END
$$;

ROLLBACK;
SQL
pass "Europe/Rome day boundaries, DST, repeated-tech deduplication, zero-tech denominator, empty day, and synthetic Grafana parity verified"

echo "=== 4. Read-only real-corpus audit on Junior IT cohort ==="
psql_owner <<'SQL'
BEGIN READ ONLY;

DO $$
DECLARE
    v_bad TEXT;
    v_sum_29 RECORD;
    v_leaks TEXT;
BEGIN
    -- All Junior / Entry rows must have valid role_domain matching classify_job_role_domain(title, department)
    SELECT string_agg(source || ':' || source_id || ' (' || title || ')', '; ')
    INTO v_bad
    FROM job_listings
    WHERE role_domain IS DISTINCT FROM classify_job_role_domain(title, department);
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'Stale role_domain values detected after schema apply: %', LEFT(v_bad, 500);
    END IF;

    -- Confirm zero obvious sales/marketing/HR/finance-ops/founder/admin leaks in Junior IT rows overall
    SELECT string_agg(source || ':' || source_id || ' | ' || title, E'\n')
    INTO v_leaks
    FROM v_job_listings_enriched
    WHERE seniority = 'Junior / Entry'
      AND role_domain = 'IT'
      AND title ~* '\m(sales|account\s+(executive|manager)|business\s+develop\w*|marketing|recruit\w*|talent\s+(acquisition|operations)|human\s+resources|people\s*&\s*culture|founder.?s\s+associate|accounts\s+payable|financial\s+(crime|risk)|royalty\s+operations|credit\s+operations|customer\s+(success|support|service|insights)|fitting\s*&\s*quality)\M';
    IF v_leaks IS NOT NULL THEN
        RAISE EXCEPTION 'Non-IT leaks found in Junior IT rows:%', E'\n' || v_leaks;
    END IF;

    SELECT * INTO v_sum_29 FROM get_daily_junior_it_cohort_summary(DATE '2026-11-29');
    IF v_sum_29.cohort_size < 15 OR v_sum_29.listings_without_tech < 1 THEN
        RAISE EXCEPTION 'Unexpected 2026-11-29 Junior IT cohort summary (want >=15 cohort and >=1 zero-tech): %', v_sum_29;
    END IF;
END
$$;

SELECT report_date, cohort_size, listings_with_tech, listings_without_tech, coverage_status
FROM get_daily_junior_it_cohort_summary(DATE '2026-11-29');

SELECT tech_rank, tech_name, mention_count, cohort_size, is_majority
FROM get_daily_junior_it_tech_counts(DATE '2026-11-29')
LIMIT 15;

COMMIT;
SQL
pass "Real-corpus Junior IT cohort audit passed with zero leaks"

echo "=== 5. Live Grafana dashboard structure & exact parity as grafana_reader (2026-11-29) ==="
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)

def reader(sql):
    proc = subprocess.run(
        ["docker", "exec", "-i", "jobs-db", "sh", "-c",
         'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -At -F "|" -v ON_ERROR_STOP=1 -U grafana_reader -d jobs'],
        input=sql, text=True, capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"grafana_reader query failed: {proc.stderr}\n{sql}")
    return proc.stdout

# 5a. Check Role Domain template variable, Panel 14 column, Panel 100 docs, and all filtered panels
vars_by_name = {v["name"]: v for v in dash.get("templating", {}).get("list", [])}
rd = vars_by_name.get("role_domain")
if not rd or rd.get("label") != "Role Domain" or rd.get("type") != "query" or not rd.get("multi") or not rd.get("includeAll"):
    sys.exit(f"Invalid or missing role_domain template variable: {rd}")

panels = {p["id"]: p for p in dash["panels"]}
intro = panels[100]["options"]["content"]
if "Role Domain" not in intro or "get_daily_junior_it_cohort_summary" not in intro:
    sys.exit("Panel 100 missing Role Domain and daily junior IT parity documentation")
if '"Role Domain"' not in panels[14]["targets"][0]["rawSql"]:
    sys.exit("Panel 14 missing Role Domain column")

unfiltered = {100, 15, 26}
for pid, p in panels.items():
    if pid in unfiltered:
        continue
    sql = p["targets"][0]["rawSql"]
    if "role_domain IN (${role_domain:sqlstring})" not in sql:
        sys.exit(f"Panel {pid} ({p['title']}) missing role_domain filter")

# 5b. Execute actual Grafana Panel 1, 3, 12, 13 SQL for 2026-11-29 (Europe/Rome) as grafana_reader
#     with Seniority='Junior / Entry', Role Domain='IT', Status='all'
def all_vals(col):
    rows = reader(f"SELECT DISTINCT {col} FROM v_job_listings_enriched ORDER BY 1;\n").splitlines()
    return ",".join("'" + r.replace("'", "''") + "'" for r in rows)

subs = {
    "source": all_vals("source"),
    "company": all_vals("company"),
    "seniority": "'Junior / Entry'",
    "seniority_source": all_vals("seniority_source"),
    "work_mode": all_vals("work_mode"),
    "role_domain": "'IT'",
    "salary_band": "'Not disclosed','< 30k','30k-50k','50k-80k','80k-120k','120k+'",
    "search": "''",
    "status": "'all'",
}

def subst_for_day(raw_sql, day_str):
    s = raw_sql
    for k, v in subs.items():
        s = s.replace(f"${{{k}:sqlstring}}", v)
    day_expr = (
        f"(first_seen >= TIMESTAMP '{day_str} 00:00:00' AT TIME ZONE 'Europe/Rome' "
        f"AND first_seen < (DATE '{day_str}' + 1)::timestamp AT TIME ZONE 'Europe/Rome')"
    )
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", day_expr, s)
    if "${" in s:
        sys.exit(f"Unsubstituted variable left in Grafana SQL:\n{s}")
    return s

day = "2026-11-29"
p1_count = int(reader(subst_for_day(panels[1]["targets"][0]["rawSql"], day)).strip())
p3_count = int(reader(subst_for_day(panels[3]["targets"][0]["rawSql"], day)).strip())
p12_rows = [tuple(r.split("|")) for r in reader(subst_for_day(panels[12]["targets"][0]["rawSql"], day)).splitlines() if r]
p13_rows = [tuple(r.split("|")) for r in reader(subst_for_day(panels[13]["targets"][0]["rawSql"], day)).splitlines() if r]

fn_cohort = int(reader(f"SELECT cohort_size FROM get_daily_junior_it_cohort_summary(DATE '{day}');\n").strip())
fn_tech_rows = [
    tuple(r.split("|"))
    for r in reader(f"SELECT tech_name, mention_count FROM get_daily_junior_it_tech_counts(DATE '{day}') LIMIT 20;\n").splitlines()
    if r
]

if not (p1_count == p3_count == fn_cohort):
    sys.exit(f"Cohort parity mismatch on {day}: Panel1={p1_count}, Panel3={p3_count}, fn={fn_cohort}")
if p12_rows != fn_tech_rows or p13_rows != fn_tech_rows:
    sys.exit(f"Tech count parity mismatch on {day}:\nPanel12={p12_rows}\nPanel13={p13_rows}\nfn={fn_tech_rows}")

print(f"Grafana parity verified on {day} under grafana_reader: cohort_size={fn_cohort}, top20_techs={len(fn_tech_rows)} matched identically.")
PY
pass "Grafana Role Domain filter & exact numerical parity verified as grafana_reader"

echo "ALL JUNIOR IT COHORT VERIFICATION CHECKS PASSED."
