#!/usr/bin/env bash
# Issue #6: seniority cascade calibration, work-mode/geography separation, technology
# boundary rules and the full-text-search dashboard, verified against the live local stack.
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

echo "=== 1. Seam: classify_job_seniority(title, clean_desc, raw_seniority, experience_required) ==="
psql_owner <<'SQL'
BEGIN;
CREATE TEMP TABLE seniority_cases (
    label TEXT,
    title TEXT,
    descr TEXT,
    raw TEXT,
    exp_req BOOLEAN,
    want_seniority TEXT,
    want_source TEXT,
    want_years SMALLINT
) ON COMMIT DROP;

INSERT INTO seniority_cases VALUES
    -- api_native: structured source fields
    ('jobicy level junior',        'Associate, Fund Administration', '', 'Entry-Level, Junior', NULL, 'Junior / Entry',            'api_native', NULL),
    ('jobicy midweight',           'Account Manager',               '', 'Midweight',           NULL, 'Mid / Intermediate',        'api_native', NULL),
    ('jobicy senior',              'Platform Engineer',             '', 'Senior',              NULL, 'Senior',                    'api_native', NULL),
    ('himalayas entry-level',      'Business Development Rep',      '', 'Entry-level',         NULL, 'Junior / Entry',            'api_native', NULL),
    ('himalayas mid-level',        'Medical Virtual Assistant',     '', 'Mid-level',           NULL, 'Mid / Intermediate',        'api_native', NULL),
    ('jobicy any is ignored',      'Cloud Support Engineer',        '', 'Any',                 NULL, 'Not specified',           'unclassified', NULL),
    ('jobstream no experience',    'Lagerarbetare',                 '', NULL,                  FALSE, 'Junior / Entry',           'api_native', NULL),
    -- native exec levels are noisy upstream (Jobicy tags ICs as "Director"): title/years decide
    ('jobicy director on IC',      'Enterprise Account Executive',  '', 'Director',            NULL, 'Not specified',           'unclassified', NULL),
    ('jobicy director on VP',      'Vice President of Engineering', '', 'Director',            NULL, 'Manager / Director / Exec', 'title_rule', NULL),
    -- native junior contradicted by an explicit senior title never yields Junior
    ('native junior vs senior',    'Senior Backend Engineer',       '', 'Entry-Level',         NULL, 'Senior',                    'title_rule', NULL),
    ('no-exp flag vs senior',      'Senior Projektledare',          '', NULL,                  FALSE, 'Senior',                   'title_rule', NULL),
    -- title_rule: multilingual entry-level markers
    ('junior',                     'Junior Data & AI Engineer',     '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('intern',                     'AI Engineer Intern (x/f/m)',    '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('working student',            'Working Student Finance (f/m/d)', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('werkstudent',                'Werkstudent Asset Management',  '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('trainee',                    'Trainee Software Developer',    '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('graduate',                   'Analytics - Future Leaders Graduate Program', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('new grad',                   'Software Engineer, New Grad 2027', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('apprentice',                 'IT Apprentice',                 '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('ausbildung',                 'Ausbildung Fachinformatiker (m/w/d)', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('stagiaire',                  'Stagiaire Marketing Digital',   '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('stage (fr internship)',      'Stage - Business Data Analyst (x/f/m)', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('early career',               'Early Career Software Engineer', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('praktikum',                  'Medical Research & Content Marketing (m/w/d) Praktikum', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('pflichtpraktikum',           'Social Media & Content Creation Pflichtpraktikum', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('praktikant*in',              'Praktikant*in Brand & Product Marketing (m/w/d)', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('werkstudent beats manager',  'Werkstudent:in Booking Manager:in (w/m/d)', '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    ('junior project manager',     'Junior Project Manager',        '', NULL, NULL, 'Junior / Entry', 'title_rule', NULL),
    -- senior overrides and false friends never become Junior
    ('junior/senior range',        'Junior/Senior Data Engineer',   '', NULL, NULL, 'Senior', 'title_rule', NULL),
    ('associate director',         'Associate Director, Programmatic', '', NULL, NULL, 'Manager / Director / Exec', 'title_rule', NULL),
    ('associate counsel',          'Associate Counsel, Privacy',    '', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('executive assistant',        'Executive Assistant, Office of the CTO', '', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('mid-market',                 'Mid-Market Account Executive',  '', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('postgraduate',               'Postgraduate Research Fellow',  '', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('internship program manager', 'Internship Program Manager',    '', NULL, NULL, 'Manager / Director / Exec', 'title_rule', NULL),
    ('early career recruiter',     'Early Career Recruiter',        '', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('student success manager',    'Student Success Manager',       '', NULL, NULL, 'Manager / Director / Exec', 'title_rule', NULL),
    ('early-stage startup',        'Founding Engineer (Early-Stage Startup)', '', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('stage manager (theatre)',    'Stage Manager',                 '', NULL, NULL, 'Manager / Director / Exec', 'title_rule', NULL),
    ('native entry vs manager',    'Talent Acquisition Project Manager', '', 'Entry-level', NULL, 'Manager / Director / Exec', 'title_rule', NULL),
    ('native entry manager intern','Digital Sales Account Manager Intern', '', 'Entry-level', NULL, 'Junior / Entry', 'api_native', NULL),
    ('intermediate',               'Intermediate Backend Engineer, India', '', NULL, NULL, 'Mid / Intermediate', 'title_rule', NULL),
    -- years_regex: 0-1 Junior, 2-4 Mid, 5+ Senior
    ('0-1 years',                  'Customer Insights Analyst', 'You have 0-1 years of experience in analytics.', NULL, NULL, 'Junior / Entry', 'years_regex', 0),
    ('1+ year',                    'Software Engineer', 'You have at least 1 year of professional software engineering experience.', NULL, NULL, 'Junior / Entry', 'years_regex', 1),
    ('2-4 years',                  'Data Analyst', 'Requirements: 2-4 years of experience with SQL.', NULL, NULL, 'Mid / Intermediate', 'years_regex', 2),
    ('5+ years',                   'Backend Engineer', '5+ years of experience building distributed systems.', NULL, NULL, 'Senior', 'years_regex', 5),
    ('binding requirement is max', 'Backend Engineer', '5+ years of experience in Go; 1+ years of experience with Kubernetes.', NULL, NULL, 'Senior', 'years_regex', 5),
    ('apostrophe years',           'Cost Engineer', 'Minimum 10 years’ project controls experience.', NULL, NULL, 'Senior', 'years_regex', 10),
    ('experience: N+ years',       'Account Executive', 'Experience: 3+ years in B2B SaaS sales.', NULL, NULL, 'Mid / Intermediate', 'years_regex', 3),
    ('german jahre',               'Vertriebsmitarbeiter', 'Du hast mindestens 2 Jahre Berufserfahrung im Vertrieb.', NULL, NULL, 'Mid / Intermediate', 'years_regex', 2),
    ('french ans',                 'Commercial', 'Ton profil : 1 à 2 ans d''expérience dans la vente.', NULL, NULL, 'Junior / Entry', 'years_regex', 1),
    ('no experience required',     'Lagerarbetare', 'No prior experience required, full training provided.', NULL, NULL, 'Junior / Entry', 'years_regex', 0),
    -- years_regex ignores company history, minimum age and contract duration
    ('company history',            'Account Executive', 'Founded over 25 years ago, we have 20 years of experience serving banks. With over 15 years of experience in payments, Acme leads.', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('minimum age',                'Driver', 'Applicants must be 18+ years old. You must be 18 years or older with some experience.', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('contract duration',          'Consultant', 'This is a 2-year contract. 3 year fixed-term role with experience in SAP preferred.', NULL, NULL, 'Not specified', 'unclassified', NULL),
    ('age + real years',           'Driver', 'Must be 18 years of age. 3+ years of driving experience.', NULL, NULL, 'Mid / Intermediate', 'years_regex', 3),
    -- title tier beats years tier (while >= 3 years always vetoes Junior / Entry)
    ('title before years',         'Senior Analyst', '1 year of experience.', NULL, NULL, 'Senior', 'title_rule', 1),
    ('native entry vs 3+ years',   'Licensed Mental Health Counselor (LPCC)', 'Requirements: 3+ years of mental health counseling experience.', 'Entry-Level, Junior', NULL, 'Mid / Intermediate', 'years_regex', 3),
    ('junior title vs 3+ years',   'Junior Quantity Surveyor/Project Control', 'Minimum of 3 years of relevant experience.', 'Entry-level', NULL, 'Mid / Intermediate', 'years_regex', 3);

DO $$
DECLARE
    c RECORD;
    r RECORD;
    v_fail TEXT := '';
BEGIN
    FOR c IN SELECT * FROM seniority_cases LOOP
        SELECT * INTO r FROM classify_job_seniority(c.title, c.descr, c.raw, c.exp_req);
        IF r.seniority IS DISTINCT FROM c.want_seniority
           OR r.seniority_source IS DISTINCT FROM c.want_source
           OR r.min_years_experience IS DISTINCT FROM c.want_years THEN
            v_fail := v_fail || format(E'\n  %s: %L -> (%s, %s, %s) want (%s, %s, %s)',
                c.label, c.title, r.seniority, r.seniority_source, r.min_years_experience,
                c.want_seniority, c.want_source, c.want_years);
        END IF;
    END LOOP;
    IF v_fail <> '' THEN
        RAISE EXCEPTION 'classify_job_seniority mismatches:%', v_fail;
    END IF;
END
$$;
ROLLBACK;
SQL
pass "Seniority cascade calibrated: api_native, multilingual title_rule, false friends, years_regex"

echo "=== 2. Seam: upsert_job_listings_batch -> work_mode, country_or_area, job_technologies ==="
psql_owner <<'SQL'
BEGIN;
CREATE TEMP TABLE geo_cases (
    id TEXT, title TEXT, location TEXT, raw_work_mode TEXT, want_work_mode TEXT, want_country TEXT
) ON COMMIT DROP;
INSERT INTO geo_cases VALUES
    ('g01', 'Account Executive',            'Homeoffice',                     NULL,     'Remote',          'Non specificata'),
    ('g02', 'Voice Talent',                 'Remote job',                     NULL,     'Remote',          'Non specificata'),
    ('g03', 'Support Engineer',             'Remote - Europe Timezone',       NULL,     'Remote',          'Europe'),
    ('g04', 'Sales Representative',         'Anywhere in France',             NULL,     'Remote',          'France'),
    ('g05', 'Product Designer',             'London or remote within the UK', NULL,     'Remote',          'London'),
    ('g06', 'Office Coordinator',           'Munich Office',                  NULL,     'Not specified', 'Munich'),
    ('g07', 'Research Scientist',           'Oxford HQ',                      NULL,     'Not specified', 'Oxford'),
    ('g08', 'Partnerships Lead',            'New York, NY',                   NULL,     'Not specified', 'United States'),
    ('g09', 'Backend Engineer',             'San Francisco, CA',              NULL,     'Not specified', 'United States'),
    ('g10', 'Data Engineer',                'Eindhoven (hybrid)',             NULL,     'Hybrid',          'Eindhoven'),
    ('g11', 'Account Manager',              'France (Remote)',                NULL,     'Remote',          'France'),
    ('g12', 'Solutions Engineer',           'Remote, UAE',                    NULL,     'Remote',          'United Arab Emirates'),
    ('g13', 'Customer Success',             'London I UK Remote',             NULL,     'Remote',          'United Kingdom'),
    ('g14', 'Backend Engineer (Hybrid)',    'Berlin, Germany',                NULL,     'Hybrid',          'Germany'),
    ('g15', 'Store Associate',              'Paris',                          'onsite', 'Onsite',          'Paris'),
    ('g16', 'Chargé de clientèle',          'Lyon (télétravail)',             NULL,     'Remote',          'Lyon'),
    ('g17', 'Regional Manager',             'Remote, KSA',                    NULL,     'Remote',          'Saudi Arabia'),
    ('g18', 'Platform Engineer',            'Tel Aviv, IL',                   NULL,     'Not specified', 'IL'),
    ('g19', 'Platform Engineer',            'Milano, MI',                     NULL,     'Not specified', 'MI'),
    ('g20', 'Support Engineer',             'WFH',                            NULL,     'Remote',          'Non specificata'),
    ('g21', 'Support Engineer',             'Distributed - Europe',           NULL,     'Remote',          'Europe'),
    ('g22', 'Support Engineer',             'Remoteville, Hybridshire',       NULL,     'Not specified', 'Hybridshire'),
    ('g23', 'Support Engineer',             'Seattle, WA',                    NULL,     'Not specified', 'United States');

CREATE TEMP TABLE tech_cases (
    id TEXT, title TEXT, descr TEXT, want TEXT[]
) ON COMMIT DROP;
INSERT INTO tech_cases VALUES
    ('t01', 'Account Director', 'Go beyond what is expected. Go ahead, apply anyway! Go deep with customers. We are a go-to destination. Recommend Go / No-Go decisions and go live faster.', ARRAY[]::TEXT[]),
    ('t02', 'Backend Engineer', 'We primarily use Go, TypeScript and Python. Golang services everywhere.', ARRAY['Go', 'Python', 'TypeScript']),
    ('t03', 'Head of Product', 'You will be at the helm of innovation and take the helm of strategy.', ARRAY[]::TEXT[]),
    ('t04', 'Platform Engineer', 'Ship Helm charts on Kubernetes.', ARRAY['Helm', 'Kubernetes']),
    ('t05', 'Robotics Engineer', 'The drone must be ready to react to terrain variations.', ARRAY[]::TEXT[]),
    ('t06', 'Frontend Engineer', 'Build UIs with React and Next.js.', ARRAY['Next.js', 'React']),
    ('t07', 'Payments Lead', 'Design and build new banking rails, payment rails and bank rails with partner rails.', ARRAY[]::TEXT[]),
    ('t08', 'Backend Engineer', 'Work in our Ruby on Rails monolith and GitLab Rails; Ruby/Rails experience.', ARRAY['Ruby', 'Ruby on Rails']),
    ('t09', 'Marketing Manager', 'Your contributions spark real impact and spark creativity.', ARRAY[]::TEXT[]),
    ('t10', 'Data Engineer', 'Pipelines on Apache Spark and PySpark.', ARRAY['Spark']),
    ('t11', 'Clinical Research Associate', 'Follow SOPs and principles of ICH-GCP and regulatory guidelines (ie, ICH, FDA, GCP).', ARRAY[]::TEXT[]),
    ('t12', 'Cloud Engineer', 'Run services on Google Cloud Platform (GCP).', ARRAY['GCP']),
    ('t13', 'Legal Counsel', 'What you will bring: LLB, LLM or an equivalent law degree.', ARRAY[]::TEXT[]),
    ('t14', 'ML Engineer', 'Fine-tune LLMs for production.', ARRAY['AI / LLM']),
    ('t15', 'Fullstack Engineer', 'Java and JavaScript on PostgreSQL, hosted on GitLab. Java, Java, Java.', ARRAY['Java', 'JavaScript', 'PostgreSQL']),
    ('t16', 'Account Executive', 'Trusted by customers including Snowflake, Salesforce and Shopify.', ARRAY[]::TEXT[]),
    ('t17', 'Analytics Engineer', 'Model data in Snowflake and sync with Salesforce.', ARRAY['Salesforce', 'Snowflake']),
    ('t18', 'Account Executive', 'Customers, including Anthropic, Bloomberg, NVIDIA, Microsoft, and Salesforce, rely on Grafana Labs.', ARRAY['Grafana']),
    ('t19', 'Ops Manager', 'Join Vinted Go to scale parcel lockers ahead of the Go-Live.', ARRAY[]::TEXT[]),
    ('t20', 'Partner Manager', 'Following SAP''s recent strategic investment we are growing fast.', ARRAY[]::TEXT[]),
    ('t21', 'ERP Consultant', 'Implement SAP S/4HANA and write services in Go.', ARRAY['Go', 'SAP']);

DO $$
DECLARE
    c RECORD;
    r RECORD;
    v_got TEXT[];
    v_fail TEXT := '';
    v_dupes INTEGER;
BEGIN
    PERFORM upsert_job_listings_batch((
        SELECT jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
            'source', 'arbeitnow', 'source_id', 'tdd-calib-' || g.id, 'title', g.title,
            'company', 'TDD Calibration', 'location', g.location, 'description', 'Fixture.',
            'url', 'https://example.invalid/' || g.id, 'work_mode', g.raw_work_mode)))
        FROM geo_cases g
    ));
    PERFORM upsert_job_listings_batch((
        SELECT jsonb_agg(jsonb_build_object(
            'source', 'arbeitnow', 'source_id', 'tdd-calib-' || t.id, 'title', t.title,
            'company', 'TDD Calibration', 'location', 'Berlin, Germany', 'description', t.descr,
            'url', 'https://example.invalid/' || t.id))
        FROM tech_cases t
    ));

    FOR c IN SELECT * FROM geo_cases LOOP
        SELECT work_mode, country_or_area INTO r
        FROM job_listings WHERE source = 'arbeitnow' AND source_id = 'tdd-calib-' || c.id;
        IF r.work_mode IS DISTINCT FROM c.want_work_mode OR r.country_or_area IS DISTINCT FROM c.want_country THEN
            v_fail := v_fail || format(E'\n  geo %s: %L -> (%s, %s) want (%s, %s)',
                c.id, c.location, r.work_mode, r.country_or_area, c.want_work_mode, c.want_country);
        END IF;
    END LOOP;

    FOR c IN SELECT * FROM tech_cases LOOP
        SELECT COALESCE(array_agg(tech_name ORDER BY tech_name), ARRAY[]::TEXT[]) INTO v_got
        FROM job_technologies WHERE source = 'arbeitnow' AND source_id = 'tdd-calib-' || c.id;
        IF v_got IS DISTINCT FROM (SELECT COALESCE(array_agg(x ORDER BY x), ARRAY[]::TEXT[]) FROM unnest(c.want) x) THEN
            v_fail := v_fail || format(E'\n  tech %s: got %s want %s', c.id, v_got, c.want);
        END IF;
    END LOOP;

    SELECT COUNT(*) INTO v_dupes FROM (
        SELECT 1 FROM job_technologies WHERE source_id LIKE 'tdd-calib-%'
        GROUP BY source, source_id, tech_name HAVING COUNT(*) > 1
    ) d;
    IF v_dupes > 0 THEN
        v_fail := v_fail || format(E'\n  %s duplicate technology matches per listing', v_dupes);
    END IF;

    IF v_fail <> '' THEN
        RAISE EXCEPTION 'Derived row mismatches:%', v_fail;
    END IF;
END
$$;
ROLLBACK;
SQL
[ "$(psql_owner -At -c "SELECT COUNT(*) FROM job_listings WHERE source_id LIKE 'tdd-calib-%';")" = "0" ] \
    || fail "Synthetic tdd-calib fixtures leaked into job_listings"
pass "Work mode separated from geography; technology boundaries reject verb/legal/clinical false friends"

echo "=== 3. Live audit of the real multi-source corpus (read-only) ==="
psql_owner <<'SQL'
BEGIN READ ONLY;
DO $$
DECLARE
    v_n BIGINT;
    v_sources INTEGER;
    v_sample TEXT;
BEGIN
    -- 3a. Stored Compute-on-Write values match the current deterministic classifier.
    SELECT COUNT(*), string_agg(j.source || ':' || j.title, ' | ') FILTER (WHERE rn <= 5)
    INTO v_n, v_sample
    FROM (
        SELECT j.*, row_number() OVER () AS rn
        FROM job_listings j
        CROSS JOIN LATERAL classify_job_seniority(
            j.title, COALESCE(clean_job_text(COALESCE(j.description, '')), ''), j.raw_seniority, j.experience_required
        ) c
        WHERE (j.seniority, j.seniority_source, j.min_years_experience)
              IS DISTINCT FROM (c.seniority, c.seniority_source, c.min_years_experience)
    ) j;
    IF v_n > 0 THEN
        RAISE EXCEPTION '% listings carry stale seniority classification, e.g. %', v_n, v_sample;
    END IF;

    SELECT COUNT(*) INTO v_n FROM job_listings
    WHERE country_or_area IS DISTINCT FROM derive_job_country_or_area(source, location);
    IF v_n > 0 THEN
        RAISE EXCEPTION '% listings carry stale country_or_area', v_n;
    END IF;

    -- 3b. Zero non-junior roles in Junior / Entry.
    SELECT COUNT(*), string_agg(source || ':' || title, ' | ') INTO v_n, v_sample
    FROM job_listings
    WHERE seniority = 'Junior / Entry'
      AND (lower(title) ~ '\m(senior|sr|staff|principal|director|vp|vice president|chief|head)\M'
           OR min_years_experience >= 3);
    IF v_n > 0 THEN
        RAISE EXCEPTION 'Non-junior roles classified Junior / Entry: %', v_sample;
    END IF;

    -- 3c. Provenance is verifiable: years_regex always carries its years, unclassified carries none.
    SELECT COUNT(*) INTO v_n FROM job_listings
    WHERE (seniority_source = 'years_regex' AND min_years_experience IS NULL)
       OR (seniority_source = 'unclassified' AND seniority <> 'Not specified')
       OR (seniority_source <> 'unclassified' AND seniority = 'Not specified')
       OR (seniority_source = 'api_native' AND raw_seniority IS NULL AND experience_required IS DISTINCT FROM FALSE);
    IF v_n > 0 THEN
        RAISE EXCEPTION '% listings with inconsistent seniority_source / min_years_experience', v_n;
    END IF;

    -- 3d. Junior analytics are populated from more than one source.
    SELECT COUNT(*), COUNT(DISTINCT source) INTO v_n, v_sources
    FROM job_listings WHERE seniority = 'Junior / Entry' AND removed IS FALSE;
    IF v_n < 10 OR v_sources < 3 THEN
        RAISE EXCEPTION 'Junior analytics under-populated: % active junior listings from % sources', v_n, v_sources;
    END IF;
    SELECT COUNT(DISTINCT tech_name) INTO v_n FROM v_job_technologies
    WHERE seniority = 'Junior / Entry' AND removed IS FALSE;
    IF v_n = 0 THEN
        RAISE EXCEPTION 'Junior technology ranking is empty';
    END IF;

    -- 3e. Work mode never leaks into geography (row level and per location token).
    SELECT COUNT(*), string_agg(DISTINCT country_or_area, ' | ') INTO v_n, v_sample FROM (
        SELECT country_or_area FROM job_listings
        UNION ALL
        SELECT country_or_area FROM v_job_locations
    ) g
    WHERE country_or_area ~* '\m(remote|hybrid|hybride|on-?site|home ?office|wfh|telework|t[ée]l[ée]travail|job|office|hq|time ?zone)\M'
       OR country_or_area ~* '^anywhere\s+in\M';
    IF v_n > 0 THEN
        RAISE EXCEPTION 'Work-mode / site tokens leaked into geography: %', v_sample;
    END IF;

    -- 3f. At most one match per technology per listing.
    SELECT COUNT(*) INTO v_n FROM (
        SELECT 1 FROM job_technologies GROUP BY source, source_id, tech_name HAVING COUNT(*) > 1
    ) d;
    IF v_n > 0 THEN
        RAISE EXCEPTION '% duplicate technology matches', v_n;
    END IF;
END
$$;
ROLLBACK;
SQL
echo "--- Seniority provenance by source (live corpus) ---"
psql_owner -c "SELECT source, seniority, seniority_source, COUNT(*) AS n FROM job_listings GROUP BY 1, 2, 3 ORDER BY 1, 2, 3;"
pass "Live audit: zero Junior contamination, verifiable provenance, clean geography, unique tech matches"

echo "=== 4. Seam: Grafana dashboard filters & full-text search executed as grafana_reader ==="
python3 - <<'PY'
import json, re, subprocess, sys

with open("grafana/dashboards/job-market-analytics.json", encoding="utf-8") as f:
    dash = json.load(f)

def reader(sql, extra=""):
    proc = subprocess.run(
        ["docker", "exec", "-i", "jobs-db", "sh", "-c",
         'PGPASSWORD="$GRAFANA_READER_PASSWORD" psql -At -F "|" -v ON_ERROR_STOP=1 -U grafana_reader -d jobs'],
        input=extra + sql, text=True, capture_output=True,
    )
    if proc.returncode != 0:
        sys.exit(f"grafana_reader query failed: {proc.stderr}\n{sql}")
    return proc.stdout

# 4a. Template variables.
variables = {v["name"]: v for v in dash["templating"]["list"]}
want_labels = {
    "search": "Search", "work_mode": "Work Mode", "seniority_source": "Seniority Source",
    "role_domain": "Role Domain", "seniority": "Seniority", "source": "Source",
    "company": "Company", "status": "Status", "salary_band": "Salary Band",
}
for name, label in want_labels.items():
    if name not in variables or variables[name].get("label") != label:
        sys.exit(f"Missing dashboard variable {name!r} labelled {label!r}")
if variables["search"]["type"] != "textbox":
    sys.exit("Search must be a free-text textbox variable")
for name in ("work_mode", "seniority_source", "role_domain"):
    v = variables[name]
    if v["type"] != "query" or not v.get("multi") or not v.get("includeAll"):
        sys.exit(f"{name} must be a multi-value query variable with All")

# Fixed colours must be Grafana palette names (or hex): an unknown name crashes the panel render.
GRAFANA_COLORS = {f"{shade}{hue}" for hue in ("red", "orange", "yellow", "green", "blue", "purple")
                  for shade in ("", "super-light-", "light-", "semi-dark-", "dark-")} | {"teal", "text", "transparent"}
for p in dash["panels"]:
    for color in re.findall(r'"fixedColor":\s*"([^"]+)"', json.dumps(p.get("fieldConfig", {}))):
        if color not in GRAFANA_COLORS and not color.startswith("#"):
            sys.exit(f"Panel {p['id']} ({p['title']}) uses unsupported colour {color!r}")

# 4b. Panel queries: every listing panel honours every filter; search uses the GIN-indexed tsvector.
panels = {p["id"]: p for p in dash["panels"]}
unfiltered = {100, 15, 26}  # 26: technology candidates (corpus-wide discovery)
junior_panels = {3, 9, 13}
for pid, p in panels.items():
    if pid in unfiltered:
        continue
    sql = p["targets"][0]["rawSql"]
    for m in re.finditer(r"\$\{([^}]+)\}", sql):
        if not m.group(1).endswith(":sqlstring"):
            sys.exit(f"Unescaped template variable ${{{m.group(1)}}} in panel {pid}")
    required = ["source", "company", "work_mode", "seniority_source", "role_domain"]
    if pid not in junior_panels:
        required.append("seniority")
    for var in required:
        if f"${{{var}:sqlstring}}" not in sql:
            sys.exit(f"Panel {pid} ({p['title']}) ignores filter {var}")
    if "search_tsv @@ websearch_to_tsquery('simple', ${search:sqlstring})" not in sql:
        sys.exit(f"Panel {pid} ({p['title']}) does not apply GIN full-text search")
if not re.search(r"GROUP BY title\b", panels[8]["targets"][0]["rawSql"]):
    sys.exit("Top job titles panel (8) must keep exact GROUP BY title")
grouped = " ".join(p["targets"][0]["rawSql"] for p in panels.values() if p.get("targets"))
for col in ("seniority_source", "work_mode"):
    if not re.search(rf"GROUP BY {col}\b", grouped):
        sys.exit(f"Missing distribution panel grouped by {col}")
table_sql = panels[14]["targets"][0]["rawSql"]
for col in ('"Work Mode"', '"Seniority Source"'):
    if col not in table_sql:
        sys.exit(f"Listings table must expose {col}")

# 4c. Execute every panel and variable query across filter combinations as grafana_reader.
def all_values(col):
    rows = reader(f"SELECT DISTINCT {col} FROM v_job_listings_enriched ORDER BY 1;\n").splitlines()
    return ",".join("'" + r.replace("'", "''") + "'" for r in rows)

ALL = {name: all_values(name) for name in ("source", "company", "seniority", "work_mode", "seniority_source", "role_domain", "salary_band")}

def sqlstr(val):
    return "'" + val.replace("'", "''") + "'"

def substitute(sql, search="", status="active", **overrides):
    values = dict(ALL)
    values.update({k: ",".join(sqlstr(x) for x in v) for k, v in overrides.items()})
    s = sql
    for name, val in values.items():
        s = s.replace(f"${{{name}:sqlstring}}", val)
    s = s.replace("${search:sqlstring}", sqlstr(search)).replace("${status:sqlstring}", sqlstr(status))
    s = re.sub(r"\$__timeFilter\(([^)]+)\)", r"\1 >= NOW() - INTERVAL '3650 days'", s)
    if "${" in s:
        sys.exit(f"Unsubstituted variable left in query:\n{s}")
    return s

queries = [(f"var:{v['name']}", v["query"]) for v in dash["templating"]["list"] if v.get("type") == "query"]
queries += [(f"panel:{pid}", p["targets"][0]["rawSql"]) for pid, p in panels.items() if p.get("targets")]
combos = [
    dict(search="python"),
    dict(search='"data engineer" -senior OR kubernetes'),
    dict(search="'); DROP TABLE job_listings; --"),
    dict(seniority=["Junior / Entry"]),
    dict(work_mode=["Remote"]),
    dict(seniority_source=["title_rule", "years_regex"]),
    dict(status="removed"),
    dict(status="all", search="engineer"),
    dict(status="' OR '1'='1"),
]
for combo in combos:
    bundle = "\n".join(substitute(sql, **combo) for _, sql in queries)
    reader(bundle)
if reader("SELECT to_regclass('public.job_listings') IS NOT NULL;\n").strip() != "t":
    sys.exit("job_listings vanished after injection-shaped search")

# 4d. Search really filters, and Junior panels are populated from real data.
def first_int(sql):
    return int(reader(sql).strip().splitlines()[0].split("|")[-1])
total = first_int(substitute(panels[1]["targets"][0]["rawSql"]))
matched = first_int(substitute(panels[1]["targets"][0]["rawSql"], search="python"))
if not 0 < matched < total:
    sys.exit(f"Search 'python' should narrow {total} listings, got {matched}")
for blank in ("   ", "-", "!!"):
    if first_int(substitute(panels[1]["targets"][0]["rawSql"], search=blank)) != total:
        sys.exit(f"Search {blank!r} carries no terms and must not filter anything")
for pid in junior_panels:
    rows = reader(substitute(panels[pid]["targets"][0]["rawSql"])).strip()
    if not rows or rows == "0":
        sys.exit(f"Junior panel {pid} ({panels[pid]['title']}) is empty on real data")

# 4e. The search predicate is served by the GIN index.
plan = reader(
    "EXPLAIN SELECT COUNT(*) FROM v_job_listings_enriched "
    "WHERE search_tsv @@ websearch_to_tsquery('simple', 'python');\n",
    extra="SET enable_seqscan = off;\n",
)
if "idx_job_listings_search_tsv" not in plan:
    sys.exit(f"Full-text search does not use the GIN index:\n{plan}")

print(f"Executed {len(queries)} queries x {len(combos)} filter combinations as grafana_reader; "
      f"search narrowed {total} -> {matched}; Junior panels populated; GIN index used.")
PY
pass "Dashboard: Search / Work Mode / Seniority Source filters, populated Junior panels, GIN search"

echo "ALL CALIBRATION VERIFICATION CHECKS PASSED."
