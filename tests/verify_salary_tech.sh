#!/usr/bin/env bash
# Issue #7: salary normalization, expanded technology dictionary with discovery, company name
# cleanup, and the salary dashboard, verified against the live local stack.
# Every synthetic fixture runs inside BEGIN ... ROLLBACK: no data is left behind.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; exit 1; }

psql_owner() { docker exec -i -e PGOPTIONS="-c client_min_messages=warning" jobs-db psql -v ON_ERROR_STOP=1 -q -U jobs -d jobs "$@"; }

echo "=== 0. Apply idempotent schema (recomputes derived columns only where they changed) ==="
psql_owner < postgres/init/02-schema.sql >/dev/null
pass "02-schema.sql applied idempotently"

echo "=== 1. Seam: derive_job_salary(raw_min, raw_max, raw_currency, raw_period, clean_desc) ==="
psql_owner <<'SQL'
BEGIN;
-- Round, test-owned rates so every expected EUR value below is an independent literal.
INSERT INTO currency_rates (currency, eur_per_unit, as_of) VALUES
    ('EUR', 1.0, DATE '2026-01-01'), ('USD', 0.9, DATE '2026-01-01'), ('GBP', 1.2, DATE '2026-01-01'),
    ('CAD', 0.7, DATE '2026-01-01'), ('SEK', 0.1, DATE '2026-01-01')
ON CONFLICT (currency) DO UPDATE SET eur_per_unit = EXCLUDED.eur_per_unit;
DELETE FROM currency_rates WHERE currency = 'XYZ';

CREATE TEMP TABLE salary_cases (
    label TEXT, raw_min NUMERIC, raw_max NUMERIC, raw_currency TEXT, raw_period TEXT, descr TEXT,
    want_min NUMERIC, want_max NUMERIC, want_currency TEXT, want_period TEXT, want_source TEXT,
    want_eur_min INTEGER, want_eur_max INTEGER
);
INSERT INTO salary_cases VALUES
    -- api_native: structured source fields win and are normalized to annual EUR.
    ('jobicy yearly GBP',      56100, 68000, 'GBP', 'yearly',          '', 56100, 68000, 'GBP', 'year', 'api_native', 67320, 81600),
    ('himalayas hourly USD',   8, 65, 'USD', 'hourly',                 '', 8, 65, 'USD', 'hour', 'api_native', 14976, 121680),
    ('lever per-year-salary',  75645, 94556, 'USD', 'per-year-salary', '', 75645, 94556, 'USD', 'year', 'api_native', 68081, 85100),
    ('native monthly EUR',     4000, 5000, 'eur', 'monthly',           '', 4000, 5000, 'EUR', 'month', 'api_native', 48000, 60000),
    ('native min only',        60000, NULL, 'EUR', 'yearly',           '', 60000, 60000, 'EUR', 'year', 'api_native', 60000, 60000),
    ('native min > max',       80000, 60000, 'EUR', 'yearly',          '', 60000, 80000, 'EUR', 'year', 'api_native', 60000, 80000),
    -- Italian "stipendio" is a salary word, not a stipend; a range start is never read as a single amount.
    ('italian stipendio',      NULL, NULL, NULL, NULL, 'Stipendio: 35.000 - 45.000 € lordi annui.', 35000, 45000, 'EUR', 'year', 'text_regex', 35000, 45000),
    ('range not truncated',    NULL, NULL, NULL, NULL, 'Base salary plus bonus and equity: $100,000 - $120,000.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    -- Working hours after the amount are not the pay period ("based on 40 hours per week").
    ('workload not a period',  NULL, NULL, NULL, NULL, 'Benefits: a monthly gross salary between € 8.000 and € 13.000 based on 40 hours per week; 8% holiday allowance.', 8000, 13000, 'EUR', 'month', 'text_regex', 96000, 156000),
    ('native unknown currency',50000, 60000, 'XYZ', 'yearly',          '', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('native implausible',     5, 5, 'USD', 'yearly',                  '', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('native beats text',      50000, 60000, 'EUR', 'yearly',
        'United States Salary Range $85,200 - $144,000 USD', 50000, 60000, 'EUR', 'year', 'api_native', 50000, 60000),
    -- text_regex: explicit ranges in cleaned descriptions.
    ('gitlab range',           NULL, NULL, NULL, NULL,
        'Bonus targeted at up to 100% of base. United States Salary Range $85,200 - $144,000 USD How GitLab Supports Full-Time Team Members',
        85200, 144000, 'USD', 'year', 'text_regex', 76680, 129600),
    ('annual base range',      NULL, NULL, NULL, NULL,
        'The annual base salary range for this role is $180,000 - $250,000. Compensation is based on factors.',
        180000, 250000, 'USD', 'year', 'text_regex', 162000, 225000),
    ('german suffix EUR',      NULL, NULL, NULL, NULL, 'Gehalt: 60.000 - 80.000 EUR brutto/Jahr, 30 Tage Urlaub.',
        60000, 80000, 'EUR', 'year', 'text_regex', 60000, 80000),
    ('gbp k per annum',        NULL, NULL, NULL, NULL, 'We offer £50k–£70k per annum plus benefits.',
        50000, 70000, 'GBP', 'year', 'text_regex', 60000, 84000),
    ('euro monthly german',    NULL, NULL, NULL, NULL, 'Vergütung: €4.000 – €5.000 brutto pro Monat.',
        4000, 5000, 'EUR', 'month', 'text_regex', 48000, 60000),
    ('usd hourly',             NULL, NULL, NULL, NULL, 'Contract rate of $40 - $60 per hour, fully remote.',
        40, 60, 'USD', 'hour', 'text_regex', 74880, 112320),
    ('cad symbol',             NULL, NULL, NULL, NULL, 'Base pay: CA$120,000 - CA$150,000 annually.',
        120000, 150000, 'CAD', 'year', 'text_regex', 84000, 105000),
    ('swedish kr monthly',     NULL, NULL, NULL, NULL, 'Lön: 35 000 - 45 000 kr per månad enligt avtal.',
        35000, 45000, 'SEK', 'month', 'text_regex', 42000, 54000),
    ('decimal k',              NULL, NULL, NULL, NULL, 'Salary band $85.5k - $100k depending on level.',
        85500, 100000, 'USD', 'year', 'text_regex', 76950, 90000),
    ('between and',            NULL, NULL, NULL, NULL, 'Pay is between $90,000 and $110,000 annually.',
        90000, 110000, 'USD', 'year', 'text_regex', 81000, 99000),
    ('no period, magnitude',   NULL, NULL, NULL, NULL, 'Compensation €45,000 - €55,000 plus bonus and equity.',
        45000, 55000, 'EUR', 'year', 'text_regex', 45000, 55000),
    ('single with context',    NULL, NULL, NULL, NULL, 'Salary: €55,000 per year plus equity.',
        55000, 55000, 'EUR', 'year', 'text_regex', 55000, 55000),
    ('skip funding then range',NULL, NULL, NULL, NULL,
        'Backed by $20 - $30 million in funding. The salary range is $100,000 - $120,000.',
        100000, 120000, 'USD', 'year', 'text_regex', 90000, 108000),
    ('wide hourly range',      NULL, NULL, NULL, NULL, 'We offer a pay range of $8 to $65 per hour, with the exact rate determined by skills.',
        8, 65, 'USD', 'hour', 'text_regex', 14976, 121680),
    ('dash-to-dash range',     NULL, NULL, NULL, NULL, 'We offer a pay range of $6-to- $65 per hour, with the exact rate determined by skills.',
        6, 65, 'USD', 'hour', 'text_regex', 11232, 121680),
    ('unicode spaces/hyphens', NULL, NULL, NULL, NULL, 'We offer a pay range of $8‑to‑$65 per hour and $6-to- $65 elsewhere.',
        8, 65, 'USD', 'hour', 'text_regex', 14976, 121680),
    ('shared k suffix',        NULL, NULL, NULL, NULL, 'The role Estimated Base Salary: $70-80k OTE: $100 - $120k Our sales team.',
        70000, 80000, 'USD', 'year', 'text_regex', 63000, 72000),
    ('spaced thousands',       NULL, NULL, NULL, NULL, 'The United States base range for this position is $ 94, 584- $ 135, 121, plus equity.',
        94584, 135121, 'USD', 'year', 'text_regex', 85126, 121609),
    -- False friends: never a salary.
    ('funding range',          NULL, NULL, NULL, NULL, 'We are backed by $20 - $30 million in funding from top VCs.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('raised single',          NULL, NULL, NULL, NULL, 'We raised $50,000,000 in our Series B round.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('signing bonus',          NULL, NULL, NULL, NULL, 'Plus a $10,000 - $20,000 signing bonus for the right person.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('stock options',          NULL, NULL, NULL, NULL, 'Stock options worth $40,000 - $80,000 vest over four years.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('401k',                   NULL, NULL, NULL, NULL, '401(k) with 4% match and a 401k plan for everyone.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('revenue single',         NULL, NULL, NULL, NULL, 'Our revenue grew to €55,000 last month.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('learning budget',        NULL, NULL, NULL, NULL, 'Annual learning budget of €1,000 - €2,000 per person.', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
    ('no salary',              NULL, NULL, NULL, NULL, 'Build reliable services in Go and PostgreSQL.', NULL, NULL, NULL, NULL, NULL, NULL, NULL);

DO $$
DECLARE
    r RECORD;
    v_bad TEXT := '';
BEGIN
    FOR r IN
        SELECT c.*, s.*
        FROM salary_cases c
        CROSS JOIN LATERAL derive_job_salary(c.raw_min, c.raw_max, c.raw_currency, c.raw_period, c.descr) s
    LOOP
        IF (r.salary_min, r.salary_max, r.salary_currency, r.salary_period, r.salary_source, r.salary_min_eur_year, r.salary_max_eur_year)
           IS DISTINCT FROM
           (r.want_min, r.want_max, r.want_currency, r.want_period, r.want_source, r.want_eur_min, r.want_eur_max) THEN
            v_bad := v_bad || format(E'\n  %s: got (%s, %s, %s, %s, %s, %s, %s) want (%s, %s, %s, %s, %s, %s, %s)',
                r.label, r.salary_min, r.salary_max, r.salary_currency, r.salary_period, r.salary_source,
                r.salary_min_eur_year, r.salary_max_eur_year,
                r.want_min, r.want_max, r.want_currency, r.want_period, r.want_source, r.want_eur_min, r.want_eur_max);
        END IF;
    END LOOP;
    IF v_bad <> '' THEN
        RAISE EXCEPTION 'derive_job_salary mismatches:%', v_bad;
    END IF;
END
$$;
ROLLBACK;
SQL
pass "Salary extraction: native fields, multi-currency text ranges, periods, EUR normalization, false friends"

echo "=== 2. Seam: upsert_job_listings_batch / ingest_ats_board_snapshot -> salary & company columns ==="
psql_owner <<'SQL'
BEGIN;
INSERT INTO currency_rates (currency, eur_per_unit, as_of) VALUES
    ('EUR', 1.0, DATE '2026-01-01'), ('USD', 0.9, DATE '2026-01-01'), ('GBP', 1.2, DATE '2026-01-01')
ON CONFLICT (currency) DO UPDATE SET eur_per_unit = EXCLUDED.eur_per_unit;
INSERT INTO ingestion_sources (source_key, connector, board_token, display_name, attribution_text, endpoint_url, poll_interval_minutes, enabled)
VALUES ('lever:tdd-salary', 'lever', 'tddsalary', 'Lever (Salary Co)', 'Lever — test', 'https://example.invalid/lv', 30, FALSE);

DO $$
DECLARE
    v_res RECORD;
    v_bad TEXT := '';
    r RECORD;
BEGIN
    SELECT * INTO v_res FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-sal-1', 'title', 'Data Engineer',
            'company', 'Acme', 'location', 'UK', 'description', 'Build pipelines.', 'url', 'https://example.invalid/1',
            'salary_min', 56100, 'salary_max', 68000, 'salary_currency', 'GBP', 'salary_period', 'yearly'),
        jsonb_build_object('source', 'himalayas', 'source_id', 'tdd-sal-2', 'title', 'Application Scientist',
            'company', '200510503Z Thermo Fisher Scientific Pte. Ltd.', 'location', 'Singapore',
            'description', 'Lab work.', 'url', 'https://example.invalid/2',
            'salary_min', 8, 'salary_max', 65, 'salary_currency', 'USD', 'salary_period', 'hourly'),
        jsonb_build_object('source', 'himalayas', 'source_id', 'tdd-sal-3', 'title', 'Assistant CRA',
            'company', '100X Ventures Ltd', 'location', 'Singapore',
            'description', 'Clinical work.', 'url', 'https://example.invalid/3'),
        jsonb_build_object('source', 'arbeitnow', 'source_id', 'tdd-sal-4', 'title', 'Backend Engineer',
            'company', '12Build', 'location', 'Berlin',
            'description', '<p>Gehalt: 60.000 - 80.000 EUR brutto/Jahr</p>', 'url', 'https://example.invalid/4'),
        jsonb_build_object('source', 'arbeitnow', 'source_id', 'tdd-sal-5', 'title', 'Support Agent',
            'company', '1&1 Versatel', 'location', 'Berlin',
            'description', 'We raised $50,000,000 in funding.', 'url', 'https://example.invalid/5'),
        -- Malformed feed amounts: an empty string is ignored, a numeric string is accepted.
        jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-sal-6', 'title', 'Analyst',
            'company', 'Strings Inc', 'location', 'USA', 'description', 'Analyse things.', 'url', 'https://example.invalid/6',
            'salary_min', '', 'salary_max', '90000', 'salary_currency', 'USD', 'salary_period', 'yearly')
    ));
    IF v_res.inserted_count <> 6 THEN
        RAISE EXCEPTION 'expected 6 inserts, got %', v_res;
    END IF;

    PERFORM ingest_ats_board_snapshot('lever:tdd-salary', jsonb_build_array(
        jsonb_build_object('id', 'tdd-sal-lever-1', 'text', 'Data Scientist',
            'categories', jsonb_build_object('location', 'New York'), 'descriptionPlain', 'Model things.',
            'hostedUrl', 'https://example.invalid/lv1',
            'salaryRange', jsonb_build_object('min', 75645, 'max', 94556, 'currency', 'USD', 'interval', 'per-year-salary'))
    ), NULL, NULL);

    FOR r IN
        SELECT w.*, j.company, j.salary_min, j.salary_max, j.salary_currency, j.salary_period, j.salary_source,
               j.salary_min_eur_year, j.salary_max_eur_year
        FROM (VALUES
            ('tdd-sal-1', 'Acme', 56100::NUMERIC, 68000::NUMERIC, 'GBP', 'year', 'api_native', 67320, 81600),
            ('tdd-sal-2', 'Thermo Fisher Scientific Pte. Ltd.', 8, 65, 'USD', 'hour', 'api_native', 14976, 121680),
            ('tdd-sal-3', '100X Ventures Ltd', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
            ('tdd-sal-4', '12Build', 60000, 80000, 'EUR', 'year', 'text_regex', 60000, 80000),
            ('tdd-sal-5', '1&1 Versatel', NULL, NULL, NULL, NULL, NULL, NULL, NULL),
            ('tdd-sal-6', 'Strings Inc', 90000, 90000, 'USD', 'year', 'api_native', 81000, 81000),
            ('tdd-sal-lever-1', 'Salary Co', 75645, 94556, 'USD', 'year', 'api_native', 68081, 85100)
        ) AS w(id, want_company, want_min, want_max, want_cur, want_period, want_source, want_eur_min, want_eur_max)
        LEFT JOIN job_listings j ON j.source_id = w.id
    LOOP
        IF (r.company, r.salary_min, r.salary_max, r.salary_currency, r.salary_period, r.salary_source,
            r.salary_min_eur_year, r.salary_max_eur_year)
           IS DISTINCT FROM
           (r.want_company, r.want_min, r.want_max, r.want_cur, r.want_period, r.want_source, r.want_eur_min, r.want_eur_max) THEN
            v_bad := v_bad || format(E'\n  %s: got (%s, %s-%s %s/%s %s, %s-%s) want (%s, %s-%s %s/%s %s, %s-%s)', r.id,
                r.company, r.salary_min, r.salary_max, r.salary_currency, r.salary_period, r.salary_source,
                r.salary_min_eur_year, r.salary_max_eur_year,
                r.want_company, r.want_min, r.want_max, r.want_cur, r.want_period, r.want_source, r.want_eur_min, r.want_eur_max);
        END IF;
    END LOOP;
    IF v_bad <> '' THEN
        RAISE EXCEPTION 'Ingested salary/company mismatches:%', v_bad;
    END IF;

    -- Company cleanup is Compute-on-Write: a direct write is normalized too.
    UPDATE job_listings SET company = '201912345K Acme Pte. Ltd.' WHERE source = 'jobicy' AND source_id = 'tdd-sal-1';
    IF (SELECT company FROM job_listings WHERE source = 'jobicy' AND source_id = 'tdd-sal-1') <> 'Acme Pte. Ltd.' THEN
        RAISE EXCEPTION 'direct company write not normalized: %',
            (SELECT company FROM job_listings WHERE source = 'jobicy' AND source_id = 'tdd-sal-1');
    END IF;

    -- Identical re-delivery is skipped (zero MVCC churn); a changed salary is applied.
    SELECT * INTO v_res FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object('source', 'himalayas', 'source_id', 'tdd-sal-2', 'title', 'Application Scientist',
            'company', '200510503Z Thermo Fisher Scientific Pte. Ltd.', 'location', 'Singapore',
            'description', 'Lab work.', 'url', 'https://example.invalid/2',
            'salary_min', 8, 'salary_max', 65, 'salary_currency', 'USD', 'salary_period', 'hourly')));
    IF v_res.skipped_count <> 1 OR v_res.updated_count <> 0 THEN
        RAISE EXCEPTION 'identical re-delivery must be skipped, got %', v_res;
    END IF;
    SELECT * INTO v_res FROM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-sal-1', 'title', 'Data Engineer',
            'company', 'Acme', 'location', 'UK', 'description', 'Build pipelines.', 'url', 'https://example.invalid/1',
            'salary_min', 60000, 'salary_max', 70000, 'salary_currency', 'GBP', 'salary_period', 'yearly')));
    IF v_res.updated_count <> 1
       OR (SELECT salary_min_eur_year FROM job_listings WHERE source = 'jobicy' AND source_id = 'tdd-sal-1') <> 72000 THEN
        RAISE EXCEPTION 'changed salary must be applied, got % / %', v_res,
            (SELECT salary_min_eur_year FROM job_listings WHERE source = 'jobicy' AND source_id = 'tdd-sal-1');
    END IF;
END
$$;
ROLLBACK;
SQL
if [ "$(psql_owner -At -c "SELECT COUNT(*) FROM job_listings WHERE source_id LIKE 'tdd-sal-%'")" != "0" ]; then
    fail "Synthetic salary fixtures leaked into job_listings"
fi
pass "Ingestion: native Jobicy/Himalayas/Lever salaries, text salaries, registry prefixes stripped, zero churn"

echo "=== 3. Seam: tech_dictionary (positive / negative phrase per new entry) and v_tech_candidates ==="
psql_owner <<'SQL'
BEGIN;
CREATE TEMP TABLE tech_cases (tech TEXT, positive TEXT, negative TEXT);
INSERT INTO tech_cases VALUES
    ('Elixir', 'Services written in Elixir and Phoenix.', 'A magic elixir for growth.'),
    ('Haskell', 'Functional programming in Haskell.', 'Strong functional programming skills.'),
    ('Dart', 'Mobile apps written in Dart.', 'Throw a dart at the board.'),
    ('Objective-C', 'Maintain legacy Objective-C code.', 'Clear objectives for the team.'),
    ('MATLAB', 'Signal processing in MATLAB.', 'Strong math and lab background.'),
    ('VBA', 'Automate reports with VBA macros.', 'Join the VBAC team.'),
    ('Solidity', 'Smart contracts in Solidity.', 'Show solidarity with the team.'),
    ('Clojure', 'Backend services in Clojure.', 'Closure of the deal.'),
    ('Lua', 'Game scripting in Lua.', 'Visit Luanda next year.'),
    ('Perl', 'Maintain legacy Perl scripts.', 'A pearl of wisdom.'),
    ('R', 'Statistical analysis in R and Python.', 'Own the R&D budget and the P&L.'),
    ('Next.js', 'Frontend in Next.js.', 'The next job you take.'),
    ('Svelte', 'UI built with SvelteKit.', 'A sleek and modern office.'),
    ('Express.js', 'APIs on Express.js.', 'Express your ideas clearly.'),
    ('NestJS', 'Backend in NestJS.', 'Build your nest egg.'),
    ('Flask', 'Microservices in Flask.', 'Bring a bottle and a flashlight.'),
    ('Laravel', 'PHP with Laravel.', 'A travel budget is included.'),
    ('Symfony', 'PHP with Symfony.', 'A symphony of ideas.'),
    ('Hibernate', 'Java persistence with Hibernate.', 'Bears hibernate in winter.'),
    ('Flutter', 'Cross-platform apps in Flutter.', 'Butterflies fly by.'),
    ('React Native', 'Mobile apps in React Native.', 'React quickly to change.'),
    ('Tailwind CSS', 'Styling with Tailwind CSS.', 'Strong market tailwinds this year.'),
    ('Redux', 'State management with Redux.', 'Reduce operational costs.'),
    ('jQuery', 'Legacy jQuery widgets.', 'Query the database.'),
    ('WordPress', 'Build themes for WordPress.', 'Word of mouth and press coverage.'),
    ('HTML', 'Semantic HTML and accessibility.', 'Write hypertext documents.'),
    ('CSS', 'Modern CSS layouts.', 'Customer success matters.'),
    ('Vite', 'Frontend bundled with Vite.', 'Il faut aller vite.'),
    ('Webpack', 'Custom Webpack configuration.', 'Web packaging design.'),
    ('iOS', 'Native iOS development.', 'Send your bios and portfolios.'),
    ('Android', 'Native Android development.', 'Robots in science fiction.'),
    ('BigQuery', 'Analytics on BigQuery.', 'A big question for us.'),
    ('Databricks', 'Lakehouse on Databricks.', 'Data, bricks and mortar.'),
    ('Airflow', 'Orchestrate pipelines with Airflow.', 'Improve the air flow in the office.'),
    ('Redshift', 'Warehouse on Redshift.', 'A red shift in the sky.'),
    ('ClickHouse', 'Real-time analytics on ClickHouse.', 'Click the house icon.'),
    ('Flink', 'Streaming with Apache Flink.', 'Never flinch.'),
    ('Hadoop', 'Batch jobs on Hadoop.', 'Had a great opportunity.'),
    ('Trino / Presto', 'Federated queries with Trino.', 'Ci vediamo presto.'),
    ('Cassandra', 'Wide-column store Cassandra.', 'Our cassandra-like predictions.'),
    ('DynamoDB', 'Key-value store DynamoDB.', 'A dynamo of energy.'),
    ('SQL Server', 'Databases on SQL Server.', 'Server maintenance skills.'),
    ('Oracle Database', 'Tuning Oracle Database and PL/SQL.', 'Oracle is one of our customers.'),
    ('SQLite', 'Embedded SQLite storage.', 'Light snacks provided.'),
    ('Firebase', 'Mobile backend on Firebase.', 'Fire safety at the base.'),
    ('Supabase', 'Postgres hosted on Supabase.', 'A super base salary.'),
    ('Fivetran', 'Ingestion with Fivetran.', 'Five transfers per year.'),
    ('Pandas', 'Data wrangling with pandas.', 'Visit the panda enclosure.'),
    ('NumPy', 'Numerics with NumPy.', 'Numbers and pie charts.'),
    ('Tableau', 'Dashboards in Tableau.', 'Tableaux de bord clairs pour la direction.'),
    ('Power BI', 'Reports in Power BI.', 'Power big decisions.'),
    ('Looker', 'Semantic layer in Looker.', 'A good onlooker.'),
    ('Excel', 'Advanced Excel and pivot tables.', 'You excel at relationships. Excel in a fast-paced role.'),
    ('Google Analytics', 'Tracking with Google Analytics.', 'Google-level rigor in analytics.'),
    ('Vector databases', 'Embeddings stored in pgvector.', 'Vector graphics and illustrations.'),
    ('Jenkins', 'CI pipelines on Jenkins.', 'Generic insurance plan.'),
    ('GitHub Actions', 'Automate with GitHub Actions.', 'Take action on feedback.'),
    ('GitLab CI/CD', 'Pipelines on GitLab CI.', 'GitLab team members collaborate asynchronously.'),
    ('Argo CD', 'GitOps with ArgoCD.', 'Argon gas detectors.'),
    ('Pulumi', 'Infrastructure as code with Pulumi.', 'Pull many levers.'),
    ('CloudFormation', 'Stacks in CloudFormation.', 'A cloud formation over the sea.'),
    ('Puppet', 'Configuration management with Puppet.', 'Not a puppet manager.'),
    ('OpenShift', 'Containers on OpenShift.', 'An open shift schedule.'),
    ('Nginx', 'Reverse proxy with Nginx.', 'Engine design.'),
    ('Istio', 'Service mesh with Istio.', 'Histology lab work.'),
    ('Cloudflare', 'Edge network on Cloudflare.', 'Cloud flares in the sky.'),
    ('Vercel', 'Deploy on Vercel.', 'Visit Vercelli.'),
    ('VMware', 'Virtualization on VMware.', 'A large warehouse.'),
    ('Active Directory', 'Identity in Active Directory.', 'An active list of partners.'),
    ('HashiCorp Vault', 'Secrets in HashiCorp Vault.', 'Bank vault security.'),
    ('Datadog', 'Monitoring with Datadog.', 'Data on dogs.'),
    ('Splunk', 'Logs in Splunk.', 'Splurge on lunch.'),
    ('New Relic', 'APM with New Relic.', 'A new relationship.'),
    ('OpenTelemetry', 'Tracing with OpenTelemetry.', 'Book a hotel.'),
    ('ELK / Kibana', 'Dashboards in Kibana.', 'An elk in the forest.'),
    ('Selenium', 'UI tests in Selenium.', 'A mineral-rich diet.'),
    ('Cypress', 'End-to-end tests with Cypress.', 'Pine and cypress trees.'),
    ('Playwright', 'End-to-end tests with Playwright.', 'A famous writer.'),
    ('Jest', 'Unit tests with Jest.', 'Said in jest.'),
    ('JUnit', 'Unit tests with JUnit.', 'June units shipped.'),
    ('pytest', 'Unit tests with pytest.', 'Pilot test.'),
    ('Postman', 'API testing in Postman.', 'The postman delivers mail.'),
    ('Jira', 'Track work in Jira.', 'A giraffe toy.'),
    ('Confluence', 'Document decisions in Confluence.', 'The confluence of two rivers.'),
    ('Figma', 'Design in Figma.', 'Figments of imagination.'),
    ('Slack', 'Communicate on Slack.', 'Cut people some slack.'),
    ('Notion', 'Docs in Notion.', 'The notion of quality.'),
    ('Miro', 'Workshops on Miro boards.', 'Mirror the customer.'),
    ('Asana', 'Projects tracked in Asana.', 'Daily yoga asanas.'),
    ('Airtable', 'Ops base in Airtable.', 'Air hockey table.'),
    ('Zapier', 'Automations with Zapier.', 'Happier teams.'),
    ('Workato', 'Integrations with Workato.', 'Work at our office.'),
    ('Adobe Creative Cloud', 'Assets in Photoshop and InDesign.', 'Senior Illustrator for children books.'),
    ('Microsoft 365', 'Daily use of Microsoft Office.', 'Our Milan office.'),
    ('Google Workspace', 'Collaboration in Google Workspace.', 'A quiet workspace.'),
    ('Zoom', 'Meetings on Zoom.', 'Zoom in on the details.'),
    ('DocuSign', 'Contracts via DocuSign.', 'Document sign-off.'),
    ('HubSpot', 'CRM in HubSpot.', 'A hotspot on the map.'),
    ('Workday', 'HRIS in Workday.', 'Workday schedule is flexible.'),
    ('Zendesk', 'Support in Zendesk.', 'A standing desk.'),
    ('NetSuite', 'ERP on NetSuite.', 'A full suite of benefits.'),
    ('Marketo', 'Campaigns in Marketo.', 'Market opportunities.'),
    ('ServiceNow', 'ITSM on ServiceNow.', 'Service today.'),
    ('Gainsight', 'Customer health in Gainsight.', 'Keep sight of goals.'),
    ('Gong', 'Call reviews in Gong.', 'Ring the gong.'),
    ('Clari', 'Forecasting in Clari.', 'Clarity of thought.'),
    ('Salesloft', 'Cadences in Salesloft.', 'A loft office.'),
    ('Outreach.io', 'Sequences in Outreach.io.', 'Community outreach.'),
    ('LinkedIn Sales Navigator', 'Prospecting with LinkedIn Sales Navigator.', 'Navigate sales cycles.'),
    ('Intercom', 'Support chat in Intercom.', 'The intercom buzzes.'),
    ('Shopify', 'Storefront on Shopify.', 'Shop for groceries.'),
    ('Stripe', 'Payments via Stripe.', 'Stripes on the logo.'),
    ('PyTorch', 'Training models in PyTorch.', 'A torch light.'),
    ('TensorFlow', 'Models in TensorFlow.', 'Tension flows.'),
    ('LangChain', 'Agents built with LangChain.', 'Language and chain of command.'),
    ('Hugging Face', 'Models from Hugging Face.', 'A smiling face.'),
    ('OpenAI / ChatGPT', 'Integrate the OpenAI API and ChatGPT.', 'An open, AI-driven roadmap.'),
    ('Claude', 'Daily use of Claude Code for reviews.', 'Claudette joined the team.'),
    ('Gemini', 'Prototype with Gemini models.', 'The Geminid meteor shower.'),
    ('Cursor', 'AI pair programming in Cursor.', 'Move the cursor over the menu.'),
    ('GitHub Copilot', 'Productivity with GitHub Copilot.', 'A licensed pilot.'),
    ('RAG', 'Build RAG pipelines.', 'Report the RAG status weekly.'),
    ('MCP', 'Expose tools via MCP servers.', 'A strong MCPS team.'),
    ('MLflow', 'Experiment tracking with MLflow.', 'Work flows smoothly.'),
    ('Kubeflow', 'Pipelines on Kubeflow.', 'Cash flow.'),
    ('Vertex AI', 'Training on Vertex AI.', 'Graph vertex analysis.'),
    ('SageMaker', 'Training on SageMaker.', 'Sage advice.'),
    ('scikit-learn', 'Classical ML with scikit-learn.', 'A skill to learn.'),
    ('Keras', 'Models in Keras.', 'Beauty products.'),
    ('CUDA', 'GPU kernels in CUDA.', 'Barracuda fishing.'),
    ('OpenCV', 'Vision pipelines in OpenCV.', 'Send an open CV.'),
    ('REST APIs', 'Design REST APIs and RESTful services.', 'The REST OF THE TEAM. Rest assured we care.'),
    ('gRPC', 'Services over gRPC.', 'A group call.'),
    ('OAuth / OIDC', 'Auth with OAuth 2.0.', 'Oath of office.'),
    ('WebSockets', 'Realtime via WebSockets.', 'Web sockets for lamps.'),
    ('Protobuf', 'Schemas in Protobuf.', 'A security protocol.'),
    ('SIEM', 'Detection rules in the SIEM.', 'Siemens partnership.'),
    ('Okta', 'SSO with Okta.', 'Octave notes.'),
    ('CrowdStrike', 'EDR via CrowdStrike.', 'Teams strike back.'),
    ('Wireshark', 'Packet analysis in Wireshark.', 'A wire and a shark.'),
    ('AutoCAD', 'Drawings in AutoCAD.', 'Auto parts.'),
    ('SolidWorks', 'Parts designed in SolidWorks.', 'Solid works of art.'),
    ('PLC', 'PLC programming for production lines.', 'A PLCs-free plant.'),
    ('ROS', 'Robotics software in ROS2.', 'Prosperity and roses.')
;
DO $$
DECLARE
    v_bad TEXT := '';
    v_n INTEGER;
    r RECORD;
BEGIN
    SELECT COUNT(*) INTO v_n FROM tech_dictionary WHERE enabled;
    IF v_n < 150 THEN
        RAISE EXCEPTION 'tech_dictionary has only % enabled entries (want >= 150)', v_n;
    END IF;
    SELECT string_agg(c.tech, ', ') INTO v_bad FROM tech_cases c
    WHERE NOT EXISTS (SELECT 1 FROM tech_dictionary d WHERE d.tech_name = c.tech AND d.enabled);
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'Missing dictionary entries: %', v_bad;
    END IF;

    -- Every phrase goes through the real ingestion path (trigger -> job_technologies).
    PERFORM upsert_job_listings_batch((
        SELECT jsonb_agg(jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-tech-' || k || '-' || md5(c.tech),
            'title', 'Specialist', 'company', 'Fixture Co', 'location', 'Remote',
            'description', CASE k WHEN 'pos' THEN c.positive ELSE c.negative END,
            'url', 'https://example.invalid/' || k || md5(c.tech)))
        FROM tech_cases c CROSS JOIN (VALUES ('pos'), ('neg')) AS kinds(k)));

    v_bad := '';
    FOR r IN
        SELECT c.tech, c.positive, c.negative,
               EXISTS (SELECT 1 FROM job_technologies t WHERE t.source = 'jobicy'
                       AND t.source_id = 'tdd-tech-pos-' || md5(c.tech) AND t.tech_name = c.tech) AS pos_hit,
               EXISTS (SELECT 1 FROM job_technologies t WHERE t.source = 'jobicy'
                       AND t.source_id = 'tdd-tech-neg-' || md5(c.tech) AND t.tech_name = c.tech) AS neg_hit
        FROM tech_cases c
    LOOP
        IF NOT r.pos_hit THEN
            v_bad := v_bad || format(E'\n  %s missed in: %s', r.tech, r.positive);
        END IF;
        IF r.neg_hit THEN
            v_bad := v_bad || format(E'\n  %s false positive in: %s', r.tech, r.negative);
        END IF;
    END LOOP;
    IF v_bad <> '' THEN
        RAISE EXCEPTION 'Technology matching errors:%', v_bad;
    END IF;

    -- Discovery: terms listed in skill contexts that the dictionary does not know yet,
    -- surfaced once they appear in at least 3 active listings.
    PERFORM upsert_job_listings_batch(jsonb_build_array(
        jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-disc-1', 'title', 'Platform Engineer', 'company', 'Disc A',
            'description', 'You have experience with Foobarly, Kubernetes and Zigzag Studio. Nice office.', 'url', 'https://example.invalid/d1'),
        jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-disc-2', 'title', 'Backend Engineer', 'company', 'Disc B',
            'description', 'Knowledge of Foobarly, Terraform and Next.js is a plus.', 'url', 'https://example.invalid/d2'),
        jsonb_build_object('source', 'jobicy', 'source_id', 'tdd-disc-3', 'title', 'Data Engineer', 'company', 'Disc C',
            'description', 'Our tech stack includes Foobarly / C++ (and Kafka).', 'url', 'https://example.invalid/d3')));

    IF NOT EXISTS (SELECT 1 FROM v_tech_candidates WHERE term = 'Foobarly' AND listing_count = 3 AND company_count = 3) THEN
        RAISE EXCEPTION 'Foobarly (3 listings, 3 companies) must be a candidate, got %',
            (SELECT row_to_json(v) FROM v_tech_candidates v WHERE term = 'Foobarly');
    END IF;
    SELECT string_agg(term, ', ') INTO v_bad FROM v_tech_candidates
    WHERE term IN ('Kubernetes', 'Terraform', 'Kafka', 'C++', 'C+', 'Next', 'Next.js', 'Zigzag Studio');
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'Known or rare terms leaked into candidates: %', v_bad;
    END IF;
    IF (SELECT skill_terms FROM job_listings WHERE source = 'jobicy' AND source_id = 'tdd-disc-1')
       IS DISTINCT FROM ARRAY['Foobarly', 'Kubernetes', 'Zigzag Studio'] THEN
        RAISE EXCEPTION 'skill_terms of tdd-disc-1: %',
            (SELECT skill_terms FROM job_listings WHERE source = 'jobicy' AND source_id = 'tdd-disc-1');
    END IF;

    -- Promoting a candidate: one INSERT tags the existing listings and removes it from the candidates.
    INSERT INTO tech_dictionary (tech_name, category, match_regex)
    VALUES ('Foobarly', 'Data & DB', '(^|[^[:alnum:]_])foobarly([^[:alnum:]_]|$)');
    IF EXISTS (SELECT 1 FROM v_tech_candidates WHERE term = 'Foobarly')
       OR (SELECT COUNT(*) FROM job_technologies WHERE tech_name = 'Foobarly') <> 3 THEN
        RAISE EXCEPTION 'Promoting Foobarly must tag 3 listings and drop the candidate';
    END IF;
END
$$;
ROLLBACK;
SQL
if [ "$(psql_owner -At -c "SELECT COUNT(*) FROM job_listings WHERE source_id LIKE 'tdd-tech-%' OR source_id LIKE 'tdd-disc-%'")" != "0" ]; then
    fail "Synthetic technology fixtures leaked into job_listings"
fi
pass "Technologies: >= 150 dictionary entries, positive/negative phrases, discovery candidates and promotion"

echo "=== 4. Live audit (read-only): salary coverage & plausibility, company cleanup, discovery ==="
psql_owner -c "SELECT source, COUNT(*) AS active, COUNT(*) FILTER (WHERE salary_source = 'api_native') AS api_native,
    COUNT(*) FILTER (WHERE salary_source = 'text_regex') AS text_regex,
    round(100.0 * COUNT(salary_source) / COUNT(*), 1) AS coverage_pct,
    percentile_cont(0.5) WITHIN GROUP (ORDER BY (salary_min_eur_year + salary_max_eur_year) / 2) AS median_eur_year
FROM job_listings WHERE removed IS FALSE GROUP BY source ORDER BY source;"
psql_owner <<'SQL'
BEGIN READ ONLY;
DO $$
DECLARE
    v_n INTEGER;
    v_sample TEXT;
    v_started TIMESTAMPTZ;
BEGIN
    -- Native salary fields reach the table for both feeds that publish them.
    SELECT string_agg(s, ', ') INTO v_sample FROM unnest(ARRAY['jobicy', 'himalayas']) s
    WHERE NOT EXISTS (SELECT 1 FROM job_listings WHERE source = s AND salary_source = 'api_native');
    IF v_sample IS NOT NULL THEN
        RAISE EXCEPTION 'No api_native salaries from: % (run the public feeds workflow)', v_sample;
    END IF;
    SELECT COUNT(DISTINCT source) INTO v_n FROM job_listings WHERE salary_source = 'text_regex';
    IF v_n < 3 THEN
        RAISE EXCEPTION 'text_regex salaries found in only % sources', v_n;
    END IF;

    -- Stored EUR values match the current rate table (a rate edit was followed by a refresh).
    SELECT COUNT(*), string_agg(DISTINCT j.salary_currency, ', ') INTO v_n, v_sample
    FROM job_listings j LEFT JOIN currency_rates r ON r.currency = j.salary_currency
    WHERE j.salary_source IS NOT NULL
      AND (r.currency IS NULL
           OR j.salary_min_eur_year <> round(j.salary_min * (('{"year":1,"month":12,"week":52,"day":260,"hour":2080}'::jsonb)->>j.salary_period)::NUMERIC * r.eur_per_unit)
           OR j.salary_max_eur_year <> round(j.salary_max * (('{"year":1,"month":12,"week":52,"day":260,"hour":2080}'::jsonb)->>j.salary_period)::NUMERIC * r.eur_per_unit));
    IF v_n > 0 THEN
        RAISE EXCEPTION '% salaries disagree with currency_rates (currencies: %) - run SELECT refresh_job_listings_derived()', v_n, v_sample;
    END IF;

    -- Plausible medians wherever there is a meaningful sample.
    SELECT string_agg(format('%s=%s', source, med), ', ') INTO v_sample FROM (
        SELECT source, percentile_cont(0.5) WITHIN GROUP (ORDER BY (salary_min_eur_year + salary_max_eur_year) / 2) AS med
        FROM job_listings WHERE removed IS FALSE AND salary_source IS NOT NULL
        GROUP BY source HAVING COUNT(*) >= 10
    ) m WHERE med NOT BETWEEN 20000 AND 300000;
    IF v_sample IS NOT NULL THEN
        RAISE EXCEPTION 'Implausible median EUR/year salaries: %', v_sample;
    END IF;

    -- Company registry prefixes are gone.
    SELECT COUNT(*), string_agg(DISTINCT company, ' | ') INTO v_n, v_sample
    FROM job_listings WHERE company ~ '^\s*\d{3,}[A-Za-z]\s+\S';
    IF v_n > 0 THEN
        RAISE EXCEPTION '% companies still carry a registry prefix: %', v_n, left(v_sample, 300);
    END IF;

    -- Discovery is backfilled, fast, and never proposes a term the dictionary already matches.
    IF EXISTS (SELECT 1 FROM job_listings WHERE skill_terms IS NULL) THEN
        RAISE EXCEPTION 'skill_terms not backfilled';
    END IF;
    v_started := clock_timestamp();
    SELECT COUNT(*) INTO v_n FROM v_tech_candidates;
    IF clock_timestamp() - v_started > INTERVAL '5 seconds' THEN
        RAISE EXCEPTION 'v_tech_candidates too slow: %', clock_timestamp() - v_started;
    END IF;
    IF v_n = 0 THEN
        RAISE EXCEPTION 'v_tech_candidates is empty on the live corpus';
    END IF;
    SELECT string_agg(c.term, ', ') INTO v_sample FROM v_tech_candidates c JOIN tech_dictionary td
      ON td.enabled AND CASE WHEN td.case_sensitive THEN c.term ~ td.match_regex ELSE c.term ~* td.match_regex END;
    IF v_sample IS NOT NULL THEN
        RAISE EXCEPTION 'Known technologies proposed as candidates: %', v_sample;
    END IF;
END
$$;
ROLLBACK;
SQL
pass "Live audit: native + text salaries, EUR consistent with rate table, plausible medians, clean companies, discovery"

echo "=== 5. Seam: salary dashboard panels & Fascia Stipendio filter executed as grafana_reader ==="
psql_owner <<'SQL'
DO $$
DECLARE
    v_bad TEXT;
BEGIN
    -- Bands use the annual EUR midpoint; lower bounds are inclusive.
    SELECT string_agg(format('(%s,%s)->%s want %s', lo, hi, salary_band_label(lo, hi), want), '; ') INTO v_bad
    FROM (VALUES
        (NULL::INTEGER, NULL::INTEGER, 'Non dichiarato'), (20000, 39000, '< 30k'), (30000, 30000, '30k-50k'),
        (45000, 55000, '50k-80k'), (79999, 79999, '50k-80k'), (80000, 80000, '80k-120k'), (100000, 140000, '120k+')
    ) AS c(lo, hi, want)
    WHERE salary_band_label(lo, hi) IS DISTINCT FROM want;
    IF v_bad IS NOT NULL THEN
        RAISE EXCEPTION 'salary_band_label: %', v_bad;
    END IF;
END
$$;
SQL
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)
BANDS = ["Non dichiarato", "< 30k", "30k-50k", "50k-80k", "80k-120k", "120k+"]

def reader(sql):
    proc = subprocess.run(
        ["docker", "exec", "-i", "jobs-db", "sh", "-c",
         'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -At -F "|" -v ON_ERROR_STOP=1 -U grafana_reader -d jobs'],
        input=sql, text=True, capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"grafana_reader query failed: {proc.stderr}\n{sql}")
    return proc.stdout

# 5a. Fascia Stipendio: multi-value custom variable with the six bands in order.
variables = {v["name"]: v for v in dash["templating"]["list"]}
band = variables.get("salary_band")
if not band or band.get("label") != "Fascia Stipendio" or band["type"] != "custom" \
        or not band.get("multi") or not band.get("includeAll"):
    sys.exit("Missing multi-value custom variable salary_band labelled 'Fascia Stipendio'")
if [o["value"] for o in band.get("options", [])] != BANDS or [b.strip() for b in band["query"].split(",")] != BANDS:
    sys.exit(f"salary_band options must be {BANDS}, got {band.get('query')!r}")

# 5b. Salary panels exist; medians require a minimum sample; every listing panel honours the band filter.
panels = {p["id"]: p for p in dash["panels"]}
by_title = {p["title"]: p for p in dash["panels"]}
def panel(prefix):
    hits = [p for t, p in by_title.items() if t.startswith(prefix)]
    if len(hits) != 1:
        sys.exit(f"Expected exactly one panel titled {prefix!r}..., got {len(hits)}")
    return hits[0]
coverage = panel("Copertura stipendio")
median = panel("Stipendio mediano (EUR/anno)")
medians = [panel("Stipendio mediano per Seniority"), panel("Stipendio mediano per tecnologia"),
           panel("Stipendio mediano per Paese / Area")]
candidates = panel("Tecnologie candidate")
for p in medians:
    if not re.search(r"HAVING\s+COUNT\([^)]*\)\s*>=\s*5", p["targets"][0]["rawSql"]):
        sys.exit(f"Panel {p['title']!r} must require at least 5 listings per group")
if "v_tech_candidates" not in candidates["targets"][0]["rawSql"]:
    sys.exit("Candidates panel must read v_tech_candidates")
if '"Stipendio (EUR/anno)"' not in panels[14]["targets"][0]["rawSql"]:
    sys.exit("Listings table must expose a 'Stipendio (EUR/anno)' column")
unfiltered = {100, 15, candidates["id"]}
for pid, p in panels.items():
    if pid in unfiltered:
        continue
    if "salary_band IN (${salary_band:sqlstring})" not in p["targets"][0]["rawSql"]:
        sys.exit(f"Panel {pid} ({p['title']}) ignores the Fascia Stipendio filter")

# 5c. Every panel and variable query runs as grafana_reader across band combinations.
def all_values(col):
    rows = reader(f"SELECT DISTINCT {col} FROM v_job_listings_enriched ORDER BY 1;\n").splitlines()
    return [r for r in rows]
ALL = {name: all_values(name) for name in ("source", "company", "seniority", "work_mode", "seniority_source")}
ALL["salary_band"] = BANDS

def sqlstr(val):
    return "'" + val.replace("'", "''") + "'"

def substitute(sql, search="", status="active", **overrides):
    values = dict(ALL)
    values.update(overrides)
    s = sql
    for name, vals in values.items():
        s = s.replace(f"${{{name}:sqlstring}}", ",".join(sqlstr(v) for v in vals))
    s = s.replace("${search:sqlstring}", sqlstr(search)).replace("${status:sqlstring}", sqlstr(status))
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", r"\1 >= NOW() - INTERVAL '3650 days'", s)
    if "${" in s:
        sys.exit(f"Unsubstituted variable left in query:\n{s}")
    return s

queries = [v["query"] for v in dash["templating"]["list"] if v.get("type") == "query"]
queries += [p["targets"][0]["rawSql"] for p in panels.values() if p.get("targets")]
combos = [dict(), dict(salary_band=["Non dichiarato"]), dict(salary_band=["50k-80k"]),
          dict(salary_band=["120k+"], search="python"), dict(salary_band=["< 30k", "30k-50k"], status="removed"),
          dict(salary_band=["' OR '1'='1"])]
for combo in combos:
    reader("\n".join(substitute(sql, **combo) for sql in queries))
if not reader("SELECT COUNT(*) FROM currency_rates;\n").strip().isdigit():
    sys.exit("grafana_reader must be able to read the documented currency_rates table")

# 5d. The panels agree with the filter: undeclared salaries have no coverage, a band bounds the median.
def first_num(sql):
    out = reader(sql).strip().splitlines()
    return float(out[0].split("|")[-1]) if out and out[0].split("|")[-1] != "" else None
cov_all = first_num(substitute(coverage["targets"][0]["rawSql"]))
cov_none = first_num(substitute(coverage["targets"][0]["rawSql"], salary_band=["Non dichiarato"]))
med_band = first_num(substitute(median["targets"][0]["rawSql"], salary_band=["50k-80k"]))
if cov_all is None or not 0 < cov_all < 100:
    sys.exit(f"Salary coverage on real data should be strictly between 0 and 100%, got {cov_all}")
if cov_none not in (0, None):
    sys.exit(f"Coverage with only 'Non dichiarato' must be 0, got {cov_none}")
if med_band is None or not 50000 <= med_band < 80000:
    sys.exit(f"Median within band 50k-80k must lie in [50000, 80000), got {med_band}")
for p in medians + [candidates]:
    if not reader(substitute(p["targets"][0]["rawSql"])).strip():
        sys.exit(f"Panel {p['title']!r} is empty on real data")
print(f"Executed {len(queries)} queries x {len(combos)} band combinations as grafana_reader; "
      f"coverage {cov_all:.1f}%, median in 50k-80k band {med_band:.0f} EUR/year.")
PY
pass "Dashboard: Fascia Stipendio on every listing panel, salary medians with minimum sample, candidates panel"

echo "ALL SALARY & TECHNOLOGY VERIFICATION CHECKS PASSED."
