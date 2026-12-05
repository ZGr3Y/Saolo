-- Idempotent schema setup, Compute-on-Write pipeline, source registry & analytical views
-- for Job Market Analytics. Safe to run on both an empty database and an existing jobs_data volume.

-- 1. Enforce read-only session defaults and timeouts on the dashboard role (idempotent for existing volumes).
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'grafana_reader') THEN
        EXECUTE 'ALTER ROLE grafana_reader SET default_transaction_read_only = on';
        EXECUTE 'ALTER ROLE grafana_reader SET statement_timeout = ''10s''';
        EXECUTE 'ALTER ROLE grafana_reader SET idle_in_transaction_session_timeout = ''30s''';
    END IF;
END
$$;

-- 2. Base listings table & additive canonical columns.
CREATE TABLE IF NOT EXISTS job_listings (
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    title TEXT,
    company TEXT,
    location TEXT,
    description TEXT,
    url TEXT,
    removed BOOLEAN NOT NULL DEFAULT FALSE,
    first_seen TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (source, source_id)
);

ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS last_seen TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS source_updated_at TIMESTAMPTZ;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS removed_at TIMESTAMPTZ;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS source_board TEXT NOT NULL DEFAULT '';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS published_at TIMESTAMPTZ;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS expires_at TIMESTAMPTZ;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS last_checked_at TIMESTAMPTZ;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS raw_seniority TEXT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS experience_required BOOLEAN;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS work_mode TEXT NOT NULL DEFAULT 'Not specified';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS country_or_area TEXT NOT NULL DEFAULT 'Non specificata';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS min_years_experience SMALLINT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS seniority TEXT NOT NULL DEFAULT 'Not specified';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS seniority_source TEXT NOT NULL DEFAULT 'unclassified';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS search_tsv TSVECTOR;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS department TEXT;
-- Salary: raw structured inputs from the source, and Compute-on-Write normalized values.
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_raw_min NUMERIC;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_raw_max NUMERIC;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_raw_currency TEXT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_raw_period TEXT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_min NUMERIC;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_max NUMERIC;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_currency TEXT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_period TEXT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_source TEXT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_min_eur_year INTEGER;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS salary_max_eur_year INTEGER;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS skill_terms TEXT[];
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS role_domain TEXT NOT NULL DEFAULT 'Non-IT';

-- Normalize legacy NULL removed/removed_at/board/whitespace before enforcing CHECK constraints.
UPDATE job_listings
SET removed = FALSE
WHERE removed IS NULL;

ALTER TABLE job_listings ALTER COLUMN removed SET DEFAULT FALSE;
ALTER TABLE job_listings ALTER COLUMN removed SET NOT NULL;

UPDATE job_listings
SET removed_at = COALESCE(last_seen, first_seen, NOW())
WHERE removed IS TRUE AND removed_at IS NULL;

UPDATE job_listings
SET removed_at = NULL
WHERE removed IS FALSE AND removed_at IS NOT NULL;

UPDATE job_listings
SET source_board = 'gitlab'
WHERE source = 'greenhouse' AND source_board = '';

UPDATE job_listings
SET
    title = BTRIM(title),
    company = BTRIM(company),
    location = BTRIM(location),
    url = BTRIM(url),
    last_seen = COALESCE(last_seen, first_seen)
WHERE title IS DISTINCT FROM BTRIM(title)
   OR company IS DISTINCT FROM BTRIM(company)
   OR location IS DISTINCT FROM BTRIM(location)
   OR url IS DISTINCT FROM BTRIM(url)
   OR last_seen IS NULL;

-- English labels migration: databases created before the English localisation stored the
-- 'Non specificato' placeholder. Rewrite it once (derived-value triggers off, single transaction)
-- and let the block below recreate the CHECK constraints with the English values.
ALTER TABLE job_listings ALTER COLUMN work_mode SET DEFAULT 'Not specified';
ALTER TABLE job_listings ALTER COLUMN seniority SET DEFAULT 'Not specified';
DO $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname IN ('chk_job_listings_work_mode', 'chk_job_listings_seniority')
          AND pg_get_constraintdef(oid) LIKE '%Non specificato%'
    ) THEN
        ALTER TABLE job_listings DROP CONSTRAINT IF EXISTS chk_job_listings_work_mode;
        ALTER TABLE job_listings DROP CONSTRAINT IF EXISTS chk_job_listings_seniority;
        ALTER TABLE job_listings DISABLE TRIGGER USER;
        UPDATE job_listings
        SET work_mode = CASE WHEN work_mode = 'Non specificato' THEN 'Not specified' ELSE work_mode END,
            seniority = CASE WHEN seniority = 'Non specificato' THEN 'Not specified' ELSE seniority END
        WHERE work_mode = 'Non specificato' OR seniority = 'Non specificato';
        ALTER TABLE job_listings ENABLE TRIGGER USER;
    END IF;
END
$$;

-- Relational CHECK constraints (added idempotently).
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_source_nonempty') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_source_nonempty CHECK (BTRIM(source) <> '');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_source_id_nonempty') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_source_id_nonempty CHECK (BTRIM(source_id) <> '');
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_work_mode') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_work_mode
            CHECK (work_mode IN ('Remote', 'Hybrid', 'Onsite', 'Not specified'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_seniority') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_seniority
            CHECK (seniority IN (
                'Junior / Entry',
                'Mid / Intermediate',
                'Senior',
                'Staff / Principal / Lead',
                'Manager / Director / Exec',
                'Not specified'
            ));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_seniority_source') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_seniority_source
            CHECK (seniority_source IN ('api_native', 'title_rule', 'years_regex', 'unclassified'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_role_domain') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_role_domain
            CHECK (role_domain IN ('IT', 'Non-IT'));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_salary') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_salary
            CHECK (
                (salary_source IS NULL AND salary_min_eur_year IS NULL AND salary_max_eur_year IS NULL)
                OR (salary_source IN ('api_native', 'text_regex')
                    AND salary_period IN ('year', 'month', 'week', 'day', 'hour')
                    AND salary_min_eur_year BETWEEN 5000 AND 1000000
                    AND salary_max_eur_year BETWEEN salary_min_eur_year AND 1000000)
            );
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_min_years') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_min_years
            CHECK (min_years_experience IS NULL OR (min_years_experience BETWEEN 0 AND 30));
    END IF;
    IF EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'chk_job_listings_removed_consistency'
          AND pg_get_constraintdef(oid) NOT LIKE '%removed = (removed_at IS NOT NULL)%'
    ) THEN
        ALTER TABLE job_listings DROP CONSTRAINT chk_job_listings_removed_consistency;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_removed_consistency') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_removed_consistency
            CHECK (removed = (removed_at IS NOT NULL));
    END IF;
END
$$;

CREATE INDEX IF NOT EXISTS idx_job_listings_active_first_seen
    ON job_listings (removed, first_seen DESC);

CREATE INDEX IF NOT EXISTS idx_job_listings_source_removed
    ON job_listings (source, removed);

CREATE INDEX IF NOT EXISTS idx_job_listings_source_board_removed
    ON job_listings (source, source_board, removed);

CREATE INDEX IF NOT EXISTS idx_job_listings_search_tsv
    ON job_listings USING GIN (search_tsv);

CREATE INDEX IF NOT EXISTS idx_job_listings_expires_at
    ON job_listings (expires_at)
    WHERE removed IS FALSE AND expires_at IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_job_listings_last_checked
    ON job_listings (source, last_checked_at NULLS FIRST)
    WHERE removed IS FALSE;

-- 3. Legacy checkpoint table retained for compatibility while legacy workflow transitions out.
CREATE TABLE IF NOT EXISTS ingestion_checkpoints (
    source TEXT PRIMARY KEY,
    last_checkpoint TIMESTAMPTZ NOT NULL,
    last_run_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    last_status TEXT NOT NULL DEFAULT 'ok',
    last_count INTEGER NOT NULL DEFAULT 0,
    details TEXT
);

INSERT INTO ingestion_checkpoints (source, last_checkpoint, last_run_at, last_status, last_count, details)
VALUES (
    'jobstream',
    NOW() - INTERVAL '24 hours',
    NOW(),
    'initialized',
    0,
    'initial 24h backfill window'
)
ON CONFLICT (source) DO NOTHING;

-- 4. Central source registry and observability table.
CREATE TABLE IF NOT EXISTS ingestion_sources (
    source_key TEXT PRIMARY KEY,
    connector TEXT NOT NULL,
    board_token TEXT NOT NULL DEFAULT '',
    display_name TEXT NOT NULL,
    attribution_text TEXT NOT NULL,
    endpoint_url TEXT NOT NULL,
    poll_interval_minutes INTEGER NOT NULL,
    enabled BOOLEAN NOT NULL DEFAULT TRUE,
    etag TEXT,
    last_modified TEXT,
    last_checkpoint TIMESTAMPTZ,
    last_run_at TIMESTAMPTZ,
    last_success_at TIMESTAMPTZ,
    last_status TEXT NOT NULL DEFAULT 'pending',
    last_count INTEGER NOT NULL DEFAULT 0,
    total_runs BIGINT NOT NULL DEFAULT 0,
    http_304_hits BIGINT NOT NULL DEFAULT 0,
    consecutive_failures INTEGER NOT NULL DEFAULT 0,
    last_error_at TIMESTAMPTZ,
    last_error TEXT,
    CONSTRAINT chk_ingestion_sources_key_nonempty CHECK (BTRIM(source_key) <> ''),
    CONSTRAINT chk_ingestion_sources_connector_nonempty CHECK (BTRIM(connector) <> ''),
    CONSTRAINT chk_ingestion_sources_poll_positive CHECK (poll_interval_minutes > 0),
    CONSTRAINT chk_ingestion_sources_counters_nonneg CHECK (
        last_count >= 0
        AND total_runs >= 0
        AND http_304_hits >= 0
        AND consecutive_failures >= 0
    )
);

INSERT INTO ingestion_sources (
    source_key, connector, board_token, display_name, attribution_text, endpoint_url, poll_interval_minutes, enabled
)
VALUES
    ('greenhouse:gitlab', 'greenhouse', 'gitlab', 'Greenhouse (GitLab)', 'Greenhouse — GitLab Careers', 'https://boards-api.greenhouse.io/v1/boards/gitlab/jobs?content=true', 30, TRUE),
    ('greenhouse:adyen',  'greenhouse', 'adyen',  'Greenhouse (Adyen)',  'Greenhouse — Adyen Careers',  'https://boards-api.greenhouse.io/v1/boards/adyen/jobs?content=true',  30, TRUE),
    ('lever:spotify',     'lever',      'spotify','Lever (Spotify)',     'Lever — Spotify Careers',     'https://api.lever.co/v0/postings/spotify?mode=json',                  30, TRUE),
    ('jobstream',         'jobstream',  '',       'JobStream (Sweden)',  'Arbetsförmedlingen JobStream', 'https://jobstream.api.jobtechdev.se/v2/stream',                      10, TRUE),
    ('jobicy',            'jobicy',     '',       'Jobicy (Remote)',     'Jobicy Remote Jobs',          'https://jobicy.com/api/jobs',                                         60, TRUE),
    ('himalayas',         'himalayas',  '',       'Himalayas (Remote)',  'Himalayas Remote Jobs',       'https://himalayas.app/jobs/api',                                      60, TRUE),
    ('arbeitnow',         'arbeitnow',  '',       'Arbeitnow (EU)',      'Arbeitnow Job Board',         'https://www.arbeitnow.com/api/job-board-api',                         60, TRUE)
ON CONFLICT (source_key) DO UPDATE SET
    connector = EXCLUDED.connector,
    board_token = EXCLUDED.board_token,
    display_name = EXCLUDED.display_name,
    attribution_text = EXCLUDED.attribution_text,
    endpoint_url = EXCLUDED.endpoint_url,
    poll_interval_minutes = EXCLUDED.poll_interval_minutes;

-- Activate hourly public job feeds on existing volumes where they are still pending initial rollout.
UPDATE ingestion_sources
SET enabled = TRUE
WHERE source_key IN ('jobicy', 'himalayas', 'arbeitnow')
  AND enabled IS FALSE
  AND last_status = 'pending'
  AND total_runs = 0;

-- Activate the additional corporate ATS boards (Corporate ATS Snapshots, 30m) on existing volumes.
UPDATE ingestion_sources
SET enabled = TRUE
WHERE source_key IN ('greenhouse:adyen', 'lever:spotify')
  AND enabled IS FALSE
  AND last_status = 'pending'
  AND total_runs = 0;

-- Seed initial checkpoint/run state from legacy ingestion_checkpoints if not yet populated.
UPDATE ingestion_sources s
SET
    last_checkpoint = COALESCE(s.last_checkpoint, c.last_checkpoint),
    last_run_at = COALESCE(s.last_run_at, c.last_run_at),
    last_success_at = CASE
        WHEN s.last_success_at IS NOT NULL THEN s.last_success_at
        WHEN c.last_status = 'ok' THEN c.last_run_at
        ELSE NULL
    END,
    last_status = CASE WHEN s.last_status = 'pending' THEN c.last_status ELSE s.last_status END,
    last_count = CASE WHEN s.last_run_at IS NULL THEN GREATEST(c.last_count, 0) ELSE s.last_count END,
    total_runs = CASE WHEN s.total_runs = 0 AND c.last_status = 'ok' THEN 1 ELSE s.total_runs END
FROM ingestion_checkpoints c
WHERE (s.source_key = 'greenhouse:gitlab' AND c.source = 'greenhouse')
   OR (s.source_key = 'jobstream' AND c.source = 'jobstream');

-- Per-source daily ingestion coverage log (keyed by Europe/Rome calendar day).
CREATE TABLE IF NOT EXISTS ingestion_source_daily_status (
    report_date DATE NOT NULL,
    source_key TEXT NOT NULL REFERENCES ingestion_sources(source_key) ON DELETE CASCADE,
    success_runs INTEGER NOT NULL DEFAULT 0 CHECK (success_runs >= 0),
    error_runs INTEGER NOT NULL DEFAULT 0 CHECK (error_runs >= 0),
    last_status TEXT NOT NULL,
    last_error TEXT,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    PRIMARY KEY (report_date, source_key)
);

-- 4b. Versioned currency rates used to normalize salaries to EUR. Indicative reference rates:
-- edit a row (or add a currency) and run SELECT refresh_job_listings_derived(); to re-normalize.
CREATE TABLE IF NOT EXISTS currency_rates (
    currency TEXT PRIMARY KEY CHECK (currency ~ '^[A-Z]{3}$'),
    eur_per_unit NUMERIC(14, 8) NOT NULL CHECK (eur_per_unit > 0),
    as_of DATE NOT NULL
);

INSERT INTO currency_rates AS r (currency, eur_per_unit, as_of) VALUES
    ('EUR', 1.0,     DATE '2026-11-29'),
    ('USD', 0.86,    DATE '2026-11-29'),
    ('GBP', 1.15,    DATE '2026-11-29'),
    ('CHF', 1.07,    DATE '2026-11-29'),
    ('CAD', 0.62,    DATE '2026-11-29'),
    ('AUD', 0.56,    DATE '2026-11-29'),
    ('NZD', 0.51,    DATE '2026-11-29'),
    ('SGD', 0.66,    DATE '2026-11-29'),
    ('SEK', 0.091,   DATE '2026-11-29'),
    ('NOK', 0.085,   DATE '2026-11-29'),
    ('DKK', 0.134,   DATE '2026-11-29'),
    ('PLN', 0.235,   DATE '2026-11-29'),
    ('INR', 0.0101,  DATE '2026-11-29')
ON CONFLICT (currency) DO UPDATE
SET eur_per_unit = EXCLUDED.eur_per_unit, as_of = EXCLUDED.as_of
WHERE (r.eur_per_unit, r.as_of) IS DISTINCT FROM (EXCLUDED.eur_per_unit, EXCLUDED.as_of);

-- 5. Deterministic text cleanup, geography, work-mode, and seniority cascade functions
--    (all SECURITY INVOKER with explicit locked search_path).
CREATE OR REPLACE FUNCTION clean_job_text(raw_text TEXT)
RETURNS TEXT
LANGUAGE SQL
IMMUTABLE
STRICT
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT BTRIM(
        regexp_replace(
            replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(
                regexp_replace(
                    replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(
                        replace(raw_text, '&amp;', '&'),
                        '&lt;', '<'), '&gt;', '>'), '&quot;', '"'), '&#39;', ''''), '&#x27;', ''''),
                        '&apos;', ''''), '&nbsp;', ' '), '&ndash;', '-'), '&mdash;', '-'), '&rsquo;', ''''),
                    '<[^>]+>', ' ', 'g'
                ),
                '&amp;', '&'), '&lt;', '<'), '&gt;', '>'), '&quot;', '"'), '&#39;', ''''),
                '&#x27;', ''''), '&apos;', ''''), '&nbsp;', ' '), '&rsquo;', ''''), '&ndash;', '-'),
            '\s+', ' ', 'g'
        )
    );
$$;

CREATE OR REPLACE FUNCTION derive_job_work_mode(
    p_location TEXT,
    p_title TEXT,
    p_raw_work_mode TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_probe TEXT;
BEGIN
    -- An explicit source field wins; otherwise probe location + title (EN/DE/FR markers).
    FOREACH v_probe IN ARRAY ARRAY[
        BTRIM(COALESCE(p_raw_work_mode, '')),
        COALESCE(p_location, '') || ' ' || COALESCE(p_title, '')
    ]
    LOOP
        IF v_probe = '' THEN
            CONTINUE;
        ELSIF v_probe ~* '\m(hybrid|hybride)\M' THEN
            RETURN 'Hybrid';
        ELSIF v_probe ~* '\m(remote|work from home|wfh|distributed|anywhere|home[- ]?office|telework|telearbeit|t[ée]l[ée]travail|distans)\M' THEN
            RETURN 'Remote';
        ELSIF v_probe ~* '\m(on[- ]?site|in[- ]?office|in[- ]?person|vor ort|sur site|pr[ée]sentiel)\M' THEN
            RETURN 'Onsite';
        END IF;
    END LOOP;

    RETURN 'Not specified';
END;
$$;

CREATE OR REPLACE FUNCTION derive_job_country_or_area(
    p_source TEXT,
    p_location TEXT
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    -- Work-mode vocabulary that must never surface as geography.
    c_mode CONSTANT TEXT := '(fully remote|remote|hybrid|hybride|on[- ]?site|in[- ]?office|in[- ]?person|home[- ]?office|work from home|wfh|distributed|telework|telearbeit|t[ée]l[ée]travail|vor ort|sur site|pr[ée]sentiel|distans)';
    v_clean TEXT;
BEGIN
    v_clean := BTRIM(split_part(BTRIM(COALESCE(p_location, '')), ';', 1));

    -- "London I UK" / "Paris | France" separators read as commas.
    v_clean := regexp_replace(v_clean, '\s+[I|]\s+', ', ', 'g');
    -- "London or remote within the UK" -> "London".
    v_clean := regexp_replace(v_clean, '\s+(or|and|/)\s+' || c_mode || '\M.*$', '', 'i');
    -- Leading work-mode tokens: "Remote, Poland", "Remote job", "Remote - Europe", "Anywhere in France".
    v_clean := regexp_replace(
        v_clean,
        '^\s*' || c_mode || '\M(\s+(job|position|role|first))?(\s+(in|within|from|based in))?\s*[,/:|–-]?\s*',
        '', 'i');
    v_clean := regexp_replace(v_clean, '^\s*anywhere\s+(in|within)\s+', '', 'i');
    -- Trailing work-mode tokens: "France (Remote)", "Eindhoven (hybrid)", "London, UK Remote".
    v_clean := regexp_replace(v_clean, '\s*[\(\[]?\s*\m' || c_mode || '(\s+(job|position|role))?\s*[\)\]]?\s*$', '', 'i');
    -- Site and timezone qualifiers: "Munich Office", "Oxford HQ", "Europe Timezone".
    v_clean := regexp_replace(v_clean, '\s+(office|hq|headquarters|campus)\s*$', '', 'i');
    v_clean := regexp_replace(v_clean, '\s+time\s*zones?\s*$', '', 'i');
    v_clean := BTRIM(v_clean, ' ,;-/|–');

    IF v_clean = '' THEN
        RETURN CASE WHEN p_source = 'jobstream' THEN 'Sweden' ELSE 'Non specificata' END;
    END IF;

    IF v_clean ~ '^.+,\s*([^,]+)$' THEN
        v_clean := BTRIM(substring(v_clean FROM '^.+,\s*([^,]+)$'));
    END IF;

    -- "New York, NY" / "San Francisco, CA": US state codes, excluding those that collide with
    -- ISO country codes or Italian provinces (IL, CO, DE, IN, MI, PA, MT, ...), which stay as-is.
    IF v_clean ~ '^(AK|AZ|CA|DC|FL|HI|IA|KS|KY|MO|NV|NH|NJ|NM|NY|ND|OH|OK|OR|RI|TX|UT|VT|WA|WV|WI|WY)$' THEN
        RETURN 'United States';
    ELSIF v_clean ~* '^(us|usa|u\.s\.a?\.)$' THEN
        RETURN 'United States';
    ELSIF v_clean ~* '^(uk|u\.k\.)$' THEN
        RETURN 'United Kingdom';
    ELSIF v_clean ~* '^(de|deutschland)$' THEN
        RETURN 'Germany';
    ELSIF v_clean ~* '^(nl|nederland)$' THEN
        RETURN 'Netherlands';
    ELSIF v_clean ~* '^(ch|schweiz|suisse)$' THEN
        RETURN 'Switzerland';
    ELSIF v_clean ~* '^(at|österreich)$' THEN
        RETURN 'Austria';
    ELSIF v_clean ~* '^(uae|u\.a\.e\.)$' THEN
        RETURN 'United Arab Emirates';
    ELSIF v_clean ~* '^ksa$' THEN
        RETURN 'Saudi Arabia';
    ELSIF v_clean ~* '^(worldwide|anywhere|global)$' THEN
        RETURN 'Worldwide';
    ELSIF p_source = 'jobstream' THEN
        RETURN 'Sweden';
    END IF;

    RETURN v_clean;
END;
$$;

CREATE OR REPLACE FUNCTION extract_min_years_experience(p_clean_desc TEXT)
RETURNS SMALLINT
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    -- Each pattern captures the lower bound of one stated experience requirement
    -- ("3-5 years of experience" -> 3). English, German, French, Swedish and Italian phrasings.
    c_patterns CONSTANT TEXT[] := ARRAY[
        -- "5+ years of (relevant/hands-on ...) experience", "10 years' project controls experience"
        '(?:^|[^[:alnum:]_])(\d{1,2})\s*(?:\+|(?:-|–|to)\s*\d{1,2}\s*\+?)?\s*years?''?\s+(?:of\s+)?(?:[[:alnum:]_/+&-]+\s+){0,4}experience(?:\M|$)',
        -- "Experience: 3+ years", "experience (4+ years)", "experience (e.g., 7+ years)"
        'experience\s*[:(–-]\s*(?:e\.g\.,?\s*|ca\.?\s*|min(?:imum)?\.?\s*|at least\s*)?(\d{1,2})\s*(?:\+|(?:-|–|to)\s*\d{1,2}\s*\+?)?\s*years?\M',
        -- "mindestens 2 Jahre Berufserfahrung", "1–2 Jahre Erfahrung im Vertrieb"
        '(?:^|[^[:alnum:]_])(\d{1,2})\s*(?:\+|(?:-|–|bis)\s*\d{1,2})?\s*jahre?n?\s+(?:[[:alnum:]_/+&-]+\s+){0,3}(?:berufserfahrung|erfahrung|praxiserfahrung|berufspraxis)',
        -- "Mind. Erfahrung 5 Jahre"
        'erfahrung\s*:?\s*(?:von\s+)?(?:mind(?:\.|estens)?\s*)?(\d{1,2})\s*\+?\s*jahre',
        -- "1 à 2 ans d'expérience"
        '(?:^|[^[:alnum:]_])(\d{1,2})\s*(?:(?:-|–|à|a)\s*\d{1,2})?\s*ans?\s+(?:minimum\s+)?d''\s*exp[ée]rience',
        -- "une expérience (en modélisme) d'au moins 7 ans"
        'exp[ée]rience\s+(?:[[:alnum:]_/-]+\s+){0,3}(?:d''au moins|de|minimum)\s+(\d{1,2})\s*ans\M',
        -- "3 års erfarenhet", "2-4 års arbetslivserfarenhet"
        '(?:^|[^[:alnum:]_])(\d{1,2})\s*(?:(?:-|–)\s*\d{1,2})?\s*års?\s+(?:[[:alnum:]_/+&-]+\s+){0,2}(?:erfarenhet|arbetslivserfarenhet|yrkeserfarenhet)',
        -- "3 anni di esperienza"
        '(?:^|[^[:alnum:]_])(\d{1,2})\s*(?:(?:-|–)\s*\d{1,2})?\s*anni\s+(?:di\s+)?esperienza'
    ];
    v_text TEXT;
    v_pattern TEXT;
    v_match TEXT[];
    v_years INTEGER;
    v_max INTEGER := NULL;
BEGIN
    IF p_clean_desc IS NULL OR BTRIM(p_clean_desc) = '' THEN
        RETURN NULL;
    END IF;

    v_text := replace(p_clean_desc, '’', '''');

    -- Strip company age/history, minimum legal age and contract/programme durations
    -- without stripping candidate requirements like "more than 5 years of experience".
    v_text := regexp_replace(
        v_text,
        '\m(?:founded|established|in business|operating|serving|in operation|company history)\s+(?:for\s+)?(?:over\s+|more than\s+|nearly\s+|almost\s+)?\d{1,3}\+?\s+years?\M',
        ' ', 'gi');
    v_text := regexp_replace(
        v_text,
        '\m(?:at least\s+)?\d{1,3}\+?\s+years?\s+(?:ago|in business|of history|of age|old|or older|or over|and over)\M',
        ' ', 'gi');
    v_text := regexp_replace(
        v_text,
        '\m(?:we|our\s+[[:alpha:]]+|the company|the firm|the group)\s+(?:have|has|bring|brings|boast|boasts)\s+(?:over\s+|more than\s+|nearly\s+|almost\s+)?\d{1,3}\+?\s+years?\M',
        ' ', 'gi');
    v_text := regexp_replace(
        v_text,
        '\m(?:with|for|boasting|bringing)\s+(?:over|more than|nearly|almost)\s+\d{2,3}\+?\s+years?\M',
        ' ', 'gi');
    v_text := regexp_replace(v_text, '\mup to\s+\d{1,3}\+?\s+years?\M', ' ', 'gi');
    v_text := regexp_replace(
        v_text,
        '\m\d{1,2}[- ]+years?\s+(?:contract|fixed[- ]?term|program|programme|degree|warranty|lease|vesting|apprenticeship|course)\M',
        ' ', 'gi');

    -- When a listing states several requirements ("5+ years overall; 1+ year with Kubernetes")
    -- the binding minimum is the largest stated lower bound.
    FOREACH v_pattern IN ARRAY c_patterns LOOP
        FOR v_match IN SELECT regexp_matches(v_text, v_pattern, 'gi') LOOP
            v_years := v_match[1]::INTEGER;
            IF v_years BETWEEN 0 AND 30 AND (v_max IS NULL OR v_years > v_max) THEN
                v_max := v_years;
            END IF;
        END LOOP;
    END LOOP;

    IF v_max IS NOT NULL THEN
        RETURN v_max::SMALLINT;
    END IF;

    -- Explicit no-prior-experience phrases map to 0 years.
    IF v_text ~* '\m(no (?:prior |previous |professional )?experience (?:is )?(?:required|needed|necessary)|no prior experience|keine (?:berufs)?erfahrung (?:erforderlich|notwendig|nötig)|berufseinsteiger\w*|sans expérience|débutant(?:e)?s? accepté|ingen (?:tidigare )?erfarenhet)' THEN
        RETURN 0;
    END IF;

    RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION classify_job_seniority(
    p_title TEXT,
    p_clean_desc TEXT,
    p_raw_seniority TEXT,
    p_experience_required BOOLEAN
)
RETURNS TABLE (
    seniority TEXT,
    seniority_source TEXT,
    min_years_experience SMALLINT
)
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    -- Explicit higher-seniority words: they always veto a Junior classification.
    c_senior_override CONSTANT TEXT := '\m(senior|sr|staff|principal|director|vp|vice president|chief|head)\M';
    -- Unambiguous entry-level role nouns (multilingual): they win over role words like "Manager".
    c_entry_strong CONSTANT TEXT := '\m(intern|interns|internship|working student|werkstudent\w*|(pflicht)?praktik(um|ant\w*)|apprentice|apprenticeship|ausbildung|azubi|stagiaire|stage|stagista|tirocinio|alternance|alternant\w*|trainee|traineeship)\M';
    -- Entry-level qualifiers: also vetoed by "Lead".
    c_entry_weak CONSTANT TEXT := '\m(junior|jr|graduate|grad|new grad|entry[- ]?level|early[- ]career|student)\M';
    c_manager CONSTANT TEXT := '\m(director|directeur|directrice|head|vp|vice president|chief|manager|mgr|\w*leiter|\w*leiterin|leitung|responsable)\M';
    c_lead CONSTANT TEXT := '\m(staff|principal|lead|leitende\w*)\M';
    c_senior CONSTANT TEXT := '\m(senior|sr)\M';
    c_mid CONSTANT TEXT := '\m(intermediate|mid[- ]?level|midweight|medior)\M';
    v_title TEXT := LOWER(BTRIM(COALESCE(p_title, '')));
    v_raw TEXT := LOWER(BTRIM(COALESCE(p_raw_seniority, '')));
    v_clean TEXT;
    v_years SMALLINT;
    v_native_junior_vetoed BOOLEAN;
BEGIN
    v_years := extract_min_years_experience(p_clean_desc);
    -- A native "entry" signal is only trusted when the title and stated years do not say
    -- otherwise: explicit senior words, a manager role without an entry-level noun ("Project
    -- Manager" tagged Entry-level), or >= 3 required years fall through.
    v_native_junior_vetoed := v_title ~ c_senior_override
        OR (v_title ~ c_manager AND v_title !~ c_entry_strong)
        OR COALESCE(v_years, 0) >= 3;
    min_years_experience := v_years;

    -- Tier 1: api_native structured metadata. Generic placeholders ('any') are ignored, and
    -- native manager/director/exec levels are not trusted: the live audit showed Jobicy tagging
    -- individual contributors (Account Executive, LLM Engineer) as "Director".
    IF v_raw <> '' AND v_raw NOT IN ('any', 'all', 'not specified', 'none', 'n/a', 'unknown') THEN
        IF v_raw ~ '\m(junior|entry|intern|internship|graduate|trainee|apprentice|student|early career)\M' THEN
            IF NOT v_native_junior_vetoed THEN
                seniority := 'Junior / Entry';
                seniority_source := 'api_native';
                RETURN NEXT;
                RETURN;
            END IF;
        ELSIF v_raw ~ '\m(staff|principal|lead)\M' THEN
            seniority := 'Staff / Principal / Lead';
            seniority_source := 'api_native';
            RETURN NEXT;
            RETURN;
        ELSIF v_raw ~ '\m(senior|sr)\M' THEN
            seniority := 'Senior';
            seniority_source := 'api_native';
            RETURN NEXT;
            RETURN;
        ELSIF v_raw ~ '\m(mid|mid[- ]?level|midweight|intermediate|medior|middle)\M' THEN
            seniority := 'Mid / Intermediate';
            seniority_source := 'api_native';
            RETURN NEXT;
            RETURN;
        END IF;
    END IF;

    IF p_experience_required IS FALSE AND NOT v_native_junior_vetoed THEN
        seniority := 'Junior / Entry';
        seniority_source := 'api_native';
        RETURN NEXT;
        RETURN;
    END IF;

    -- Tier 2: title_rule. Neutralise false friends first so they can never read as entry-level.
    v_clean := v_title;
    v_clean := regexp_replace(v_clean, '\m(executive|personal|administrative)\s+assistant\M.*$', ' assistant ', 'g');
    v_clean := regexp_replace(v_clean, '\massociate\s+(general\s+)?counsel\M', ' counsel ', 'g');
    v_clean := regexp_replace(v_clean, '\mmid[- ]?market\M', ' ', 'g');
    v_clean := regexp_replace(v_clean, '\mpost[- ]?graduate\M', ' ', 'g');
    v_clean := regexp_replace(v_clean, '\mjunior\s+achievement\M', ' ', 'g');
    v_clean := regexp_replace(v_clean, '\m(early|late|growth|seed|multi|next|final|later|mid)[- ]stage\M', ' ', 'g');
    v_clean := regexp_replace(v_clean, '\mstage\s+(?=(manager|director|technician|hand|designer|crew|lighting)\M)', ' ', 'g');
    -- Staff who run entry-level programmes ("Internship Program Manager", "Early Career Recruiter").
    v_clean := regexp_replace(
        v_clean,
        '\m(intern|interns|internship|internships|student|graduate|grad|early[- ]career|campus|university|trainee|apprentice|apprenticeship)\s+(?=(program\s+|programme\s+)(manager|lead|director|coordinator|partner|specialist)\M|(recruit\w*|coordinator|success|relations|engagement|outreach|talent|advisor)\M)',
        ' ', 'g');

    IF v_clean !~ c_senior_override
       AND COALESCE(v_years, 0) < 3
       AND (v_clean ~ c_entry_strong OR (v_clean ~ c_entry_weak AND v_clean !~ '\mlead\M')) THEN
        seniority := 'Junior / Entry';
        seniority_source := 'title_rule';
        RETURN NEXT;
        RETURN;
    ELSIF v_clean ~ c_manager OR v_clean ~ '^(field\s+)?(cto|cfo|ceo|ciso|cro|coo|cmo|cpo)\M' THEN
        seniority := 'Manager / Director / Exec';
        seniority_source := 'title_rule';
        RETURN NEXT;
        RETURN;
    ELSIF v_clean ~ c_lead THEN
        seniority := 'Staff / Principal / Lead';
        seniority_source := 'title_rule';
        RETURN NEXT;
        RETURN;
    ELSIF v_clean ~ c_senior THEN
        seniority := 'Senior';
        seniority_source := 'title_rule';
        RETURN NEXT;
        RETURN;
    ELSIF v_clean ~ c_mid THEN
        seniority := 'Mid / Intermediate';
        seniority_source := 'title_rule';
        RETURN NEXT;
        RETURN;
    END IF;

    -- Tier 3: years_regex from the cleaned description (0-1 Junior, 2-4 Mid, 5+ Senior).
    IF v_years IS NOT NULL THEN
        IF v_years <= 1 THEN
            seniority := 'Junior / Entry';
        ELSIF v_years <= 4 THEN
            seniority := 'Mid / Intermediate';
        ELSE
            seniority := 'Senior';
        END IF;
        seniority_source := 'years_regex';
        RETURN NEXT;
        RETURN;
    END IF;

    -- Tier 4: unclassified.
    seniority := 'Not specified';
    seniority_source := 'unclassified';
    RETURN NEXT;
END;
$$;

-- Deterministic IT vs Non-IT role domain classifier.
-- Classifies from title (+ structured IT department fallback for generic technical/intern
-- titles) and NEVER inspects description technology mentions so non-IT roles that merely
-- mention software products (e.g. Sales with Salesforce/Python) stay 'Non-IT'.
CREATE OR REPLACE FUNCTION classify_job_role_domain(
    p_title TEXT,
    p_department TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_title TEXT;
    v_dept TEXT;
    v_norm TEXT[];
    v_idx INTEGER;
    c_role_nouns CONSTANT TEXT := '\m(engineers?|developers?|programmers?|architects?|analysts?|scientists?|administrators?|admins?|technicians?|specialists?|interns?|internships?|trainees?|apprentices?)\M';
    c_veto_title CONSTANT TEXT :=
        '\m('
        || 'sales|pre-?sales|presales|sdr|bdr|alliances?|partnerships?|revops|commercial|fundrais\w*|\w*vertrieb\w*'
        || '|business\s+develop\w*|account\s+(?:executive|manager|director|lead|coordinator|specialist|associate|rep\w*)|accountmanagement|key\s+account'
        || '|revenue\s+(?:operations|systems|analytics)|customer\s+(?:success|support|service|experience|care|insights|operations)|call\s+center|booking\s+manager\w*|kaufmann\w*|kauffrau\w*'
        || '|marketing\w*|markom|copywrit\w*|seo|sem'
        || '|content\s+(?:creator\w*|creation|management|market\w*|strateg\w*|writ\w*|specialist\w*)|creative\s+(?:content|strategist)|social\s+media|influencer\s+manager|artist\s+manager'
        || '|brand|communications?|demand\s+generation|campaigns?|public\s+relations|studio\s+et\s+collection|audience\s+development|design\s+(?:researcher|manager)|design\s+system'
        || '|recruit\w*|human\s+resources|hrm|rh|ressources\s+humaines|hr\s+systems'
        || '|talent\s+(?:acquisition|operations|scientist|analytics|partner|specialist|coordinator|sourc\w*)|people\s*(?:&|and)?\s*(?:culture|operations|analytics|partner)|compensation\s*(?:&|and)?\s*benefits'
        || '|founder''?s\s+associate|office\s+(?:coordination|management|coordinator|&\s*team|admin\w*)|executive\s+assistant|administrative|administrativo|asistente\s+administrativo|admissions\s+coordinator|geschäftsführung'
        || '|accounts\s+(?:payable|receivable)|accountant\w*|accounting|bookkeep\w*|payroll|tax|transfer\s+pricing'
        || '|financial\s+(?:crime|risk|analyst|controller|advisor|planning)|fund\s+administration|asset\s+management|credit\s+operations|royalty\s+operations|merchant\s+operations|fraud\s+operations'
        || '|legal|counsel|counselor|attorney|lawyer|paralegal|regulatory'
        || '|procurement|supply\s+chain|warehouse|logistics|lagerarbetare|quantity\s+surveyor'
        || '|clinical\s+research|assistant\s+cra|medical\s+writing|medical\s+research|home\s+health|mental\s+health|rn'
        || '|r[eé]novation\s+[eé]nerg[eé]tique|stockage\s+d''?[eé]nergie|energy\s+efficiency|m[eé]thodes\s+industrielles|combustion|physical\s+safety'
        || '|fitting\s*&\s*quality|supplier\s+quality|ads\s+quality|clinical\s+quality|quality\s+(?:evaluator|inspector|rater|control\s+analyst)'
        || '|language\s+specialist|ai\s+trainers?'
        || ')\M';
    c_it_sw CONSTANT TEXT :=
        '\m(?:'
        || '(?:software|sw|back[- ]?end|front[- ]?end|full[- ]?stack|fullstack|web|mobile|ios|android|embedded|firmware|application|applications|systems?|platform|api|integrations?'
        || '|python|java|javascript|typescript|golang|rust|php|ruby|kotlin|scala|elixir|clojure|haskell|react|vue(?:\.?js)?|angular|node(?:\.?js)?|next(?:\.?js)?|django|fastapi|spring\s*boot|laravel|flutter|linux|kubernetes|k8s|docker|terraform|ansible|aws|azure|gcp|sql|postgres(?:ql)?|mysql|redis|mongodb|kafka|spark|snowflake|databricks|airflow|dbt)\s+(?:[/&,-]\s*)?(?:engineers?|engineering|developers?|developing|programmers?|architects?|interns?|internships?|trainees?|apprentices?)'
        || '|(?:software|sw|back[- ]?end|front[- ]?end|full[- ]?stack|fullstack|web|mobile|ios|android|embedded|firmware|application|applications|platform|api|python|java|javascript|typescript|golang|go|rust|php|ruby|kotlin|swift|scala|elixir|clojure|haskell|react|vue(?:\.?js)?|angular|node(?:\.?js)?|next(?:\.?js)?|django|fastapi|spring\s*boot|laravel|flutter|linux|kubernetes|k8s|docker|terraform|ansible|aws|azure|gcp|sql|postgres(?:ql)?|mysql|redis|mongodb|kafka|spark|snowflake|databricks|airflow|dbt)\s+(?:\w+\s+){0,2}(?:engineers?|developers?|programmers?|architects?)'
        || '|softwareentwickler\w*|anwendungsentwickler\w*|webentwickler\w*|systemutvecklare|mjukvaruutvecklare|fachinformatiker\w*|sviluppatore\s+(?:software|web|full[- ]?stack|back[- ]?end|front[- ]?end)|d[eé]veloppeur\w*\s+(?:logiciel|web|ia|ai|data|full|back|front|mobile|informatique)'
        || '|(?:software|sw)\s+dev|developers?'
        || '|(?:3d\s+graphics|3d\s+vision|flight\s+control|gnc|inertial\s+navigation|drone\s+system\s+validation|terrain\s+following)\M.*\m(?:engineers?|interns?|internships?|developers?)'
        || '|(?:interns?|internships?|stage|stagiaire|werkstudent\w*|trainee)\M.*\m(?:3d\s+graphics|3d\s+vision|flight\s+control|gnc|inertial\s+navigation|drone\s+system\s+validation|terrain\s+following)'
        || ')\M';
    c_it_punct_stack CONSTANT TEXT :=
        '(?:^|[^[:alnum:]_])(?:c\+\+|c#|\.net)\s+(?:[/&,-]\s*)?(?:\w+\s+){0,2}(?:engineers?|engineering|developers?|programmers?|architects?|interns?|internships?|trainees?|apprentices?)\M';
    c_it_data CONSTANT TEXT :=
        '\m(?:'
        || 'data\s+(?:engineers?|engineering|scientists?|science|analysts?|architects?|developers?|platform|infra\w*)|business\s+data\s+analysts?|bi\s+(?:analysts?|developers?|engineers?)|business\s+intelligence\s*(?:analysts?|developers?|engineers?|interns?|internships?|trainees?)?'
        || '|analytics\s+(?:engineers?|engineering|analysts?|developers?|scientists?|graduates?|interns?|internships?)|ai\s*(?:/|&|and)?\s*ml\s+(?:engineers?|developers?|scientists?|architects?|interns?|internships?)|ai\s+(?:engineers?|developers?|scientists?|architects?|systems?)|ml\s+(?:engineers?|developers?|scientists?|architects?)|machine\s+learning\s+(?:engineers?|developers?|scientists?|architects?|interns?|internships?)|data\s*&\s*(?:bi|ai|analytics)\s*(?:interns?|internships?|engineers?|analysts?|trainees?)?'
        || '|analytics\M.*\m(?:graduate|intern|internship|trainee|engineer|developer|analyst|scientist)'
        || '|(?:intern|internship|stage|stagiaire|werkstudent\w*|trainee)\M.*\m(?:generative\s+ai|stable\s+diffusion|machine\s+learning|deep\s+learning|data\s+science|data\s+engineering|llm\w*|ai/ml|mlops)'
        || ')\M';
    c_it_infra CONSTANT TEXT :=
        '\m(?:'
        || '(?:cloud|devops|devsecops|mlops|site\s+reliability|sre|infrastructure|network|networks|security|cybersecurity|infosec|appsec|secops|it\s+security|database|dba|qa|quality\s+assurance|software\s+quality|test|testing|automation|sdet|it\s+support|it\s+infrastructure|technical\s+support|tech\s+support|desktop\s+support|application\s+support|production\s+support|release|build)\s+(?:[/&,-]\s*)?(?:engineers?|engineering|developers?|architects?|specialists?|administrators?|admins?|analysts?|technicians?|interns?|internships?|trainees?|apprentices?)'
        || '|(?:cloud|devops|devsecops|mlops|site\s+reliability|sre|infrastructure|network|networks|security|cybersecurity|infosec|appsec|secops|database|dba|qa|quality\s+assurance|quality|test|testing|automation|sdet|support|implementation|integrations?|release|build)\s+(?:\w+\s+){0,2}(?:engineers?|developers?|architects?)'
        || '|(?:security|cybersecurity|infosec|appsec|secops|implementation|integrations?)\s+(?:\w+\s+){0,2}(?:analysts?|specialists?|administrators?|admins?|technicians?)'
        || '|sysadmin|system\s+administrator|systems\s+administrator|helpdesk|help\s+desk|service\s+desk|pentester|penetration\s+tester|soc\s+analyst|it\s+apprentice|it\s+admin\w*|it\s+specialist|it\s+consultant|it\s+technician|it\s+engineer|it\s+analyst|it\s+architect|informationssicherheits\w*|it[- ]sicherheits\w*|cyber\s*security'
        || ')\M';
BEGIN
    v_norm := ARRAY[p_title, p_department];
    FOR v_idx IN 1 .. 2 LOOP
        v_norm[v_idx] := LOWER(BTRIM(regexp_replace(
            replace(replace(replace(replace(replace(COALESCE(v_norm[v_idx], ''), chr(160), ' '), chr(8217), ''''), chr(8216), ''''), '&amp;', '&'), '&#38;', '&'),
            '\s+', ' ', 'g'
        )));
    END LOOP;
    v_title := v_norm[1];
    v_dept := v_norm[2];

    IF v_title = '' AND v_dept = '' THEN
        RETURN 'Non-IT';
    END IF;

    -- 1. Non-IT veto first: commercial/sales/GTM, marketing/content/communications,
    -- HR/talent/admin, legal/regulatory/financial-ops (never bare 'finance'), physical/clinical/AI-trainer.
    IF v_title ~ c_veto_title
       OR (v_title ~ '\mcompliance\M'
           AND (v_title !~ '\m(security|cybersecurity|infosec|appsec|secops|devsecops)\M'
                OR v_title ~ '\m(aml|regulatory|product\s+compliance|coding\s+compliance|auditor|officer)\M')) THEN
        RETURN 'Non-IT';
    END IF;

    -- 2. Positive IT role families (EN/DE/FR/SV/NL/IT).
    IF v_title ~ c_it_sw
       OR v_title ~ c_it_punct_stack
       OR v_title ~ c_it_data
       OR v_title ~ '^analytics\M'
       OR v_title ~ c_it_infra THEN
        RETURN 'IT';
    END IF;

    -- 3. Structured IT department fallback for generic engineering/intern/analyst titles.
    IF v_dept ~ '\m(it|engineering|development|software|data|analytics|security|sec\s+engineering|infrastructure|devops|platform|platforms|cloud|sre|tech|technology|r&d|research\s*&\s*development|enterprise\s+applications|ai\s+engineering|architecture\s+engineering)\M'
       AND v_dept !~ '\m(sales|commercial|marketing|talent|people|hr|human\s+resources|finance|legal|compliance|regulatory|customer\s+success|customer\s+support|supply\s+chain|operations\s+and\s+business|field\s+operations|merchant\s+operations|advertising|content)\M'
       AND v_title ~ c_role_nouns THEN
        RETURN 'IT';
    END IF;

    RETURN 'Non-IT';
END;
$$;

-- Employer names: strip registry-number prefixes some boards prepend
-- ("200510503Z Thermo Fisher Scientific Pte. Ltd." -> "Thermo Fisher Scientific Pte. Ltd.").
CREATE OR REPLACE FUNCTION normalize_company_name(p_company TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT NULLIF(BTRIM(regexp_replace(COALESCE(p_company, ''), '^\s*\d{8,9}[A-Za-z]\s+(?=\S)', '')), '');
$$;

-- Salary normalization. Amounts are kept in the declared currency/period and normalized to
-- annual EUR through the versioned currency_rates table. Provenance: api_native (structured
-- source fields) or text_regex (explicit amounts in the cleaned description).
CREATE OR REPLACE FUNCTION parse_salary_amount(p_number TEXT, p_k TEXT)
RETURNS NUMERIC
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_num TEXT := BTRIM(COALESCE(p_number, ''));
    v_value NUMERIC;
BEGIN
    IF v_num = '' THEN
        RETURN NULL;
    END IF;
    IF v_num ~ '^\d{1,3}(([.,'']\s?|\s)\d{3})+([.,]\d{1,2})?$' THEN
        -- Grouped thousands ("85,200", "60.000", "35 000", "94, 584"), optional cents.
        v_value := regexp_replace(regexp_replace(v_num, '[.,]\d{1,2}$', ''), '\D', '', 'g')::NUMERIC;
    ELSE
        v_value := replace(v_num, ',', '.')::NUMERIC;
    END IF;
    IF COALESCE(p_k, '') <> '' THEN
        v_value := v_value * 1000;
    END IF;
    RETURN v_value;
END;
$$;

CREATE OR REPLACE FUNCTION normalize_salary_period(p_raw TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT CASE
        WHEN p_raw IS NULL OR BTRIM(p_raw) = '' THEN NULL
        WHEN lower(p_raw) ~ '(hour|\mhr\M|stunde|heure|timme)' THEN 'hour'
        WHEN lower(p_raw) ~ '(month|monat|mois|månad|mese)' THEN 'month'
        WHEN lower(p_raw) ~ '(week|woche|semaine|vecka)' THEN 'week'
        WHEN lower(p_raw) ~ '(\mday\M|daily|\mtag\M|jour)' THEN 'day'
        WHEN lower(p_raw) ~ '(year|annual|annum|\myr\M|jahr|\man\M|\mår\M|anno)' THEN 'year'
        ELSE NULL
    END;
$$;

CREATE OR REPLACE FUNCTION derive_job_salary(
    p_raw_min NUMERIC,
    p_raw_max NUMERIC,
    p_raw_currency TEXT,
    p_raw_period TEXT,
    p_clean_desc TEXT
)
RETURNS TABLE (
    salary_min NUMERIC,
    salary_max NUMERIC,
    salary_currency TEXT,
    salary_period TEXT,
    salary_source TEXT,
    salary_min_eur_year INTEGER,
    salary_max_eur_year INTEGER
)
LANGUAGE plpgsql
STABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    -- Currency markers: symbols with their country prefixes, ISO codes, Scandinavian "kr".
    c_sym CONSTANT TEXT := '(ca\$|c\$|au\$|a\$|nz\$|s\$|us\$|\$|€|£|usd|eur|gbp|chf|cad|aud|nzd|sgd|sek|nok|dkk|pln|inr|kr)';
    c_code CONSTANT TEXT := '(usd|eur|gbp|chf|cad|aud|nzd|sgd|sek|nok|dkk|pln|inr)';
    c_num CONSTANT TEXT := '(\d{1,3}(?:(?:[.,'']\s?|\s)\d{3})+(?:[.,]\d{1,2})?|\d+(?:[.,]\d+)?)';
    c_sep CONSTANT TEXT := '\s*(?:-\s*to\s*-|-|–|—|to|bis|and|à)\s*';
    c_context CONSTANT TEXT := '\m(salary|salaries|compensation|pay|base|gehalt|jahresgehalt|monatsgehalt|vergütung|lön|månadslön|salaire|rémunération|stipendio|ral|retribuzione)\M';
    -- Amounts that are not pay: funding, revenue, perks, equity.
    c_not_pay_before CONSTANT TEXT := '(raised|raise|funding|funded|revenue|valuation|series [a-f]\M|investment|invested|turnover|\marr\M|backed|assets|grant|budget|stock|equity|\mrsu|options|bonus|\mstipends?\M|allowance|reimburs|referral|401)';
    c_not_pay_after CONSTANT TEXT := '^\s*((m|mm|mn|bn|b|million|billion|mio|mrd)\M|(signing|sign-on|sign on|annual|performance|referral|relocation|retention)?\s*(bonus|equity|stock|stipend|allowance|budget|in funding|funding|in revenue|revenue))';
    -- A single amount must end there: no more digits, no "k", no range continuation.
    c_not_range CONSTANT TEXT := '(?!\s?k\M|[.,]?\d|\s*(?:-|–|—|to)\s*[^\s\d]{0,3}\s?\d)';
    c_factor CONSTANT JSONB := '{"year": 1, "month": 12, "week": 52, "day": 260, "hour": 2080}';
    -- Working time ("based on 40 hours per week") is not a pay period.
    c_workload CONSTANT TEXT := '\d+(?:[.,]\d+)?\s*(?:hours?|hrs?|h|stunden|std\.?|heures|timmar)\s*(?:per|a|an|/|pro|par|i)\s*(?:week|woche|semaine|veckan?|month|monat)';
    -- Typographic spaces and hyphens (U+00A0, U+2007, U+2009, U+202F / U+2010-U+2012, U+2212) read as ASCII.
    v_text TEXT := translate(lower(COALESCE(p_clean_desc, '')), '    ‐‑‒−', '    ----');
    v_patterns TEXT[];
    v_kind TEXT;
    v_idx INTEGER;
    v_n INTEGER;
    v_pos INTEGER;
    v_hit TEXT;
    v_m TEXT[];
    v_before TEXT;
    v_after TEXT;
    v_sym TEXT;
    v_code TEXT;
    v_lo NUMERIC;
    v_hi NUMERIC;
    v_period TEXT;
    v_rate NUMERIC;
BEGIN
    salary_min := NULL; salary_max := NULL; salary_currency := NULL; salary_period := NULL;
    salary_source := NULL; salary_min_eur_year := NULL; salary_max_eur_year := NULL;

    IF COALESCE(p_raw_min, p_raw_max) IS NOT NULL AND BTRIM(COALESCE(p_raw_currency, '')) <> '' THEN
        -- Tier 1: structured source fields.
        v_lo := LEAST(COALESCE(p_raw_min, p_raw_max), COALESCE(p_raw_max, p_raw_min));
        v_hi := GREATEST(COALESCE(p_raw_min, p_raw_max), COALESCE(p_raw_max, p_raw_min));
        v_code := upper(BTRIM(p_raw_currency));
        v_period := normalize_salary_period(p_raw_period);
        salary_source := 'api_native';
    ELSE
        -- Tier 2: explicit amounts in the description. Patterns are tried in order; every
        -- occurrence of a pattern is checked against its sentence context before it is accepted.
        v_patterns := ARRAY[
            -- 1: "$85,200 - $144,000 USD", "£50k–£70k", "CA$120,000 - CA$150,000"
            c_sym || '\s?' || c_num || '\s?(k)?' || c_sep || '(?:' || substr(c_sym, 2, length(c_sym) - 2) || ')?\s?' || c_num || '\s?(k)?(?:\s?' || c_code || '(?![[:alpha:]]))?',
            -- 2: "60.000 - 80.000 EUR", "35 000 - 45 000 kr"
            c_num || '\s?(k)?' || c_sep || c_num || '\s?(k)?\s?' || c_sym || '(?![[:alpha:]])',
            -- 3: "Salary: €55,000" (never the start of a range rejected above)
            c_context || '[^.;$€£\d]{0,30}' || c_sym || '\s?' || c_num || '\s?(k)?' || c_not_range,
            -- 4: "Gehalt ab 55.000 EUR"
            c_context || '[^.;$€£\d]{0,30}' || c_num || '\s?(k)?\s?' || c_sym || '(?![[:alpha:]])' || c_not_range
        ];
        <<patterns>>
        FOR v_idx IN 1 .. array_length(v_patterns, 1) LOOP
            FOR v_n IN 1 .. 10 LOOP
                v_pos := regexp_instr(v_text, v_patterns[v_idx], 1, v_n);
                EXIT WHEN v_pos = 0;
                v_hit := regexp_substr(v_text, v_patterns[v_idx], 1, v_n);
                v_m := regexp_match(v_hit, '^' || v_patterns[v_idx]);
                -- Context: the same sentence before the amount, and the text right after it.
                v_before := regexp_replace(substr(v_text, GREATEST(v_pos - 80, 1), v_pos - GREATEST(v_pos - 80, 1)), '^.*[.;!?]\s', '');
                v_after := substr(v_text, v_pos + length(v_hit), 60);
                CONTINUE WHEN v_before ~ c_not_pay_before OR v_after ~ c_not_pay_after;

                IF v_idx = 1 THEN
                    -- A "k" written only on the upper bound applies to both: "$70-80k".
                    v_sym := v_m[1]; v_lo := parse_salary_amount(v_m[2], COALESCE(v_m[3], v_m[5]));
                    v_hi := parse_salary_amount(v_m[4], v_m[5]); v_code := v_m[6];
                ELSIF v_idx = 2 THEN
                    v_lo := parse_salary_amount(v_m[1], COALESCE(v_m[2], v_m[4])); v_hi := parse_salary_amount(v_m[3], v_m[4]);
                    v_sym := v_m[5]; v_code := NULL;
                ELSIF v_idx = 3 THEN
                    v_sym := v_m[2]; v_lo := parse_salary_amount(v_m[3], v_m[4]); v_hi := v_lo; v_code := NULL;
                ELSE
                    v_lo := parse_salary_amount(v_m[2], v_m[3]); v_hi := v_lo; v_sym := v_m[4]; v_code := NULL;
                END IF;
                IF v_hi < v_lo THEN
                    SELECT LEAST(v_lo, v_hi), GREATEST(v_lo, v_hi) INTO v_lo, v_hi;
                END IF;
                CONTINUE WHEN v_lo IS NULL OR v_lo <= 0 OR v_hi > v_lo * 15;

                v_code := upper(COALESCE(v_code, CASE v_sym
                    WHEN '$' THEN 'USD' WHEN 'us$' THEN 'USD' WHEN 'ca$' THEN 'CAD' WHEN 'c$' THEN 'CAD'
                    WHEN 'au$' THEN 'AUD' WHEN 'a$' THEN 'AUD' WHEN 'nz$' THEN 'NZD' WHEN 's$' THEN 'SGD'
                    WHEN '€' THEN 'EUR' WHEN '£' THEN 'GBP' WHEN 'kr' THEN 'SEK'
                    ELSE v_sym END));
                -- Period: right after the amount, else a qualifier earlier in the sentence.
                v_period := COALESCE(
                    normalize_salary_period(substring(regexp_replace(v_after, c_workload, ' ', 'g') FROM
                        '^[^.;]{0,25}?(per hour|/\s?h(?:ou)?r\M|/h\M|hourly|an hour|pro stunde|de l.heure|/heure|per timme|per month|/\s?mo(?:nth)?\M|monthly|a month|pro monat|/monat|monatlich|par mois|/mois|mensuel|per månad|i månaden|al mese|mensile|per week|weekly|per day|daily|/\s?day|day rate|par jour|per year|/\s?y(?:ea)?r\M|annual|annually|per annum|p\.\s?a\.|yearly|a year|pro jahr|/jahr|jährlich|par an\M|annuel|per år|om året|all.anno|annuo)')),
                    normalize_salary_period(substring(v_before FROM
                        '(hourly|stundenlohn|monthly|monatsgehalt|månadslön|day rate|tagessatz|annual|jahresgehalt|\mral\M|yearly)'))
                );
                salary_source := 'text_regex';
                EXIT patterns;
            END LOOP;
        END LOOP;
    END IF;

    IF salary_source IS NULL THEN
        RETURN NEXT;
        RETURN;
    END IF;

    -- No declared period: infer from magnitude (annual pay >= 12k, monthly >= 1k, hourly < 300).
    v_period := COALESCE(v_period, CASE
        WHEN v_hi >= 12000 THEN 'year'
        WHEN v_hi >= 1000 THEN 'month'
        WHEN v_hi < 300 THEN 'hour'
    END);
    SELECT r.eur_per_unit INTO v_rate FROM currency_rates r WHERE r.currency = v_code;

    IF v_period IS NULL OR v_rate IS NULL
       OR round(v_lo * (c_factor->>v_period)::NUMERIC * v_rate) NOT BETWEEN 5000 AND 1000000
       OR round(v_hi * (c_factor->>v_period)::NUMERIC * v_rate) NOT BETWEEN 5000 AND 1000000 THEN
        salary_source := NULL;
        RETURN NEXT;
        RETURN;
    END IF;

    salary_min := v_lo;
    salary_max := v_hi;
    salary_currency := v_code;
    salary_period := v_period;
    salary_min_eur_year := round(v_lo * (c_factor->>v_period)::NUMERIC * v_rate)::INTEGER;
    salary_max_eur_year := round(v_hi * (c_factor->>v_period)::NUMERIC * v_rate)::INTEGER;
    RETURN NEXT;
END;
$$;

-- Dashboard salary band ("Fascia Stipendio") from the annual EUR midpoint; lower bounds inclusive.
CREATE OR REPLACE FUNCTION salary_band_label(p_min_eur_year INTEGER, p_max_eur_year INTEGER)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT CASE
        WHEN p_min_eur_year IS NULL OR p_max_eur_year IS NULL THEN 'Not disclosed'
        WHEN (p_min_eur_year + p_max_eur_year) / 2.0 < 30000 THEN '< 30k'
        WHEN (p_min_eur_year + p_max_eur_year) / 2.0 < 50000 THEN '30k-50k'
        WHEN (p_min_eur_year + p_max_eur_year) / 2.0 < 80000 THEN '50k-80k'
        WHEN (p_min_eur_year + p_max_eur_year) / 2.0 < 120000 THEN '80k-120k'
        ELSE '120k+'
    END;
$$;

-- Technology discovery: capitalised terms listed after skill phrases ("experience with X, Y and Z",
-- "Kenntnisse in X und Y"). Stored per listing (Compute-on-Write, skill_terms); v_tech_candidates
-- drops the terms tech_dictionary already matches, so promoting a term removes it from the candidates.
CREATE OR REPLACE FUNCTION extract_skill_terms(p_clean_desc TEXT)
RETURNS TEXT[]
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    -- Skill-list phrases (EN/DE/FR); the list runs to the end of the clause ("Next.js" keeps its dot).
    c_trigger CONSTANT TEXT := '(?:experience (?:with|in|using|of)|experienced (?:with|in)|proficien(?:t|cy) (?:in|with)|fluent in|knowledge of|familiar(?:ity)? with|expertise (?:in|with)|skilled in|hands-on (?:experience )?with|exposure to|working with|worked with|(?:tech|technology) stack(?: includes?)?|our stack|tools (?:like|such as)|technologies (?:like|such as)|frameworks? (?:like|such as)|languages? (?:like|such as)|platforms? (?:like|such as)|kenntnisse (?:in|von|mit)|erfahrung (?:mit|in)|connaissances? (?:de|en)|maîtrise (?:de|d.))[:\s]+((?:[^.;:!?•\n]|\.(?=[[:alnum:]])){3,200})';
    -- Capitalised words and acronyms that are not technologies (generic nouns, roles, languages, regions).
    c_stop CONSTANT TEXT := '^(a|an|the|and|or|our|your|their|other|similar|modern|strong|solid|good|excellent|basic|advanced|deep|proven|relevant|related|equivalent|etc|e\.g|i\.e|including|such|like|tools?|technologies|frameworks?|languages?|platforms?|systems?|services|solutions|experience|knowledge|skills?|years?|teams?|stakeholders?|customers?|clients?|partners?|data|cloud|software|hardware|engineering|development|design|marketing|sales|finance|operations|product|management|business|enterprise|legal|risk|compliance|compensation|revenue|equity|monitoring|routing|consumption|churn|agile|scrum|kanban|devops|devsecops|mlops|revops|fintech|saas|b2b|b2c|api|apis|ui|ux|crm|erp|kpis?|okrs?|seo|sem|ppc|it|hr|qa|ci|cd|ml|ai|bi|etl|elt|iot|llms?|gpt|nlp|product (management|owner)|customer success|financial institutions?|english|german|french|spanish|italian|dutch|portuguese|swedish|polish|mandarin|chinese|japanese|arabic|hindi|russian|turkish|(native|fluent|business) .*|wort|schrift|europe|emea|apac|latam|americas|us|usa|uk|eu|bachelor.*|master.*|phd|degree|mba|cpa|acca|cfa|office|windows|mac|macos)$';
    v_terms TEXT[] := ARRAY[]::TEXT[];
    v_list TEXT;
    v_token TEXT;
BEGIN
    FOR v_list IN
        SELECT m[1] FROM regexp_matches(COALESCE(p_clean_desc, ''), c_trigger, 'gi') AS m
    LOOP
        FOREACH v_token IN ARRAY regexp_split_to_array(v_list, '\s*(?:,|/|\||\(|\)|(?<!\+)\+(?!\+)|&|\m(?:and|or|und|oder|et|ou|as well as|plus)\M)\s*')
        LOOP
            v_token := BTRIM(regexp_replace(v_token, '^(?:e\.g\.?|i\.e\.?|such as|like|including|the|a|an)\s+', '', 'i'), ' -–:"''“”‘’');
            -- One to three words, each Capitalised / ACRONYM / with . # + digits ("Next.js", "C++", "S3").
            CONTINUE WHEN v_token !~ '^[A-Z0-9][A-Za-z0-9.#+\-]*( [A-Z0-9][A-Za-z0-9.#+\-]*){0,2}$';
            CONTINUE WHEN length(v_token) < 2 OR length(v_token) > 30 OR v_token ~ '^[0-9.+\-]+$';
            CONTINUE WHEN lower(v_token) ~ c_stop;
            IF NOT v_token = ANY (v_terms) THEN
                v_terms := v_terms || v_token;
            END IF;
        END LOOP;
    END LOOP;
    RETURN v_terms;
END;
$$;

-- 6. Compute-on-Write BEFORE trigger (fires derived work only when relevant inputs change).
CREATE OR REPLACE FUNCTION trg_job_listings_compute_derived()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_clean_desc TEXT;
    v_class RECORD;
    v_salary RECORD;
BEGIN
    NEW.source := BTRIM(NEW.source);
    NEW.source_id := BTRIM(NEW.source_id);
    NEW.source_board := COALESCE(BTRIM(NEW.source_board), '');
    IF NEW.source = 'greenhouse' AND NEW.source_board = '' THEN
        NEW.source_board := 'gitlab';
    END IF;
    NEW.title := NULLIF(BTRIM(NEW.title), '');
    NEW.company := normalize_company_name(NEW.company);
    NEW.location := COALESCE(BTRIM(NEW.location), '');
    NEW.url := NULLIF(BTRIM(NEW.url), '');
    NEW.raw_seniority := NULLIF(BTRIM(NEW.raw_seniority), '');
    NEW.removed := COALESCE(NEW.removed, FALSE);

    IF NEW.removed THEN
        NEW.removed_at := COALESCE(NEW.removed_at, NOW());
    ELSE
        NEW.removed_at := NULL;
    END IF;

    IF TG_OP = 'INSERT'
       OR NEW.source IS DISTINCT FROM OLD.source
       OR NEW.title IS DISTINCT FROM OLD.title
       OR NEW.department IS DISTINCT FROM OLD.department
       OR NEW.company IS DISTINCT FROM OLD.company
       OR NEW.location IS DISTINCT FROM OLD.location
       OR NEW.description IS DISTINCT FROM OLD.description
       OR NEW.raw_seniority IS DISTINCT FROM OLD.raw_seniority
       OR NEW.experience_required IS DISTINCT FROM OLD.experience_required
       OR NEW.work_mode IS DISTINCT FROM OLD.work_mode
       OR (NEW.salary_raw_min, NEW.salary_raw_max, NEW.salary_raw_currency, NEW.salary_raw_period)
          IS DISTINCT FROM (OLD.salary_raw_min, OLD.salary_raw_max, OLD.salary_raw_currency, OLD.salary_raw_period)
       OR NEW.search_tsv IS NULL THEN

        NEW.work_mode := derive_job_work_mode(
            NEW.location,
            NEW.title,
            CASE
                WHEN TG_OP = 'INSERT' OR NEW.work_mode IS DISTINCT FROM OLD.work_mode
                    THEN NULLIF(NEW.work_mode, 'Not specified')
                ELSE NULL
            END
        );
        NEW.country_or_area := derive_job_country_or_area(NEW.source, NEW.location);
        NEW.role_domain := classify_job_role_domain(NEW.title, NEW.department);
        v_clean_desc := COALESCE(clean_job_text(COALESCE(NEW.description, '')), '');

        SELECT c.seniority, c.seniority_source, c.min_years_experience
        INTO v_class
        FROM classify_job_seniority(
            NEW.title,
            v_clean_desc,
            NEW.raw_seniority,
            NEW.experience_required
        ) c;

        NEW.seniority := v_class.seniority;
        NEW.seniority_source := v_class.seniority_source;
        NEW.min_years_experience := v_class.min_years_experience;

        SELECT * INTO v_salary
        FROM derive_job_salary(NEW.salary_raw_min, NEW.salary_raw_max, NEW.salary_raw_currency, NEW.salary_raw_period, v_clean_desc);
        NEW.salary_min := v_salary.salary_min;
        NEW.salary_max := v_salary.salary_max;
        NEW.salary_currency := v_salary.salary_currency;
        NEW.salary_period := v_salary.salary_period;
        NEW.salary_source := v_salary.salary_source;
        NEW.salary_min_eur_year := v_salary.salary_min_eur_year;
        NEW.salary_max_eur_year := v_salary.salary_max_eur_year;
        NEW.skill_terms := extract_skill_terms(v_clean_desc);

        NEW.search_tsv :=
            setweight(to_tsvector('simple', COALESCE(NEW.title, '')), 'A')
            || setweight(to_tsvector('simple', COALESCE(NEW.company, '')), 'B')
            || setweight(to_tsvector('simple', v_clean_desc), 'C');
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_job_listings_compute_derived ON job_listings;
CREATE TRIGGER trg_job_listings_compute_derived
BEFORE INSERT OR UPDATE ON job_listings
FOR EACH ROW
EXECUTE FUNCTION trg_job_listings_compute_derived();

-- Re-apply the (re)calibrated derivation functions (seniority, geography, salary, company) to stored rows. Only rows whose derived
-- values actually change are written (zero MVCC churn on an already-calibrated table).
-- work_mode is only upgraded from 'Not specified': explicit source values are not stored
-- separately, so a derived value never overrides one that came from the source.
CREATE OR REPLACE FUNCTION refresh_job_listings_derived()
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_updated INTEGER;
BEGIN
    WITH calc AS (
        SELECT
            j.source,
            j.source_id,
            c.seniority,
            c.seniority_source,
            c.min_years_experience,
            COALESCE(normalize_company_name(j.company), j.company) AS company,
            s.salary_min, s.salary_max, s.salary_currency, s.salary_period, s.salary_source,
            s.salary_min_eur_year, s.salary_max_eur_year,
            extract_skill_terms(d.clean_desc) AS skill_terms,
            derive_job_country_or_area(j.source, j.location) AS country_or_area,
            classify_job_role_domain(j.title, j.department) AS role_domain,
            CASE
                WHEN j.work_mode = 'Not specified' THEN derive_job_work_mode(j.location, j.title, NULL)
                ELSE j.work_mode
            END AS work_mode
        FROM job_listings j
        CROSS JOIN LATERAL (SELECT COALESCE(clean_job_text(COALESCE(j.description, '')), '') AS clean_desc) d
        CROSS JOIN LATERAL classify_job_seniority(j.title, d.clean_desc, j.raw_seniority, j.experience_required) c
        CROSS JOIN LATERAL derive_job_salary(
            j.salary_raw_min, j.salary_raw_max, j.salary_raw_currency, j.salary_raw_period, d.clean_desc
        ) s
    )
    UPDATE job_listings j
    SET seniority = calc.seniority,
        seniority_source = calc.seniority_source,
        min_years_experience = calc.min_years_experience,
        country_or_area = calc.country_or_area,
        work_mode = calc.work_mode,
        role_domain = calc.role_domain,
        company = calc.company,
        salary_min = calc.salary_min,
        salary_max = calc.salary_max,
        salary_currency = calc.salary_currency,
        salary_period = calc.salary_period,
        salary_source = calc.salary_source,
        salary_min_eur_year = calc.salary_min_eur_year,
        salary_max_eur_year = calc.salary_max_eur_year,
        skill_terms = calc.skill_terms
    FROM calc
    WHERE j.source = calc.source
      AND j.source_id = calc.source_id
      AND (j.seniority, j.seniority_source, j.min_years_experience, j.country_or_area, j.work_mode, j.role_domain, j.company,
           j.salary_min, j.salary_max, j.salary_currency, j.salary_period, j.salary_source,
           j.salary_min_eur_year, j.salary_max_eur_year, j.skill_terms)
          IS DISTINCT FROM
          (calc.seniority, calc.seniority_source, calc.min_years_experience, calc.country_or_area, calc.work_mode, calc.role_domain, calc.company,
           calc.salary_min, calc.salary_max, calc.salary_currency, calc.salary_period, calc.salary_source,
           calc.salary_min_eur_year, calc.salary_max_eur_year, calc.skill_terms);

    GET DIAGNOSTICS v_updated = ROW_COUNT;
    RETURN v_updated;
END;
$$;

-- 7. Reusable JSONB batch-upsert interface with IS DISTINCT FROM zero-MVCC-churn guard.
CREATE OR REPLACE FUNCTION upsert_job_listings_batch(p_items JSONB)
RETURNS TABLE (
    processed_count INTEGER,
    inserted_count INTEGER,
    updated_count INTEGER,
    skipped_count INTEGER
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        processed_count := 0;
        inserted_count := 0;
        updated_count := 0;
        skipped_count := 0;
        RETURN NEXT;
        RETURN;
    END IF;

    RETURN QUERY
    WITH raw_items AS (
        SELECT
            BTRIM(COALESCE(x.source, '')) AS source,
            COALESCE(BTRIM(x.source_board), '') AS source_board,
            BTRIM(COALESCE(x.source_id, '')) AS source_id,
            NULLIF(BTRIM(x.title), '') AS title,
            normalize_company_name(x.company) AS company,
            NULLIF(BTRIM(x.location), '') AS location,
            NULLIF(x.description, '') AS description,
            NULLIF(BTRIM(x.url), '') AS url,
            x.source_updated_at,
            x.published_at,
            x.expires_at,
            NULLIF(BTRIM(x.raw_seniority), '') AS raw_seniority,
            x.experience_required,
            NULLIF(BTRIM(x.department), '') AS department,
            -- Feed amounts may arrive as numbers, numeric strings, "" or null: only positive numbers are kept.
            CASE WHEN x.salary_min #>> '{}' ~ '^\s*\d+(\.\d+)?\s*$'
                 THEN NULLIF((x.salary_min #>> '{}')::NUMERIC, 0) END AS salary_raw_min,
            CASE WHEN x.salary_max #>> '{}' ~ '^\s*\d+(\.\d+)?\s*$'
                 THEN NULLIF((x.salary_max #>> '{}')::NUMERIC, 0) END AS salary_raw_max,
            NULLIF(BTRIM(x.salary_currency), '') AS salary_raw_currency,
            NULLIF(BTRIM(x.salary_period), '') AS salary_raw_period,
            COALESCE(
                NULLIF(derive_job_work_mode(NULL, NULL, NULLIF(BTRIM(x.work_mode), '')), 'Not specified'),
                'Not specified'
            ) AS explicit_work_mode
        FROM jsonb_to_recordset(p_items) AS x(
            source TEXT,
            source_board TEXT,
            source_id TEXT,
            title TEXT,
            company TEXT,
            location TEXT,
            description TEXT,
            url TEXT,
            removed BOOLEAN,
            source_updated_at TIMESTAMPTZ,
            published_at TIMESTAMPTZ,
            expires_at TIMESTAMPTZ,
            raw_seniority TEXT,
            experience_required BOOLEAN,
            work_mode TEXT,
            department TEXT,
            salary_min JSONB,
            salary_max JSONB,
            salary_currency TEXT,
            salary_period TEXT
        )
        WHERE BTRIM(COALESCE(x.source, '')) <> ''
          AND BTRIM(COALESCE(x.source_id, '')) <> ''
          AND COALESCE(x.removed, FALSE) IS FALSE
          AND (x.expires_at IS NULL OR x.expires_at > NOW())
    ),
    deduped AS (
        SELECT DISTINCT ON (r.source, r.source_id)
            r.*
        FROM raw_items r
        ORDER BY r.source, r.source_id, r.source_updated_at DESC NULLS LAST
    ),
    upserted AS (
        INSERT INTO job_listings (
            source,
            source_board,
            source_id,
            title,
            company,
            location,
            description,
            url,
            removed,
            last_seen,
            source_updated_at,
            removed_at,
            published_at,
            expires_at,
            raw_seniority,
            experience_required,
            work_mode,
            department,
            salary_raw_min,
            salary_raw_max,
            salary_raw_currency,
            salary_raw_period
        )
        SELECT
            d.source,
            d.source_board,
            d.source_id,
            d.title,
            d.company,
            COALESCE(d.location, ''),
            COALESCE(d.description, ''),
            d.url,
            FALSE,
            NOW(),
            d.source_updated_at,
            NULL,
            d.published_at,
            d.expires_at,
            d.raw_seniority,
            d.experience_required,
            d.explicit_work_mode,
            d.department,
            d.salary_raw_min,
            d.salary_raw_max,
            d.salary_raw_currency,
            d.salary_raw_period
        FROM deduped d
        ON CONFLICT (source, source_id) DO UPDATE SET
            source_board = CASE WHEN EXCLUDED.source_board <> '' THEN EXCLUDED.source_board ELSE job_listings.source_board END,
            title = COALESCE(EXCLUDED.title, job_listings.title),
            company = COALESCE(EXCLUDED.company, job_listings.company),
            location = COALESCE(NULLIF(EXCLUDED.location, ''), job_listings.location),
            description = COALESCE(NULLIF(EXCLUDED.description, ''), job_listings.description),
            url = COALESCE(EXCLUDED.url, job_listings.url),
            removed = FALSE,
            last_seen = NOW(),
            source_updated_at = COALESCE(EXCLUDED.source_updated_at, job_listings.source_updated_at),
            removed_at = NULL,
            published_at = COALESCE(EXCLUDED.published_at, job_listings.published_at),
            expires_at = COALESCE(EXCLUDED.expires_at, job_listings.expires_at),
            raw_seniority = COALESCE(EXCLUDED.raw_seniority, job_listings.raw_seniority),
            experience_required = COALESCE(EXCLUDED.experience_required, job_listings.experience_required),
            department = COALESCE(EXCLUDED.department, job_listings.department),
            -- Structured salary is a single unit: a delivery that carries amounts replaces it.
            salary_raw_min = CASE WHEN COALESCE(EXCLUDED.salary_raw_min, EXCLUDED.salary_raw_max) IS NOT NULL THEN EXCLUDED.salary_raw_min ELSE job_listings.salary_raw_min END,
            salary_raw_max = CASE WHEN COALESCE(EXCLUDED.salary_raw_min, EXCLUDED.salary_raw_max) IS NOT NULL THEN EXCLUDED.salary_raw_max ELSE job_listings.salary_raw_max END,
            salary_raw_currency = CASE WHEN COALESCE(EXCLUDED.salary_raw_min, EXCLUDED.salary_raw_max) IS NOT NULL THEN EXCLUDED.salary_raw_currency ELSE job_listings.salary_raw_currency END,
            salary_raw_period = CASE WHEN COALESCE(EXCLUDED.salary_raw_min, EXCLUDED.salary_raw_max) IS NOT NULL THEN EXCLUDED.salary_raw_period ELSE job_listings.salary_raw_period END,
            work_mode = CASE
                WHEN EXCLUDED.work_mode <> 'Not specified' THEN EXCLUDED.work_mode
                ELSE derive_job_work_mode(
                    COALESCE(NULLIF(EXCLUDED.location, ''), job_listings.location),
                    COALESCE(EXCLUDED.title, job_listings.title),
                    NULL
                )
            END
        WHERE (
            job_listings.source_updated_at IS NULL
            OR EXCLUDED.source_updated_at IS NULL
            OR EXCLUDED.source_updated_at >= job_listings.source_updated_at
        )
          AND (
            (CASE WHEN EXCLUDED.source_board <> '' THEN EXCLUDED.source_board ELSE job_listings.source_board END) IS DISTINCT FROM job_listings.source_board
            OR COALESCE(EXCLUDED.title, job_listings.title) IS DISTINCT FROM job_listings.title
            OR COALESCE(EXCLUDED.company, job_listings.company) IS DISTINCT FROM job_listings.company
            OR COALESCE(NULLIF(EXCLUDED.location, ''), job_listings.location) IS DISTINCT FROM job_listings.location
            OR md5(COALESCE(NULLIF(EXCLUDED.description, ''), job_listings.description, '')) IS DISTINCT FROM md5(COALESCE(job_listings.description, ''))
            OR COALESCE(EXCLUDED.url, job_listings.url) IS DISTINCT FROM job_listings.url
            OR job_listings.removed IS TRUE
            OR COALESCE(EXCLUDED.source_updated_at, job_listings.source_updated_at) IS DISTINCT FROM job_listings.source_updated_at
            OR COALESCE(EXCLUDED.published_at, job_listings.published_at) IS DISTINCT FROM job_listings.published_at
            OR COALESCE(EXCLUDED.expires_at, job_listings.expires_at) IS DISTINCT FROM job_listings.expires_at
            OR COALESCE(EXCLUDED.raw_seniority, job_listings.raw_seniority) IS DISTINCT FROM job_listings.raw_seniority
            OR COALESCE(EXCLUDED.experience_required, job_listings.experience_required) IS DISTINCT FROM job_listings.experience_required
            OR COALESCE(EXCLUDED.department, job_listings.department) IS DISTINCT FROM job_listings.department
            OR (COALESCE(EXCLUDED.salary_raw_min, EXCLUDED.salary_raw_max) IS NOT NULL
                AND (EXCLUDED.salary_raw_min, EXCLUDED.salary_raw_max, EXCLUDED.salary_raw_currency, EXCLUDED.salary_raw_period)
                    IS DISTINCT FROM
                    (job_listings.salary_raw_min, job_listings.salary_raw_max, job_listings.salary_raw_currency, job_listings.salary_raw_period))
            OR (CASE
                WHEN EXCLUDED.work_mode <> 'Not specified' THEN EXCLUDED.work_mode
                ELSE derive_job_work_mode(
                    COALESCE(NULLIF(EXCLUDED.location, ''), job_listings.location),
                    COALESCE(EXCLUDED.title, job_listings.title),
                    NULL
                )
            END) IS DISTINCT FROM job_listings.work_mode
        )
        RETURNING (xmax = 0) AS was_inserted
    )
    SELECT
        (SELECT COUNT(*)::INTEGER FROM deduped) AS processed_count,
        (SELECT COUNT(*)::INTEGER FROM upserted WHERE was_inserted) AS inserted_count,
        (SELECT COUNT(*)::INTEGER FROM upserted WHERE NOT was_inserted) AS updated_count,
        ((SELECT COUNT(*)::INTEGER FROM deduped) - (SELECT COUNT(*)::INTEGER FROM upserted)) AS skipped_count;
END;
$$;

CREATE OR REPLACE FUNCTION parse_timestamptz_in_tz(
    p_value TEXT,
    p_default_tz TEXT DEFAULT 'UTC'
)
RETURNS TIMESTAMPTZ
LANGUAGE plpgsql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_trimmed TEXT := NULLIF(BTRIM(COALESCE(p_value, '')), '');
BEGIN
    IF v_trimmed IS NULL THEN
        RETURN NULL;
    END IF;

    IF v_trimmed ~ '(Z|z|[+-][0-9]{2}:?[0-9]{2})$' THEN
        RETURN v_trimmed::TIMESTAMPTZ;
    END IF;

    RETURN v_trimmed::TIMESTAMP AT TIME ZONE COALESCE(NULLIF(BTRIM(p_default_tz), ''), 'UTC');
END;
$$;

CREATE OR REPLACE FUNCTION apply_job_removals_batch(
    p_source TEXT,
    p_items JSONB,
    p_default_tz TEXT DEFAULT 'UTC'
)
RETURNS TABLE (
    processed_count INTEGER,
    removed_count INTEGER,
    ignored_count INTEGER
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_source TEXT := BTRIM(COALESCE(p_source, ''));
BEGIN
    IF v_source = '' OR p_items IS NULL OR jsonb_typeof(p_items) <> 'array' OR jsonb_array_length(p_items) = 0 THEN
        processed_count := 0;
        removed_count := 0;
        ignored_count := 0;
        RETURN NEXT;
        RETURN;
    END IF;

    RETURN QUERY
    WITH raw_removals AS (
        SELECT
            BTRIM(COALESCE(x.source_id, '')) AS source_id,
            parse_timestamptz_in_tz(x.removed_date, p_default_tz) AS removed_ts,
            parse_timestamptz_in_tz(x.source_updated_at, 'UTC') AS updated_ts
        FROM jsonb_to_recordset(p_items) AS x(
            source_id TEXT,
            removed_date TEXT,
            source_updated_at TEXT
        )
        WHERE BTRIM(COALESCE(x.source_id, '')) <> ''
    ),
    normalized AS (
        SELECT
            r.source_id,
            COALESCE(r.removed_ts, r.updated_ts) AS removed_at_ts,
            COALESCE(r.updated_ts, r.removed_ts) AS order_ts,
            (r.updated_ts IS NOT NULL) AS has_ms_ts
        FROM raw_removals r
    ),
    deduped AS (
        SELECT DISTINCT ON (n.source_id)
            n.source_id,
            n.removed_at_ts,
            n.order_ts,
            n.has_ms_ts
        FROM normalized n
        ORDER BY n.source_id, n.order_ts DESC NULLS LAST
    ),
    updated AS (
        UPDATE job_listings j
        SET removed = TRUE,
            removed_at = COALESCE(j.removed_at, d.removed_at_ts, NOW()),
            source_updated_at = CASE
                WHEN d.order_ts IS NULL THEN j.source_updated_at
                WHEN j.source_updated_at IS NULL THEN d.order_ts
                ELSE GREATEST(j.source_updated_at, d.order_ts)
            END
        FROM deduped d
        WHERE j.source = v_source
          AND j.source_id = d.source_id
          AND (
              j.source_updated_at IS NULL
              OR d.order_ts IS NULL
              OR (d.has_ms_ts AND d.order_ts >= j.source_updated_at)
              OR (NOT d.has_ms_ts AND d.order_ts >= date_trunc('second', j.source_updated_at))
          )
          AND (
              j.removed IS NOT TRUE
              OR j.removed_at IS NULL
          )
        RETURNING j.source_id
    )
    SELECT
        (SELECT COUNT(*)::INTEGER FROM deduped) AS processed_count,
        (SELECT COUNT(*)::INTEGER FROM updated) AS removed_count,
        ((SELECT COUNT(*)::INTEGER FROM deduped) - (SELECT COUNT(*)::INTEGER FROM updated)) AS ignored_count;
END;
$$;

CREATE OR REPLACE FUNCTION record_ingestion_source_daily_status(
    p_source_key TEXT,
    p_status TEXT,
    p_error TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_report_date DATE := (NOW() AT TIME ZONE 'Europe/Rome')::date;
    v_status TEXT := COALESCE(NULLIF(BTRIM(p_status), ''), 'ok');
    v_err TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM ingestion_sources WHERE source_key = p_source_key) THEN
        RETURN;
    END IF;

    IF v_status = 'error' THEN
        v_err := LEFT(COALESCE(NULLIF(BTRIM(p_error), ''), 'Unknown ingestion error'), 1000);
        INSERT INTO ingestion_source_daily_status (
            report_date, source_key, success_runs, error_runs, last_status, last_error, updated_at
        )
        VALUES (v_report_date, p_source_key, 0, 1, 'error', v_err, NOW())
        ON CONFLICT (report_date, source_key) DO UPDATE SET
            error_runs = ingestion_source_daily_status.error_runs + 1,
            last_status = 'error',
            last_error = EXCLUDED.last_error,
            updated_at = NOW();
    ELSE
        INSERT INTO ingestion_source_daily_status (
            report_date, source_key, success_runs, error_runs, last_status, last_error, updated_at
        )
        VALUES (v_report_date, p_source_key, 1, 0, v_status, NULL, NOW())
        ON CONFLICT (report_date, source_key) DO UPDATE SET
            success_runs = ingestion_source_daily_status.success_runs + 1,
            last_status = EXCLUDED.last_status,
            last_error = NULL,
            updated_at = NOW();
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION advance_jobstream_checkpoint(
    p_max_event_ts TIMESTAMPTZ,
    p_run_started_at TIMESTAMPTZ,
    p_batch_count INTEGER
)
RETURNS TABLE (
    source_key TEXT,
    last_checkpoint TIMESTAMPTZ,
    last_status TEXT,
    last_count INTEGER,
    total_runs BIGINT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_ref_now TIMESTAMPTZ := COALESCE(p_run_started_at, NOW());
    v_candidate TIMESTAMPTZ;
BEGIN
    v_candidate := GREATEST(
        CASE
            WHEN p_max_event_ts IS NOT NULL THEN LEAST(p_max_event_ts, NOW())
            ELSE v_ref_now - INTERVAL '2 minutes'
        END,
        v_ref_now - INTERVAL '2 minutes'
    );

    RETURN QUERY
    UPDATE ingestion_sources s
    SET last_checkpoint = GREATEST(
            COALESCE(s.last_checkpoint, '-infinity'::TIMESTAMPTZ),
            v_candidate
        ),
        last_run_at = NOW(),
        last_success_at = NOW(),
        last_status = 'ok',
        last_count = GREATEST(COALESCE(p_batch_count, 0), 0),
        total_runs = s.total_runs + 1,
        consecutive_failures = 0
    WHERE s.source_key = 'jobstream'
    RETURNING s.source_key, s.last_checkpoint, s.last_status, s.last_count, s.total_runs;

    IF FOUND THEN
        PERFORM record_ingestion_source_daily_status('jobstream', 'ok', NULL);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION record_ingestion_source_error(
    p_source_key TEXT,
    p_error TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    UPDATE ingestion_sources
    SET last_run_at = NOW(),
        last_status = 'error',
        last_count = 0,
        total_runs = total_runs + 1,
        consecutive_failures = consecutive_failures + 1,
        last_error_at = NOW(),
        last_error = LEFT(COALESCE(NULLIF(BTRIM(p_error), ''), 'Unknown ingestion error'), 1000)
    WHERE source_key = p_source_key;

    IF FOUND THEN
        PERFORM record_ingestion_source_daily_status(p_source_key, 'error', p_error);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION record_ingestion_source_success(
    p_source_key TEXT,
    p_count INTEGER,
    p_etag TEXT DEFAULT NULL,
    p_last_modified TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    UPDATE ingestion_sources
    SET etag = COALESCE(NULLIF(BTRIM(p_etag), ''), etag),
        last_modified = COALESCE(NULLIF(BTRIM(p_last_modified), ''), last_modified),
        last_run_at = NOW(),
        last_success_at = NOW(),
        last_status = 'ok',
        last_count = GREATEST(COALESCE(p_count, 0), 0),
        total_runs = total_runs + 1,
        consecutive_failures = 0
    WHERE source_key = p_source_key;

    IF FOUND THEN
        PERFORM record_ingestion_source_daily_status(p_source_key, 'ok', NULL);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION record_ingestion_source_304(
    p_source_key TEXT,
    p_etag TEXT DEFAULT NULL,
    p_last_modified TEXT DEFAULT NULL
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    UPDATE ingestion_sources
    SET etag = COALESCE(NULLIF(BTRIM(p_etag), ''), etag),
        last_modified = COALESCE(NULLIF(BTRIM(p_last_modified), ''), last_modified),
        last_run_at = NOW(),
        last_success_at = NOW(),
        last_status = 'not_modified',
        last_count = 0,
        total_runs = total_runs + 1,
        http_304_hits = http_304_hits + 1,
        consecutive_failures = 0
    WHERE source_key = p_source_key;

    IF FOUND THEN
        PERFORM record_ingestion_source_daily_status(p_source_key, 'not_modified', NULL);
    END IF;
END;
$$;

-- Board-scoped snapshot reconciliation for full-snapshot ATS boards (Greenhouse, Lever).
-- Soft-removes active rows of exactly (p_source, p_source_board) whose id is missing from the
-- snapshot. Never deletes; empty/NULL/non-array id lists are a no-op so an empty upstream
-- response can never wipe a board.
CREATE OR REPLACE FUNCTION reconcile_board_snapshot(
    p_source TEXT,
    p_source_board TEXT,
    p_active_ids JSONB
)
RETURNS INTEGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_removed INTEGER;
BEGIN
    IF p_active_ids IS NULL
       OR jsonb_typeof(p_active_ids) <> 'array'
       OR jsonb_array_length(p_active_ids) = 0
       OR BTRIM(COALESCE(p_source, '')) = ''
       OR BTRIM(COALESCE(p_source_board, '')) = '' THEN
        RETURN 0;
    END IF;

    UPDATE job_listings j
    SET removed = TRUE,
        removed_at = COALESCE(j.removed_at, NOW())
    WHERE j.source = BTRIM(p_source)
      AND j.source_board = BTRIM(p_source_board)
      AND j.removed IS FALSE
      AND NOT EXISTS (
          SELECT 1
          FROM jsonb_array_elements_text(p_active_ids) AS a(id)
          WHERE BTRIM(a.id) = j.source_id
      );

    GET DIAGNOSTICS v_removed = ROW_COUNT;
    RETURN v_removed;
END;
$$;

-- Ingest one full HTTP 200 board snapshot from a corporate ATS registered in ingestion_sources:
-- normalise (Greenhouse {jobs:[...]} or Lever [...]), batch-upsert, reconcile the board and
-- record success (with the response ETag / Last-Modified for the next conditional request).
CREATE OR REPLACE FUNCTION ingest_ats_board_snapshot(
    p_source_key TEXT,
    p_body JSONB,
    p_etag TEXT DEFAULT NULL,
    p_last_modified TEXT DEFAULT NULL
)
RETURNS TABLE (
    processed_count INTEGER,
    inserted_count INTEGER,
    updated_count INTEGER,
    skipped_count INTEGER,
    removed_count INTEGER
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_connector TEXT;
    v_board TEXT;
    v_company TEXT;
    v_items JSONB;
    v_up RECORD;
BEGIN
    -- Lever postings carry no employer name: use the registry brand, e.g. 'Lever (Spotify)' -> 'Spotify'.
    SELECT s.connector,
           s.board_token,
           COALESCE(NULLIF(BTRIM(substring(s.display_name FROM '\(([^)]+)\)\s*$')), ''), initcap(s.board_token))
    INTO v_connector, v_board, v_company
    FROM ingestion_sources s
    WHERE s.source_key = p_source_key;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Unknown ingestion source key: %', p_source_key;
    END IF;
    IF v_connector NOT IN ('greenhouse', 'lever') OR BTRIM(v_board) = '' THEN
        RAISE EXCEPTION 'Source % (connector %) is not a corporate ATS board', p_source_key, v_connector;
    END IF;

    IF v_connector = 'greenhouse' THEN
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'source', 'greenhouse',
            'source_board', v_board,
            'source_id', j->>'id',
            'title', j->>'title',
            'company', j->>'company_name',
            'location', j->'location'->>'name',
            'description', j->>'content',
            'url', j->>'absolute_url',
            'source_updated_at', j->>'updated_at',
            'published_at', j->>'first_published',
            'department', j->'departments'->0->>'name'
        )), '[]'::jsonb)
        INTO v_items
        FROM jsonb_array_elements(
            CASE WHEN jsonb_typeof(p_body->'jobs') = 'array' THEN p_body->'jobs' ELSE '[]'::jsonb END
        ) AS t(j)
        WHERE jsonb_typeof(j) = 'object';
    ELSE
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
            'source', 'lever',
            'source_board', v_board,
            'source_id', j->>'id',
            'title', j->>'text',
            'company', v_company,
            'location', j->'categories'->>'location',
            'description', concat_ws(
                E'\n\n',
                COALESCE(NULLIF(BTRIM(j->>'descriptionPlain'), ''), NULLIF(BTRIM(j->>'description'), '')),
                (
                    SELECT string_agg(concat_ws(E'\n', l->>'text', l->>'content'), E'\n\n' ORDER BY l_ord)
                    FROM jsonb_array_elements(
                        CASE WHEN jsonb_typeof(j->'lists') = 'array' THEN j->'lists' ELSE '[]'::jsonb END
                    ) WITH ORDINALITY AS lt(l, l_ord)
                ),
                NULLIF(BTRIM(j->>'additionalPlain'), '')
            ),
            'url', j->>'hostedUrl',
            'published_at', CASE
                WHEN COALESCE(j->>'createdAt', '') ~ '^\d+(\.\d+)?$'
                    THEN to_timestamp((j->>'createdAt')::double precision / 1000.0)
                ELSE NULL
            END,
            'work_mode', j->>'workplaceType',
            'salary_min', j->'salaryRange'->'min',
            'salary_max', j->'salaryRange'->'max',
            'salary_currency', j->'salaryRange'->>'currency',
            'salary_period', j->'salaryRange'->>'interval',
            'department', COALESCE(
                NULLIF(BTRIM(j->'categories'->>'department'), ''),
                NULLIF(BTRIM(j->'categories'->>'team'), '')
            )
        )), '[]'::jsonb)
        INTO v_items
        FROM jsonb_array_elements(
            CASE WHEN jsonb_typeof(p_body) = 'array' THEN p_body ELSE '[]'::jsonb END
        ) AS t(j)
        WHERE jsonb_typeof(j) = 'object';
    END IF;

    SELECT * INTO v_up FROM upsert_job_listings_batch(v_items);

    processed_count := v_up.processed_count;
    inserted_count := v_up.inserted_count;
    updated_count := v_up.updated_count;
    skipped_count := v_up.skipped_count;
    removed_count := reconcile_board_snapshot(
        v_connector,
        v_board,
        (
            SELECT COALESCE(jsonb_agg(i->>'source_id'), '[]'::jsonb)
            FROM jsonb_array_elements(v_items) AS it(i)
            WHERE BTRIM(COALESCE(i->>'source_id', '')) <> ''
        )
    );

    PERFORM record_ingestion_source_success(p_source_key, processed_count, p_etag, p_last_modified);
    RETURN NEXT;
END;
$$;

CREATE OR REPLACE FUNCTION sweep_expired_job_listings()
RETURNS TABLE (
    expired_count INTEGER
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    RETURN QUERY
    WITH swept AS (
        UPDATE job_listings
        SET removed = TRUE,
            removed_at = COALESCE(removed_at, expires_at, NOW())
        WHERE removed IS FALSE
          AND expires_at IS NOT NULL
          AND expires_at <= NOW()
        RETURNING source_id
    )
    SELECT COUNT(*)::INTEGER AS expired_count FROM swept;
END;
$$;

CREATE OR REPLACE FUNCTION select_stale_paginated_urls(
    p_limit INTEGER DEFAULT 15,
    p_stale_after INTERVAL DEFAULT INTERVAL '24 hours'
)
RETURNS TABLE (
    source TEXT,
    source_id TEXT,
    url TEXT
)
LANGUAGE SQL
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT j.source, j.source_id, j.url
    FROM job_listings j
    WHERE j.source IN ('jobicy', 'arbeitnow')
      AND j.removed IS FALSE
      AND j.url IS NOT NULL
      AND BTRIM(j.url) <> ''
      AND (j.last_checked_at IS NULL OR j.last_checked_at <= NOW() - p_stale_after)
    ORDER BY
        j.last_checked_at ASC NULLS FIRST,
        md5(j.source || ':' || j.source_id || ':' || to_char(date_trunc('hour', NOW()), 'YYYYMMDDHH24')),
        j.first_seen ASC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 15), 0), 15);
$$;

CREATE OR REPLACE FUNCTION apply_head_check_results_batch(p_results JSONB)
RETURNS TABLE (
    processed_count INTEGER,
    alive_count INTEGER,
    removed_count INTEGER,
    ignored_count INTEGER
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF p_results IS NULL OR jsonb_typeof(p_results) <> 'array' OR jsonb_array_length(p_results) = 0 THEN
        processed_count := 0;
        alive_count := 0;
        removed_count := 0;
        ignored_count := 0;
        RETURN NEXT;
        RETURN;
    END IF;

    RETURN QUERY
    WITH raw_checks AS (
        SELECT
            BTRIM(COALESCE(x.source, '')) AS source,
            BTRIM(COALESCE(x.source_id, '')) AS source_id,
            x.status_code
        FROM jsonb_to_recordset(p_results) AS x(
            source TEXT,
            source_id TEXT,
            status_code INTEGER
        )
        WHERE BTRIM(COALESCE(x.source, '')) IN ('jobicy', 'arbeitnow')
          AND BTRIM(COALESCE(x.source_id, '')) <> ''
          AND x.status_code IS NOT NULL
    ),
    deduped AS (
        SELECT DISTINCT ON (r.source, r.source_id)
            r.source,
            r.source_id,
            r.status_code
        FROM raw_checks r
        ORDER BY r.source, r.source_id
    ),
    marked_removed AS (
        UPDATE job_listings j
        SET removed = TRUE,
            removed_at = COALESCE(j.removed_at, NOW()),
            last_checked_at = NOW()
        FROM deduped d
        WHERE j.source = d.source
          AND j.source_id = d.source_id
          AND j.removed IS FALSE
          AND d.status_code IN (404, 410)
        RETURNING j.source, j.source_id
    ),
    marked_alive AS (
        UPDATE job_listings j
        SET last_checked_at = NOW()
        FROM deduped d
        WHERE j.source = d.source
          AND j.source_id = d.source_id
          AND j.removed IS FALSE
          AND d.status_code = 200
        RETURNING j.source, j.source_id
    )
    SELECT
        (SELECT COUNT(*)::INTEGER FROM deduped) AS processed_count,
        (SELECT COUNT(*)::INTEGER FROM marked_alive) AS alive_count,
        (SELECT COUNT(*)::INTEGER FROM marked_removed) AS removed_count,
        (
            (SELECT COUNT(*)::INTEGER FROM deduped)
            - (SELECT COUNT(*)::INTEGER FROM marked_alive)
            - (SELECT COUNT(*)::INTEGER FROM marked_removed)
        ) AS ignored_count;
END;
$$;

-- 8. Configurable technology dictionary & materialized job_technologies table.
CREATE TABLE IF NOT EXISTS tech_dictionary (
    tech_name TEXT PRIMARY KEY,
    category TEXT NOT NULL,
    match_regex TEXT NOT NULL,
    strip_regex TEXT,
    case_sensitive BOOLEAN NOT NULL DEFAULT FALSE,
    enabled BOOLEAN NOT NULL DEFAULT TRUE
);

DROP TRIGGER IF EXISTS trg_tech_dictionary_resync ON tech_dictionary;

INSERT INTO tech_dictionary (tech_name, category, match_regex, strip_regex, case_sensitive, enabled)
VALUES
    ('Python',        'Language',      '(^|[^[:alnum:]_])python([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('Go', 'Language', '(^|[^[:alnum:]_])(Go|Golang|golang)([^[:alnum:]_]|$)', 'go[- ]+to[- ]+market|go\s*/\s*no[- ]go|\mno[- ]go\M|\mgo[- ]to\M|\mgo[- ]?getters?\M|\mgo[- ]live\M|\mvinted\s+go\M|\mgo\s+(beyond|deep|deeper|further|ahead|looking|above|back|big|far|faster|together|wild|out)\M|\mas you go\M|\mlet''s go\M|„go“|"go"', TRUE, TRUE),
    ('Ruby',          'Language',      '(^|[^[:alnum:]_])ruby([^[:alnum:]_]|$)',                                 NULL,                  FALSE, TRUE),
    ('Ruby on Rails', 'Framework', '(^|[^[:alnum:]_])([Rr]uby on [Rr]ails|RUBY ON RAILS|Rails)([^[:alnum:]_]|$)', '\m(payment|payments|banking|bank|partner|card|money|switching|power|fpga|asic|guard|safety)\s+rails\M', TRUE, TRUE),
    ('JavaScript',    'Language',      '(^|[^[:alnum:]_])(javascript|ecmascript)([^[:alnum:]_]|$)',              NULL,                  FALSE, TRUE),
    ('TypeScript',    'Language',      '(^|[^[:alnum:]_])typescript([^[:alnum:]_]|$)',                           NULL,                  FALSE, TRUE),
    ('Java',          'Language',      '(^|[^[:alnum:]_])java([^[:alnum:]_]|$)',                                 NULL,                  FALSE, TRUE),
    ('Rust',          'Language',      '(^|[^[:alnum:]_])rust([^[:alnum:]_]|$)',                                 NULL,                  FALSE, TRUE),
    ('C++',           'Language',      '(^|[^[:alnum:]_#+])c\+\+([^[:alnum:]_#+]|$)',                            NULL,                  FALSE, TRUE),
    ('C#',            'Language',      '(^|[^[:alnum:]_#+])c#([^[:alnum:]_#+]|$)',                               NULL,                  FALSE, TRUE),
    ('.NET',          'Framework',     '(^|[^[:alnum:]_]|asp)\.net([^[:alnum:]_]|$)',                            NULL,                  FALSE, TRUE),
    ('Swift',         'Language',      '(^|[^[:alnum:]_])(Swift|SwiftUI)([^[:alnum:]_]|$)',                     NULL,                  TRUE,  TRUE),
    ('Kotlin',        'Language',      '(^|[^[:alnum:]_])kotlin([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('PHP',           'Language',      '(^|[^[:alnum:]_])php([^[:alnum:]_]|$)',                                  NULL,                  FALSE, TRUE),
    ('Scala',         'Language',      '(^|[^[:alnum:]_])scala([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Bash / Shell',  'Language',      '(^|[^[:alnum:]_])(bash|powershell)([^[:alnum:]_]|$)',                    NULL,                  FALSE, TRUE),
    ('React', 'Framework', '(^|[^[:alnum:]_])(React|REACT|ReactJS|React\.js|reactjs|react\.js)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Vue.js',        'Framework',     '(^|[^[:alnum:]_])(vue\.js|vuejs|vue)([^[:alnum:]_]|$)',                  NULL,                  FALSE, TRUE),
    ('Angular',       'Framework',     '(^|[^[:alnum:]_])angular([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Node.js',       'Framework',     '(^|[^[:alnum:]_])(node\.js|nodejs)([^[:alnum:]_]|$)',                    NULL,                  FALSE, TRUE),
    ('Django',        'Framework',     '(^|[^[:alnum:]_])django([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('FastAPI',       'Framework',     '(^|[^[:alnum:]_])fastapi([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Spring Boot',   'Framework',     '(^|[^[:alnum:]_])(spring boot|spring framework)([^[:alnum:]_]|$)',       NULL,                  FALSE, TRUE),
    ('GraphQL',       'API',           '(^|[^[:alnum:]_])graphql([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('AWS',           'Cloud & Infra', '(^|[^[:alnum:]_])(aws|amazon web services)([^[:alnum:]_]|$)',            NULL,                  FALSE, TRUE),
    ('GCP', 'Cloud & Infra', '(^|[^[:alnum:]_])(gcp|google cloud platform|google cloud)([^[:alnum:]_]|$)', '\mich[-,[:space:]]+([[:alpha:]]+[,[:space:]]+){0,3}gcp\M|good clinical practice\s*\(?\s*gcp\s*\)?|gcp\s*\(\s*good clinical practice\s*\)', FALSE, TRUE),
    ('Azure',         'Cloud & Infra', '(^|[^[:alnum:]_])azure([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Kubernetes',    'Cloud & Infra', '(^|[^[:alnum:]_])(kubernetes|k8s|aks|eks|gke)([^[:alnum:]_]|$)',         NULL,                  FALSE, TRUE),
    ('Docker',        'Cloud & Infra', '(^|[^[:alnum:]_])docker([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('Terraform',     'Cloud & Infra', '(^|[^[:alnum:]_])terraform([^[:alnum:]_]|$)',                            NULL,                  FALSE, TRUE),
    ('Ansible',       'Cloud & Infra', '(^|[^[:alnum:]_])ansible([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Helm', 'Cloud & Infra', '(^|[^[:alnum:]_])helm([^[:alnum:]_]|$)', '\m(at|take|takes|taking|took)\s+the\s+helm\M|\mhelm\s+of\M', FALSE, TRUE),
    ('Linux',         'Cloud & Infra', '(^|[^[:alnum:]_])linux([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Git',           'DevOps & Tools','(^|[^[:alnum:]_])git([^[:alnum:]_]|$)',                                  NULL,                  FALSE, TRUE),
    ('GitHub',        'DevOps & Tools','(^|[^[:alnum:]_])github([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('CI/CD',         'DevOps & Tools','(^|[^[:alnum:]_])ci\s*/\s*cd([^[:alnum:]_]|$)',                          NULL,                  FALSE, TRUE),
    ('Prometheus',    'Observability', '(^|[^[:alnum:]_])prometheus([^[:alnum:]_]|$)',                           NULL,                  FALSE, TRUE),
    ('Grafana',       'Observability', '(^|[^[:alnum:]_])grafana([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('SQL',           'Data & DB',     '(^|[^[:alnum:]_])sql([^[:alnum:]_]|$)',                                  NULL,                  FALSE, TRUE),
    ('PostgreSQL',    'Data & DB',     '(^|[^[:alnum:]_])(postgresql|postgres)([^[:alnum:]_]|$)',                NULL,                  FALSE, TRUE),
    ('MySQL',         'Data & DB',     '(^|[^[:alnum:]_])mysql([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Redis',         'Data & DB',     '(^|[^[:alnum:]_])redis([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('MongoDB',       'Data & DB',     '(^|[^[:alnum:]_])mongodb([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Elasticsearch', 'Data & DB',     '(^|[^[:alnum:]_])elasticsearch([^[:alnum:]_]|$)',                        NULL,                  FALSE, TRUE),
    ('Snowflake', 'Data & DB', '(^|[^[:alnum:]_])snowflake([^[:alnum:]_]|$)', '\m(customers|clients|brands|companies|organizations)\s*,?\s+(such as|including|like)\s+[^.;]{0,100}|[^.;]{0,100}\m(rely|relies|trust|trusts)\s+on\M', FALSE, TRUE),
    ('Kafka',         'Data & DB',     '(^|[^[:alnum:]_])kafka([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Spark', 'Data & DB', '(^|[^[:alnum:]_])(Spark|SPARK|PySpark|Pyspark|pyspark|\(py\)spark|spark\s*sql)([^[:alnum:]_]|$)', '\mspark\s+(creativity|conversations?|curiosity|joy|bold|real|innovation|ideas|change|interest|meaningful|debate|excitement|imagination|impact|growth|new)\M', TRUE, TRUE),
    ('RabbitMQ',      'Data & DB',     '(^|[^[:alnum:]_])rabbitmq([^[:alnum:]_]|$)',                             NULL,                  FALSE, TRUE),
    ('dbt',           'Data & DB',     '(^|[^[:alnum:]_])dbt([^[:alnum:]_]|$)',                                  NULL,                  FALSE, TRUE),
    ('AI / LLM', 'AI & ML', '(^|[^[:alnum:]_])(llm|llms|generative ai|genai|machine learning|pytorch|tensorflow|langchain)([^[:alnum:]_]|$)', '\mll\.?b\.?\s*(,|/|and|or)?\s*ll\.?m\.?\M|\mll\.?m\.?\s+(degree|in\s+law)|master of laws', FALSE, TRUE),
    ('Salesforce', 'Enterprise', '(^|[^[:alnum:]_])salesforce([^[:alnum:]_]|$)', '\m(customers|clients|brands|companies|organizations)\s*,?\s+(such as|including|like)\s+[^.;]{0,100}|[^.;]{0,100}\m(rely|relies|trust|trusts)\s+on\M', FALSE, TRUE),
    ('Cisco',         'Networking',    '(^|[^[:alnum:]_])cisco([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('SAP',           'Enterprise',    '(^|[^[:alnum:]_])sap([^[:alnum:]_]|$)',                                  '\msap(''|’)?s\s+([[:alpha:]]+\s+){0,3}(investment|investor|acquisition|backing)',                  FALSE, TRUE),
    -- Issue #7: expansion chosen from live-corpus counts; each entry has a positive and a negative
    -- phrase in tests/verify_salary_tech.sh.
    ('Elixir', 'Language', '(^|[^[:alnum:]_])(Elixir)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Haskell', 'Language', '(^|[^[:alnum:]_])(haskell)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Dart', 'Language', '(^|[^[:alnum:]_])(Dart)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Objective-C', 'Language', '(^|[^[:alnum:]_])(objective-c)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('MATLAB', 'Language', '(^|[^[:alnum:]_])(matlab)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('VBA', 'Language', '(^|[^[:alnum:]_])(VBA)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Solidity', 'Language', '(^|[^[:alnum:]_])(solidity)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Clojure', 'Language', '(^|[^[:alnum:]_])(clojure)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Lua', 'Language', '(^|[^[:alnum:]_])(Lua)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Perl', 'Language', '(^|[^[:alnum:]_])(Perl)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('R', 'Language', '(^|[^[:alnum:]_])(RStudio|R(?= programming| language)|R/Python|Python/R|R (?:and|or) Python|Python (?:and|or) R)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Next.js', 'Framework', '(^|[^[:alnum:]_])(next\.js|nextjs)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Svelte', 'Framework', '(^|[^[:alnum:]_])(svelte(?:kit)?)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Express.js', 'Framework', '(^|[^[:alnum:]_])(express\.js|expressjs)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('NestJS', 'Framework', '(^|[^[:alnum:]_])(nestjs|nest\.js)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Flask', 'Framework', '(^|[^[:alnum:]_])(flask)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Laravel', 'Framework', '(^|[^[:alnum:]_])(laravel)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Symfony', 'Framework', '(^|[^[:alnum:]_])(symfony)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Hibernate', 'Framework', '(^|[^[:alnum:]_])(Hibernate)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Flutter', 'Framework', '(^|[^[:alnum:]_])(flutter)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('React Native', 'Framework', '(^|[^[:alnum:]_])(react native)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Tailwind CSS', 'Framework', '(^|[^[:alnum:]_])(Tailwind(?: ?CSS)?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Redux', 'Framework', '(^|[^[:alnum:]_])(redux)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('jQuery', 'Framework', '(^|[^[:alnum:]_])(jquery)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('WordPress', 'Framework', '(^|[^[:alnum:]_])(wordpress)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('HTML', 'Framework', '(^|[^[:alnum:]_])(HTML5?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('CSS', 'Framework', '(^|[^[:alnum:]_])(CSS3?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Vite', 'Framework', '(^|[^[:alnum:]_])(Vite)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Webpack', 'Framework', '(^|[^[:alnum:]_])(webpack)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('iOS', 'Framework', '(^|[^[:alnum:]_])(iOS)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Android', 'Framework', '(^|[^[:alnum:]_])(android)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('BigQuery', 'Data & DB', '(^|[^[:alnum:]_])(bigquery|big query)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Databricks', 'Data & DB', '(^|[^[:alnum:]_])(databricks)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Airflow', 'Data & DB', '(^|[^[:alnum:]_])(airflow)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Redshift', 'Data & DB', '(^|[^[:alnum:]_])(redshift)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('ClickHouse', 'Data & DB', '(^|[^[:alnum:]_])(clickhouse)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Flink', 'Data & DB', '(^|[^[:alnum:]_])(flink)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Hadoop', 'Data & DB', '(^|[^[:alnum:]_])(hadoop)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Trino / Presto', 'Data & DB', '(^|[^[:alnum:]_])(Trino|Presto(?:DB|SQL)?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Cassandra', 'Data & DB', '(^|[^[:alnum:]_])(Cassandra)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('DynamoDB', 'Data & DB', '(^|[^[:alnum:]_])(dynamodb)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('SQL Server', 'Data & DB', '(^|[^[:alnum:]_])(sql server|mssql|t-sql)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Oracle Database', 'Data & DB', '(^|[^[:alnum:]_])(oracle (?:database|db|sql)|pl/sql)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('SQLite', 'Data & DB', '(^|[^[:alnum:]_])(sqlite)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Firebase', 'Data & DB', '(^|[^[:alnum:]_])(firebase)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Supabase', 'Data & DB', '(^|[^[:alnum:]_])(supabase)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Fivetran', 'Data & DB', '(^|[^[:alnum:]_])(fivetran)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Pandas', 'Data & DB', '(^|[^[:alnum:]_])(pandas)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('NumPy', 'Data & DB', '(^|[^[:alnum:]_])(numpy)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Tableau', 'Data & DB', '(^|[^[:alnum:]_])(Tableau)([^[:alnum:]_]|$)', 'tableaux? de bord', TRUE, TRUE),
    ('Power BI', 'Data & DB', '(^|[^[:alnum:]_])(power ?bi)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Looker', 'Data & DB', '(^|[^[:alnum:]_])(Looker(?: Studio)?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Excel', 'Data & DB', '(^|[^[:alnum:]_])(Excel)([^[:alnum:]_]|$)', '\mexcel(s|led|ling)?\s+(at|in|as|when|under)\M', TRUE, TRUE),
    ('Google Analytics', 'Data & DB', '(^|[^[:alnum:]_])(google analytics|GA4)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Vector databases', 'Data & DB', '(^|[^[:alnum:]_])(pgvector|pinecone|weaviate|qdrant|milvus|chroma ?db|vector (?:database|db|store)s?)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Jenkins', 'DevOps & Tools', '(^|[^[:alnum:]_])(jenkins)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('GitHub Actions', 'DevOps & Tools', '(^|[^[:alnum:]_])(github actions)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('GitLab CI/CD', 'DevOps & Tools', '(^|[^[:alnum:]_])(gitlab[ -]ci(?:/cd)?|gitlab pipelines?)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Argo CD', 'DevOps & Tools', '(^|[^[:alnum:]_])(argo ?cd|argo workflows)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Pulumi', 'Cloud & Infra', '(^|[^[:alnum:]_])(pulumi)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('CloudFormation', 'Cloud & Infra', '(^|[^[:alnum:]_])(cloudformation)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Puppet', 'Cloud & Infra', '(^|[^[:alnum:]_])(Puppet)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('OpenShift', 'Cloud & Infra', '(^|[^[:alnum:]_])(openshift)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Nginx', 'Cloud & Infra', '(^|[^[:alnum:]_])(nginx)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Istio', 'Cloud & Infra', '(^|[^[:alnum:]_])(istio)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Cloudflare', 'Cloud & Infra', '(^|[^[:alnum:]_])(cloudflare)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Vercel', 'Cloud & Infra', '(^|[^[:alnum:]_])(vercel)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('VMware', 'Cloud & Infra', '(^|[^[:alnum:]_])(vmware|vsphere)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Active Directory', 'Cloud & Infra', '(^|[^[:alnum:]_])(active directory|entra id|azure ad)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('HashiCorp Vault', 'Cloud & Infra', '(^|[^[:alnum:]_])(hashicorp vault|vault by hashicorp)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Datadog', 'Observability', '(^|[^[:alnum:]_])(datadog)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Splunk', 'Observability', '(^|[^[:alnum:]_])(splunk)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('New Relic', 'Observability', '(^|[^[:alnum:]_])(new relic)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('OpenTelemetry', 'Observability', '(^|[^[:alnum:]_])(opentelemetry|otel)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('ELK / Kibana', 'Observability', '(^|[^[:alnum:]_])(kibana|logstash|elk stack|elastic stack)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Selenium', 'Testing', '(^|[^[:alnum:]_])(selenium)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Cypress', 'Testing', '(^|[^[:alnum:]_])(Cypress)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Playwright', 'Testing', '(^|[^[:alnum:]_])(playwright)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Jest', 'Testing', '(^|[^[:alnum:]_])(Jest)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('JUnit', 'Testing', '(^|[^[:alnum:]_])(junit)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('pytest', 'Testing', '(^|[^[:alnum:]_])(pytest)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Postman', 'Testing', '(^|[^[:alnum:]_])(Postman)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Jira', 'Productivity & Design', '(^|[^[:alnum:]_])(jira)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Confluence', 'Productivity & Design', '(^|[^[:alnum:]_])(Confluence)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Figma', 'Productivity & Design', '(^|[^[:alnum:]_])(figma)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Slack', 'Productivity & Design', '(^|[^[:alnum:]_])(Slack)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Notion', 'Productivity & Design', '(^|[^[:alnum:]_])(Notion)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Miro', 'Productivity & Design', '(^|[^[:alnum:]_])(miro)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Asana', 'Productivity & Design', '(^|[^[:alnum:]_])(Asana)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Airtable', 'Productivity & Design', '(^|[^[:alnum:]_])(airtable)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Zapier', 'Productivity & Design', '(^|[^[:alnum:]_])(zapier)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Workato', 'Productivity & Design', '(^|[^[:alnum:]_])(workato)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Adobe Creative Cloud', 'Productivity & Design', '(^|[^[:alnum:]_])(photoshop|indesign|after effects|premiere pro|lightroom|adobe illustrator|adobe creative(?: cloud| suite)?)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Microsoft 365', 'Productivity & Design', '(^|[^[:alnum:]_])(ms office|microsoft office|microsoft 365|office 365|m365)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Google Workspace', 'Productivity & Design', '(^|[^[:alnum:]_])(google workspace|g ?suite)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Zoom', 'Productivity & Design', '(^|[^[:alnum:]_])(Zoom)([^[:alnum:]_]|$)', '\mzoom\s+(in|out)\M', TRUE, TRUE),
    ('DocuSign', 'Productivity & Design', '(^|[^[:alnum:]_])(docusign)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('HubSpot', 'Enterprise', '(^|[^[:alnum:]_])(hubspot)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Workday', 'Enterprise', '(^|[^[:alnum:]_])(Workday)([^[:alnum:]_]|$)', '\mworkday\s+(schedule|hours|routine|morning|afternoon)\M', TRUE, TRUE),
    ('Zendesk', 'Enterprise', '(^|[^[:alnum:]_])(zendesk)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('NetSuite', 'Enterprise', '(^|[^[:alnum:]_])(netsuite)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Marketo', 'Enterprise', '(^|[^[:alnum:]_])(marketo)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('ServiceNow', 'Enterprise', '(^|[^[:alnum:]_])(servicenow)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Gainsight', 'Enterprise', '(^|[^[:alnum:]_])(gainsight)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Gong', 'Enterprise', '(^|[^[:alnum:]_])(Gong)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Clari', 'Enterprise', '(^|[^[:alnum:]_])(Clari)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Salesloft', 'Enterprise', '(^|[^[:alnum:]_])(salesloft)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Outreach.io', 'Enterprise', '(^|[^[:alnum:]_])(outreach\.io)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('LinkedIn Sales Navigator', 'Enterprise', '(^|[^[:alnum:]_])(sales navigator)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Intercom', 'Enterprise', '(^|[^[:alnum:]_])(Intercom)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Shopify', 'Enterprise', '(^|[^[:alnum:]_])(shopify)([^[:alnum:]_]|$)', '\m(customers|clients|brands|companies|organizations)\s*,?\s+(such as|including|like)\s+[^.;]{0,100}|[^.;]{0,100}\m(rely|relies|trust|trusts)\s+on\M', FALSE, TRUE),
    ('Stripe', 'Enterprise', '(^|[^[:alnum:]_])(Stripe)([^[:alnum:]_]|$)', '\m(customers|clients|brands|companies|organizations)\s*,?\s+(such as|including|like)\s+[^.;]{0,100}|[^.;]{0,100}\m(rely|relies|trust|trusts)\s+on\M', TRUE, TRUE),
    ('PyTorch', 'AI & ML', '(^|[^[:alnum:]_])(pytorch)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('TensorFlow', 'AI & ML', '(^|[^[:alnum:]_])(tensorflow)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('LangChain', 'AI & ML', '(^|[^[:alnum:]_])(langchain|langgraph)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Hugging Face', 'AI & ML', '(^|[^[:alnum:]_])(hugging ?face)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('OpenAI / ChatGPT', 'AI & ML', '(^|[^[:alnum:]_])(openai|chatgpt|gpt-?[345](?:\.\d)?o?)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Claude', 'AI & ML', '(^|[^[:alnum:]_])(Claude(?: Code)?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Gemini', 'AI & ML', '(^|[^[:alnum:]_])(Gemini)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Cursor', 'AI & ML', '(^|[^[:alnum:]_])(Cursor)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('GitHub Copilot', 'AI & ML', '(^|[^[:alnum:]_])(copilot)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('RAG', 'AI & ML', '(^|[^[:alnum:]_])(RAG|retrieval[- ]augmented generation)([^[:alnum:]_]|$)', '\mrag\s+(status|rating|report)', TRUE, TRUE),
    ('MCP', 'AI & ML', '(^|[^[:alnum:]_])(MCP|model context protocol)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('MLflow', 'AI & ML', '(^|[^[:alnum:]_])(mlflow)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Kubeflow', 'AI & ML', '(^|[^[:alnum:]_])(kubeflow)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Vertex AI', 'AI & ML', '(^|[^[:alnum:]_])(vertex ai)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('SageMaker', 'AI & ML', '(^|[^[:alnum:]_])(sagemaker)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('scikit-learn', 'AI & ML', '(^|[^[:alnum:]_])(scikit-learn|sklearn|scikit)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Keras', 'AI & ML', '(^|[^[:alnum:]_])(keras)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('CUDA', 'AI & ML', '(^|[^[:alnum:]_])(cuda)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('OpenCV', 'AI & ML', '(^|[^[:alnum:]_])(opencv)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('REST APIs', 'API', '(^|[^[:alnum:]_])(RESTful|REST)([^[:alnum:]_]|$)', '\mrest\s+(of|and|assured|easy|days?)\M', TRUE, TRUE),
    ('gRPC', 'API', '(^|[^[:alnum:]_])(grpc)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('OAuth / OIDC', 'API', '(^|[^[:alnum:]_])(oauth2?|openid connect|oidc)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('WebSockets', 'API', '(^|[^[:alnum:]_])(websockets?)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Protobuf', 'API', '(^|[^[:alnum:]_])(protobuf|protocol buffers)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('SIEM', 'Security', '(^|[^[:alnum:]_])(SIEM)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('Okta', 'Security', '(^|[^[:alnum:]_])(okta)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('CrowdStrike', 'Security', '(^|[^[:alnum:]_])(crowdstrike)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Wireshark', 'Security', '(^|[^[:alnum:]_])(wireshark)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('AutoCAD', 'Engineering & CAD', '(^|[^[:alnum:]_])(autocad)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('SolidWorks', 'Engineering & CAD', '(^|[^[:alnum:]_])(solidworks)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('PLC', 'Engineering & CAD', '(^|[^[:alnum:]_])(PLC|SPS-Programmierung|Siemens S7)([^[:alnum:]_]|$)', NULL, TRUE, TRUE),
    ('ROS', 'Engineering & CAD', '(^|[^[:alnum:]_])(ROS2?)([^[:alnum:]_]|$)', NULL, TRUE, TRUE)
ON CONFLICT (tech_name) DO UPDATE SET
    category = EXCLUDED.category,
    match_regex = EXCLUDED.match_regex,
    strip_regex = EXCLUDED.strip_regex,
    case_sensitive = EXCLUDED.case_sensitive,
    enabled = EXCLUDED.enabled;

CREATE TABLE IF NOT EXISTS job_technologies (
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    tech_name TEXT NOT NULL REFERENCES tech_dictionary(tech_name) ON DELETE CASCADE,
    PRIMARY KEY (source, source_id, tech_name),
    FOREIGN KEY (source, source_id) REFERENCES job_listings(source, source_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_job_technologies_tech_name
    ON job_technologies (tech_name, source, source_id);

CREATE OR REPLACE FUNCTION refresh_job_technologies_for_row(
    p_source TEXT,
    p_source_id TEXT,
    p_title TEXT,
    p_description TEXT
)
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_search_text TEXT;
BEGIN
    v_search_text := COALESCE(BTRIM(p_title), '') || ' ' || COALESCE(clean_job_text(COALESCE(p_description, '')), '');

    DELETE FROM job_technologies
    WHERE source = p_source AND source_id = p_source_id;

    INSERT INTO job_technologies (source, source_id, tech_name)
    SELECT p_source, p_source_id, td.tech_name
    FROM tech_dictionary td
    WHERE td.enabled IS TRUE
      AND (
          CASE
              WHEN td.case_sensitive THEN
                  (CASE WHEN td.strip_regex IS NOT NULL THEN regexp_replace(v_search_text, td.strip_regex, ' ', 'gi') ELSE v_search_text END) ~ td.match_regex
              ELSE
                  (CASE WHEN td.strip_regex IS NOT NULL THEN regexp_replace(v_search_text, td.strip_regex, ' ', 'gi') ELSE v_search_text END) ~* td.match_regex
          END
      )
    ON CONFLICT DO NOTHING;
END;
$$;

CREATE OR REPLACE FUNCTION trg_job_listings_sync_tech()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    IF TG_OP = 'INSERT'
       OR NEW.title IS DISTINCT FROM OLD.title
       OR NEW.description IS DISTINCT FROM OLD.description THEN
        PERFORM refresh_job_technologies_for_row(NEW.source, NEW.source_id, NEW.title, NEW.description);
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION resync_all_job_technologies()
RETURNS VOID
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    TRUNCATE job_technologies;
    INSERT INTO job_technologies (source, source_id, tech_name)
    WITH pre AS MATERIALIZED (
        SELECT
            j.source,
            j.source_id,
            COALESCE(BTRIM(j.title), '') || ' ' || COALESCE(clean_job_text(COALESCE(j.description, '')), '') AS search_text
        FROM job_listings j
    )
    SELECT p.source, p.source_id, td.tech_name
    FROM pre p
    JOIN tech_dictionary td ON td.enabled IS TRUE
    WHERE (
        CASE
            WHEN td.case_sensitive THEN
                (CASE WHEN td.strip_regex IS NOT NULL THEN regexp_replace(p.search_text, td.strip_regex, ' ', 'gi') ELSE p.search_text END) ~ td.match_regex
            ELSE
                (CASE WHEN td.strip_regex IS NOT NULL THEN regexp_replace(p.search_text, td.strip_regex, ' ', 'gi') ELSE p.search_text END) ~* td.match_regex
        END
    )
    ON CONFLICT DO NOTHING;
END;
$$;

CREATE OR REPLACE FUNCTION trg_tech_dictionary_resync()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
BEGIN
    PERFORM resync_all_job_technologies();
    RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_job_listings_sync_tech ON job_listings;
CREATE TRIGGER trg_job_listings_sync_tech
AFTER INSERT OR UPDATE OF title, description ON job_listings
FOR EACH ROW
EXECUTE FUNCTION trg_job_listings_sync_tech();

-- Backfill derived Compute-on-Write columns for existing rows missing search_tsv.
UPDATE job_listings
SET search_tsv = NULL
WHERE search_tsv IS NULL;

-- Re-apply the calibrated seniority / geography / work-mode rules to existing rows.
SELECT refresh_job_listings_derived();

-- Ensure job_technologies is in sync for existing rows.
SELECT resync_all_job_technologies();

CREATE TRIGGER trg_tech_dictionary_resync
AFTER INSERT OR UPDATE OR DELETE ON tech_dictionary
FOR EACH STATEMENT
EXECUTE FUNCTION trg_tech_dictionary_resync();

-- 9. Analytical views (all WITH (security_invoker = true), no redundant job_listings self-joins).
DROP VIEW IF EXISTS v_tech_candidates, v_source_health, v_job_listings_table, v_job_technologies, v_job_locations, v_job_listings_enriched;

CREATE VIEW v_job_listings_enriched
WITH (security_invoker = true) AS
SELECT
    j.source,
    j.source_board,
    j.source_id,
    j.title,
    COALESCE(NULLIF(j.company, ''), 'Non specificata') AS company,
    j.location,
    j.work_mode,
    j.country_or_area,
    j.description,
    j.url,
    j.removed,
    j.first_seen,
    j.published_at,
    j.expires_at,
    j.last_seen,
    j.last_checked_at,
    j.source_updated_at,
    j.removed_at,
    j.min_years_experience,
    j.seniority,
    j.seniority_source,
    j.role_domain,
    j.salary_min,
    j.salary_max,
    j.salary_currency,
    j.salary_period,
    j.salary_min_eur_year,
    j.salary_max_eur_year,
    j.salary_source,
    (j.salary_min_eur_year + j.salary_max_eur_year) / 2 AS salary_mid_eur_year,
    salary_band_label(j.salary_min_eur_year, j.salary_max_eur_year) AS salary_band,
    j.search_tsv
FROM job_listings j;

CREATE VIEW v_job_locations
WITH (security_invoker = true) AS
WITH raw_tokens AS (
    SELECT
        j.source,
        j.source_board,
        j.source_id,
        COALESCE(NULLIF(j.company, ''), 'Non specificata') AS company,
        j.seniority,
        j.seniority_source,
        j.work_mode,
        j.role_domain,
        j.removed,
        j.first_seen,
        j.published_at,
        j.search_tsv,
        (j.salary_min_eur_year + j.salary_max_eur_year) / 2 AS salary_mid_eur_year,
        salary_band_label(j.salary_min_eur_year, j.salary_max_eur_year) AS salary_band,
        CASE
            WHEN COALESCE(NULLIF(BTRIM(j.location), ''), '') = '' THEN 'Non specificata'
            ELSE BTRIM(token)
        END AS location_token
    FROM job_listings j
    LEFT JOIN LATERAL regexp_split_to_table(
        CASE WHEN COALESCE(NULLIF(BTRIM(j.location), ''), '') = '' THEN 'Non specificata' ELSE j.location END,
        ';'
    ) AS token ON TRUE
)
SELECT
    source,
    source_board,
    source_id,
    company,
    seniority,
    seniority_source,
    work_mode,
    role_domain,
    removed,
    first_seen,
    published_at,
    search_tsv,
    salary_mid_eur_year,
    salary_band,
    location_token,
    derive_job_country_or_area(source, location_token) AS country_or_area
FROM raw_tokens;

CREATE VIEW v_job_technologies
WITH (security_invoker = true) AS
SELECT
    j.source,
    j.source_board,
    j.source_id,
    j.title,
    COALESCE(NULLIF(j.company, ''), 'Non specificata') AS company,
    j.seniority,
    j.seniority_source,
    j.work_mode,
    j.role_domain,
    j.removed,
    j.first_seen,
    j.published_at,
    j.search_tsv,
    (j.salary_min_eur_year + j.salary_max_eur_year) / 2 AS salary_mid_eur_year,
    salary_band_label(j.salary_min_eur_year, j.salary_max_eur_year) AS salary_band,
    jt.tech_name,
    td.category
FROM job_technologies jt
JOIN job_listings j
  ON j.source = jt.source AND j.source_id = jt.source_id
JOIN tech_dictionary td
  ON td.tech_name = jt.tech_name AND td.enabled IS TRUE;

-- Eliminates redundant self-join on job_listings by joining job_technologies directly.
CREATE VIEW v_job_listings_table
WITH (security_invoker = true) AS
SELECT
    j.source,
    j.source_board,
    j.source_id,
    COALESCE(
        src.attribution_text,
        CASE j.source
            WHEN 'jobicy' THEN 'Jobicy Remote Jobs'
            WHEN 'himalayas' THEN 'Himalayas Remote Jobs'
            WHEN 'arbeitnow' THEN 'Arbeitnow Job Board'
            WHEN 'jobstream' THEN 'Arbetsförmedlingen JobStream'
            WHEN 'greenhouse' THEN 'Greenhouse'
            WHEN 'lever' THEN 'Lever'
            ELSE initcap(j.source)
        END
    ) AS source_attribution,
    j.title,
    COALESCE(NULLIF(j.company, ''), 'Non specificata') AS company,
    j.seniority,
    j.seniority_source,
    j.work_mode,
    j.role_domain,
    j.country_or_area,
    j.location,
    COALESCE(string_agg(td.tech_name, ', ' ORDER BY td.tech_name), '') AS technologies,
    CASE
        WHEN j.salary_source IS NULL THEN ''
        WHEN j.salary_min_eur_year = j.salary_max_eur_year THEN to_char(j.salary_min_eur_year, 'FM999,999,999')
        ELSE to_char(j.salary_min_eur_year, 'FM999,999,999') || ' - ' || to_char(j.salary_max_eur_year, 'FM999,999,999')
    END AS salary_eur_year,
    CASE
        WHEN j.salary_source IS NULL THEN ''
        ELSE j.salary_currency || ' ' || trim_scale(j.salary_min)::TEXT
             || CASE WHEN j.salary_max <> j.salary_min THEN ' - ' || trim_scale(j.salary_max)::TEXT ELSE '' END
             || ' / ' || j.salary_period
    END AS salary_original,
    j.salary_source,
    (j.salary_min_eur_year + j.salary_max_eur_year) / 2 AS salary_mid_eur_year,
    salary_band_label(j.salary_min_eur_year, j.salary_max_eur_year) AS salary_band,
    j.first_seen,
    j.published_at,
    j.last_seen,
    j.removed,
    j.removed_at,
    j.url,
    j.search_tsv
FROM job_listings j
LEFT JOIN LATERAL (
    SELECT s.attribution_text
    FROM ingestion_sources s
    WHERE s.connector = j.source
      AND (s.board_token = '' OR s.board_token = j.source_board)
    ORDER BY (s.board_token = j.source_board) DESC
    LIMIT 1
) src ON TRUE
LEFT JOIN job_technologies jt
  ON jt.source = j.source AND jt.source_id = j.source_id
LEFT JOIN tech_dictionary td
  ON td.tech_name = jt.tech_name AND td.enabled IS TRUE
GROUP BY j.source, j.source_id, src.attribution_text;

CREATE VIEW v_source_health
WITH (security_invoker = true) AS
WITH counts AS (
    SELECT
        source,
        source_board,
        COUNT(*) FILTER (WHERE removed IS FALSE)::BIGINT AS active_count,
        COUNT(*) FILTER (WHERE removed IS TRUE)::BIGINT AS removed_count
    FROM job_listings
    GROUP BY source, source_board
)
SELECT
    s.source_key,
    s.connector,
    s.board_token,
    s.display_name,
    s.attribution_text,
    s.endpoint_url,
    s.poll_interval_minutes,
    s.enabled,
    s.etag,
    s.last_modified,
    s.last_checkpoint,
    s.last_run_at,
    s.last_success_at,
    s.last_status,
    s.last_count,
    s.total_runs,
    s.http_304_hits,
    s.consecutive_failures,
    s.last_error_at,
    s.last_error,
    COALESCE(SUM(c.active_count), 0)::BIGINT AS active_count,
    COALESCE(SUM(c.removed_count), 0)::BIGINT AS removed_count
FROM ingestion_sources s
LEFT JOIN counts c
  ON c.source = s.connector
 AND (s.board_token = '' OR c.source_board = s.board_token)
GROUP BY
    s.source_key, s.connector, s.board_token, s.display_name, s.attribution_text,
    s.endpoint_url, s.poll_interval_minutes, s.enabled, s.etag, s.last_modified,
    s.last_checkpoint, s.last_run_at, s.last_success_at, s.last_status, s.last_count,
    s.total_runs, s.http_304_hits, s.consecutive_failures, s.last_error_at, s.last_error;

-- Technology discovery: skill-list terms that tech_dictionary does not match yet, in >= 3 active
-- listings. Promote one with an INSERT INTO tech_dictionary (the resync trigger tags the listings).
CREATE VIEW v_tech_candidates
WITH (security_invoker = true) AS
WITH terms AS (
    SELECT
        t.term,
        COUNT(*)::BIGINT AS listing_count,
        COUNT(DISTINCT COALESCE(NULLIF(j.company, ''), 'Non specificata'))::BIGINT AS company_count,
        MIN(j.title) AS example_title
    FROM job_listings j
    CROSS JOIN LATERAL unnest(j.skill_terms) AS t(term)
    WHERE j.removed IS FALSE
    GROUP BY t.term
    HAVING COUNT(*) >= 3
)
SELECT terms.term, terms.listing_count, terms.company_count, terms.example_title
FROM terms
WHERE NOT EXISTS (
    SELECT 1
    FROM tech_dictionary td
    WHERE td.enabled IS TRUE
      AND CASE WHEN td.case_sensitive THEN terms.term ~ td.match_regex ELSE terms.term ~* td.match_regex END
);

-- 9b. Daily Junior IT cohort, per-technology mention counts, and source coverage read APIs.
-- All dates use closed/half-open calendar boundaries in Europe/Rome and include both active and
-- removed rows so historical daily counts match Grafana when Status = All.
CREATE OR REPLACE FUNCTION get_daily_source_coverage(
    p_report_date DATE DEFAULT ((NOW() AT TIME ZONE 'Europe/Rome')::date - 1)
)
RETURNS TABLE (
    report_date DATE,
    sources_enabled INTEGER,
    sources_covered INTEGER,
    coverage_status TEXT,
    incomplete_sources TEXT[]
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    WITH params AS (
        SELECT
            COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1) AS report_date,
            (COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1)::timestamp AT TIME ZONE 'Europe/Rome') AS day_start,
            ((COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1) + 1)::timestamp AT TIME ZONE 'Europe/Rome') AS day_end
    ),
    per_source AS (
        SELECT
            s.source_key,
            COALESCE(
                CASE
                    WHEN ds.source_key IS NOT NULL THEN
                        (ds.success_runs > 0 AND ds.last_status <> 'error')
                    ELSE
                        NOT COALESCE(
                            s.last_status = 'error'
                            AND s.last_error_at >= p.day_start
                            AND s.last_error_at < p.day_end,
                            FALSE
                        )
                        AND COALESCE(
                            (s.last_success_at >= p.day_start AND s.last_success_at < p.day_end)
                            OR EXISTS (
                                SELECT 1
                                FROM job_listings j
                                WHERE j.source = s.connector
                                  AND (s.board_token = '' OR j.source_board = s.board_token)
                                  AND j.first_seen >= p.day_start
                                  AND j.first_seen < p.day_end
                            ),
                            FALSE
                        )
                END,
                FALSE
            ) AS is_covered
        FROM params p
        JOIN ingestion_sources s ON s.enabled IS TRUE
        LEFT JOIN ingestion_source_daily_status ds
          ON ds.report_date = p.report_date
         AND ds.source_key = s.source_key
    )
    SELECT
        p.report_date,
        COUNT(ps.source_key)::INTEGER AS sources_enabled,
        COUNT(ps.source_key) FILTER (WHERE ps.is_covered IS TRUE)::INTEGER AS sources_covered,
        CASE
            WHEN COUNT(ps.source_key) > 0
             AND COUNT(ps.source_key) FILTER (WHERE ps.is_covered IS TRUE) = COUNT(ps.source_key)
                THEN 'complete'
            ELSE 'incomplete'
        END AS coverage_status,
        COALESCE(
            array_agg(ps.source_key ORDER BY ps.source_key)
                FILTER (WHERE ps.source_key IS NOT NULL AND ps.is_covered IS NOT TRUE),
            ARRAY[]::TEXT[]
        ) AS incomplete_sources
    FROM params p
    LEFT JOIN per_source ps ON TRUE
    GROUP BY p.report_date;
$$;

CREATE OR REPLACE FUNCTION get_daily_junior_it_tech_counts(
    p_report_date DATE DEFAULT ((NOW() AT TIME ZONE 'Europe/Rome')::date - 1)
)
RETURNS TABLE (
    report_date DATE,
    tech_name TEXT,
    category TEXT,
    mention_count INTEGER,
    cohort_size INTEGER,
    is_majority BOOLEAN,
    tech_rank INTEGER
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    WITH params AS (
        SELECT
            COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1) AS report_date,
            (COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1)::timestamp AT TIME ZONE 'Europe/Rome') AS day_start,
            ((COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1) + 1)::timestamp AT TIME ZONE 'Europe/Rome') AS day_end
    ),
    cohort AS (
        SELECT DISTINCT j.source, j.source_id
        FROM params p
        JOIN v_job_listings_enriched j
          ON j.seniority = 'Junior / Entry'
         AND j.role_domain = 'IT'
         AND j.first_seen >= p.day_start
         AND j.first_seen < p.day_end
    ),
    cohort_tot AS (
        SELECT COUNT(*)::INTEGER AS cohort_size
        FROM cohort
    )
    SELECT
        p.report_date,
        vt.tech_name,
        vt.category,
        COUNT(DISTINCT (vt.source, vt.source_id))::INTEGER AS mention_count,
        ct.cohort_size,
        (ct.cohort_size >= 2 AND COUNT(DISTINCT (vt.source, vt.source_id)) * 2 > ct.cohort_size) AS is_majority,
        DENSE_RANK() OVER (ORDER BY COUNT(DISTINCT (vt.source, vt.source_id)) DESC)::INTEGER AS tech_rank
    FROM params p
    CROSS JOIN cohort_tot ct
    JOIN v_job_technologies vt
      ON EXISTS (
          SELECT 1
          FROM cohort c
          WHERE c.source = vt.source AND c.source_id = vt.source_id
      )
    GROUP BY p.report_date, vt.tech_name, vt.category, ct.cohort_size
    ORDER BY mention_count DESC, vt.tech_name ASC;
$$;

CREATE OR REPLACE FUNCTION get_daily_junior_it_cohort_summary(
    p_report_date DATE DEFAULT ((NOW() AT TIME ZONE 'Europe/Rome')::date - 1)
)
RETURNS TABLE (
    report_date DATE,
    timezone TEXT,
    cohort_size INTEGER,
    listings_with_tech INTEGER,
    listings_without_tech INTEGER,
    sources_enabled INTEGER,
    sources_covered INTEGER,
    coverage_status TEXT,
    incomplete_sources TEXT[],
    technologies JSONB
)
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    WITH params AS (
        SELECT
            COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1) AS report_date,
            (COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1)::timestamp AT TIME ZONE 'Europe/Rome') AS day_start,
            ((COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1) + 1)::timestamp AT TIME ZONE 'Europe/Rome') AS day_end
    ),
    cohort AS (
        SELECT DISTINCT j.source, j.source_id
        FROM params p
        JOIN v_job_listings_enriched j
          ON j.seniority = 'Junior / Entry'
         AND j.role_domain = 'IT'
         AND j.first_seen >= p.day_start
         AND j.first_seen < p.day_end
    ),
    counts AS (
        SELECT
            COUNT(*)::INTEGER AS cohort_size,
            COUNT(*) FILTER (
                WHERE EXISTS (
                    SELECT 1
                    FROM v_job_technologies vt
                    WHERE vt.source = c.source AND vt.source_id = c.source_id
                )
            )::INTEGER AS listings_with_tech
        FROM cohort c
    ),
    cov AS (
        SELECT cov_row.*
        FROM params p
        CROSS JOIN LATERAL get_daily_source_coverage(p.report_date) cov_row
    ),
    techs AS (
        SELECT
            COALESCE(
                jsonb_agg(
                    jsonb_build_object(
                        'tech_name', t.tech_name,
                        'category', t.category,
                        'mention_count', t.mention_count,
                        'cohort_size', t.cohort_size,
                        'is_majority', t.is_majority,
                        'tech_rank', t.tech_rank
                    )
                    ORDER BY t.mention_count DESC, t.tech_name ASC
                ),
                '[]'::jsonb
            ) AS technologies
        FROM params p
        CROSS JOIN LATERAL get_daily_junior_it_tech_counts(p.report_date) t
    )
    SELECT
        cov.report_date,
        'Europe/Rome'::TEXT AS timezone,
        cnt.cohort_size,
        cnt.listings_with_tech,
        (cnt.cohort_size - cnt.listings_with_tech) AS listings_without_tech,
        cov.sources_enabled,
        cov.sources_covered,
        cov.coverage_status,
        cov.incomplete_sources,
        techs.technologies
    FROM counts cnt
    CROSS JOIN cov
    CROSS JOIN techs;
$$;

-- 9c. Persisted daily digest report store, deterministic template, verifier & single-call claim APIs.
CREATE TABLE IF NOT EXISTS daily_junior_it_digests (
    report_date DATE PRIMARY KEY,
    timezone TEXT NOT NULL DEFAULT 'Europe/Rome',
    cohort_size INTEGER NOT NULL CHECK (cohort_size >= 0),
    listings_with_tech INTEGER NOT NULL CHECK (listings_with_tech >= 0),
    coverage_status TEXT NOT NULL CHECK (coverage_status IN ('complete', 'incomplete')),
    incomplete_sources TEXT[] NOT NULL DEFAULT ARRAY[]::TEXT[],
    cohort_summary JSONB NOT NULL,
    message_text TEXT NOT NULL,
    generation_mode TEXT NOT NULL CHECK (generation_mode IN ('llm', 'template_fallback')),
    fallback_reason TEXT,
    llm_endpoint TEXT,
    llm_model TEXT,
    llm_call_count INTEGER NOT NULL DEFAULT 0 CHECK (llm_call_count BETWEEN 0 AND 1),
    generated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    delivery_status TEXT NOT NULL DEFAULT 'pending' CHECK (delivery_status IN ('pending', 'delivered', 'failed')),
    delivered_at TIMESTAMPTZ,
    delivery_attempts INTEGER NOT NULL DEFAULT 0 CHECK (delivery_attempts >= 0),
    telegram_chat_id TEXT,
    telegram_message_id TEXT,
    last_delivery_error TEXT,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_daily_digest_delivery_consistency CHECK ((delivery_status = 'delivered') = (delivered_at IS NOT NULL))
);

DROP VIEW IF EXISTS v_daily_junior_it_digests;
CREATE VIEW v_daily_junior_it_digests
WITH (security_invoker = true) AS
SELECT
    d.report_date,
    d.timezone,
    d.cohort_size,
    d.listings_with_tech,
    (d.cohort_size - d.listings_with_tech) AS listings_without_tech,
    d.coverage_status,
    d.incomplete_sources,
    d.cohort_summary,
    d.message_text,
    d.generation_mode,
    d.fallback_reason,
    d.llm_endpoint,
    d.llm_model,
    d.llm_call_count,
    d.generated_at,
    d.delivery_status,
    d.delivered_at,
    d.delivery_attempts,
    d.telegram_chat_id,
    d.telegram_message_id,
    d.last_delivery_error,
    d.updated_at
FROM daily_junior_it_digests d
ORDER BY d.report_date DESC;

CREATE OR REPLACE FUNCTION escape_regex_literal(p_text TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
STRICT
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(
        p_text,
        '\', '\\'),
        '.', '\.'),
        '+', '\+'),
        '*', '\*'),
        '?', '\?'),
        '^', '\^'),
        '$', '\$'),
        '(', '\('),
        ')', '\)'),
        '[', '\['),
        ']', '\]'),
        '{', '\{'),
        '}', '\}'),
        '|', '\|');
$$;

CREATE OR REPLACE FUNCTION render_daily_junior_it_digest_template(p_summary JSONB)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_report_date TEXT := COALESCE(NULLIF(BTRIM(p_summary->>'report_date'), ''), 'unknown-date');
    v_tz TEXT := COALESCE(NULLIF(BTRIM(p_summary->>'timezone'), ''), 'Europe/Rome');
    v_cohort_size INTEGER := GREATEST(COALESCE((p_summary->>'cohort_size')::INTEGER, 0), 0);
    v_listings_with_tech INTEGER := GREATEST(COALESCE((p_summary->>'listings_with_tech')::INTEGER, 0), 0);
    v_sources_enabled INTEGER := GREATEST(COALESCE((p_summary->>'sources_enabled')::INTEGER, 0), 0);
    v_sources_covered INTEGER := GREATEST(COALESCE((p_summary->>'sources_covered')::INTEGER, 0), 0);
    v_coverage_status TEXT := COALESCE(NULLIF(BTRIM(p_summary->>'coverage_status'), ''), 'complete');
    v_incomplete_list TEXT;
    v_techs JSONB := COALESCE(p_summary->'ranked_technologies', p_summary->'technologies', '[]'::jsonb);
    v_tech_items TEXT[] := ARRAY[]::TEXT[];
    v_maj_items TEXT[] := ARRAY[]::TEXT[];
    v_tech RECORD;
    v_tech_clause TEXT;
    v_maj_clause TEXT := '';
    v_cov_note TEXT := '';
    v_listing_noun TEXT;
BEGIN
    SELECT COALESCE(string_agg(BTRIM(s.src_val), ', ' ORDER BY s.ord), '')
    INTO v_incomplete_list
    FROM jsonb_array_elements_text(
        CASE WHEN jsonb_typeof(p_summary->'incomplete_sources') = 'array'
             THEN p_summary->'incomplete_sources'
             ELSE '[]'::jsonb
        END
    ) WITH ORDINALITY AS s(src_val, ord)
    WHERE BTRIM(s.src_val) <> '';

    IF v_coverage_status = 'incomplete' THEN
        IF v_incomplete_list <> '' THEN
            v_cov_note := format(
                ' Note: source coverage was incomplete (%s/%s enabled sources reported cleanly; missing or errored: %s).',
                v_sources_covered, v_sources_enabled, v_incomplete_list
            );
        ELSE
            v_cov_note := format(
                ' Note: source coverage was incomplete (%s/%s enabled sources reported cleanly).',
                v_sources_covered, v_sources_enabled
            );
        END IF;
    END IF;

    IF v_cohort_size = 0 THEN
        RETURN format(
            'Daily Junior IT Digest (%s, %s): 0 junior IT listings were collected across the configured sources.%s',
            v_report_date, v_tz, v_cov_note
        );
    END IF;

    v_listing_noun := CASE WHEN v_cohort_size = 1 THEN 'listing' ELSE 'listings' END;

    IF jsonb_typeof(v_techs) <> 'array' OR jsonb_array_length(v_techs) = 0 THEN
        RETURN format(
            'Daily Junior IT Digest (%s, %s): %s junior IT %s collected; none mentioned a recognized dictionary technology.%s',
            v_report_date, v_tz, v_cohort_size, v_listing_noun, v_cov_note
        );
    END IF;

    FOR v_tech IN
        SELECT
            t.elem->>'tech_name' AS tech_name,
            COALESCE((t.elem->>'mention_count')::INTEGER, 0) AS mention_count
        FROM jsonb_array_elements(v_techs) WITH ORDINALITY AS t(elem, ord)
        WHERE t.ord <= 5
          AND NULLIF(BTRIM(t.elem->>'tech_name'), '') IS NOT NULL
        ORDER BY t.ord
    LOOP
        v_tech_items := v_tech_items || format('%s (%s/%s)', v_tech.tech_name, v_tech.mention_count, v_cohort_size);
        IF v_cohort_size >= 2 AND v_tech.mention_count * 2 > v_cohort_size THEN
            v_maj_items := v_maj_items || v_tech.tech_name;
        END IF;
    END LOOP;

    IF COALESCE(array_length(v_tech_items, 1), 0) = 0 THEN
        RETURN format(
            'Daily Junior IT Digest (%s, %s): %s junior IT %s collected; none mentioned a recognized dictionary technology.%s',
            v_report_date, v_tz, v_cohort_size, v_listing_noun, v_cov_note
        );
    ELSIF array_length(v_tech_items, 1) = 1 THEN
        v_tech_clause := v_tech_items[1];
    ELSIF array_length(v_tech_items, 1) = 2 THEN
        v_tech_clause := v_tech_items[1] || ' and ' || v_tech_items[2];
    ELSE
        v_tech_clause := array_to_string(v_tech_items[1:array_length(v_tech_items, 1) - 1], ', ')
                         || ', and ' || v_tech_items[array_length(v_tech_items, 1)];
    END IF;

    IF COALESCE(array_length(v_maj_items, 1), 0) = 1 THEN
        v_maj_clause := format(' %s appears in a majority of listings.', v_maj_items[1]);
    ELSIF COALESCE(array_length(v_maj_items, 1), 0) = 2 THEN
        v_maj_clause := format(' %s and %s each appear in a majority of listings.', v_maj_items[1], v_maj_items[2]);
    ELSIF COALESCE(array_length(v_maj_items, 1), 0) > 2 THEN
        v_maj_clause := format(
            ' %s, and %s each appear in a majority of listings.',
            array_to_string(v_maj_items[1:array_length(v_maj_items, 1) - 1], ', '),
            v_maj_items[array_length(v_maj_items, 1)]
        );
    END IF;

    RETURN format(
        'Daily Junior IT Digest (%s, %s): %s junior IT %s collected (%s with recognized technologies). Most frequently mentioned technologies: %s.%s Counts reflect listing frequency only.%s',
        v_report_date,
        v_tz,
        v_cohort_size,
        v_listing_noun,
        v_listings_with_tech,
        v_tech_clause,
        v_maj_clause,
        v_cov_note
    );
END;
$$;

CREATE OR REPLACE FUNCTION verify_daily_junior_it_digest_text(
    p_text TEXT,
    p_summary JSONB
)
RETURNS TABLE (
    is_valid BOOLEAN,
    rejection_reason TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_text TEXT := BTRIM(COALESCE(p_text, ''));
    v_report_date TEXT := BTRIM(COALESCE(p_summary->>'report_date', ''));
    v_cohort_size INTEGER := GREATEST(COALESCE((p_summary->>'cohort_size')::INTEGER, 0), 0);
    v_listings_with_tech INTEGER := GREATEST(COALESCE((p_summary->>'listings_with_tech')::INTEGER, 0), 0);
    v_sources_enabled INTEGER := GREATEST(COALESCE((p_summary->>'sources_enabled')::INTEGER, 0), 0);
    v_sources_covered INTEGER := GREATEST(COALESCE((p_summary->>'sources_covered')::INTEGER, 0), 0);
    v_coverage_status TEXT := COALESCE(NULLIF(BTRIM(p_summary->>'coverage_status'), ''), 'complete');
    v_techs JSONB := COALESCE(p_summary->'ranked_technologies', p_summary->'technologies', '[]'::jsonb);
    v_incomplete_sources TEXT[] := ARRAY[]::TEXT[];
    v_top_names TEXT[] := ARRAY[]::TEXT[];
    v_top_counts INTEGER[] := ARRAY[]::INTEGER[];
    v_top_maj BOOLEAN[] := ARRAY[]::BOOLEAN[];
    v_top_cs BOOLEAN[] := ARRAY[]::BOOLEAN[];
    v_top_patterns TEXT[] := ARRAY[]::TEXT[];
    v_top_flags TEXT[] := ARRAY[]::TEXT[];
    v_top_count INTEGER := 0;
    v_text_no_dates TEXT;
    v_masked_no_dates TEXT;
    v_frac_scan TEXT;
    v_tech_base TEXT;
    v_probe TEXT;
    v_sent_clean TEXT;
    v_pattern TEXT;
    v_flags TEXT;
    v_left_bound TEXT;
    v_right_bound TEXT;
    v_placeholder TEXT;
    v_idx INTEGER;
    v_pos INTEGER;
    v_exact_matches INTEGER;
    v_num INTEGER;
    v_den INTEGER;
    v_sep TEXT;
    v_has_maj_tech BOOLEAN;
    v_has_non_maj_tech BOOLEAN;
    v_top_row RECORD;
    v_match RECORD;
    v_sentence_row RECORD;
    v_dict_row RECORD;
BEGIN
    IF v_text = '' THEN
        RETURN QUERY SELECT FALSE, 'empty_message'::TEXT; RETURN;
    END IF;
    IF char_length(v_text) < 20 OR char_length(v_text) > 1200 THEN
        RETURN QUERY SELECT FALSE, 'invalid_length'::TEXT; RETURN;
    END IF;
    IF v_text ~ '```' THEN
        RETURN QUERY SELECT FALSE, 'contains_code_fence'::TEXT; RETURN;
    END IF;
    IF v_text ~* 'https?://' THEN
        RETURN QUERY SELECT FALSE, 'contains_url'::TEXT; RETURN;
    END IF;
    IF v_text ~* '\m(mandatory|required|must[- ]?have|must know|essential|prerequisite|prerequisites|necessary skill|required skill|need to know|requirements?)\M' THEN
        RETURN QUERY SELECT FALSE, 'mandatory_skill_claim'::TEXT; RETURN;
    END IF;

    IF v_report_date = '' OR position(v_report_date IN v_text) = 0 THEN
        RETURN QUERY SELECT FALSE, 'missing_report_date'::TEXT; RETURN;
    END IF;
    IF EXISTS (
        SELECT 1
        FROM regexp_matches(v_text, '\m(\d{4}-\d{2}-\d{2})\M', 'g') AS dm
        WHERE dm[1] <> v_report_date
    ) THEN
        RETURN QUERY SELECT FALSE, 'wrong_report_date'::TEXT; RETURN;
    END IF;

    v_text_no_dates := regexp_replace(v_text, '\m\d{4}-\d{2}-\d{2}\M', ' __DATE__ ', 'g');

    IF v_text !~* '\mjunior\M' OR v_text !~* '\mit\M' THEN
        RETURN QUERY SELECT FALSE, 'missing_junior_it_label'::TEXT; RETURN;
    END IF;
    IF v_text_no_dates !~ ('\m' || v_cohort_size::TEXT || '\M') THEN
        RETURN QUERY SELECT FALSE, 'missing_cohort_size'::TEXT; RETURN;
    END IF;
    IF EXISTS (
        SELECT 1
        FROM regexp_matches(
            v_text_no_dates,
            '\m(\d+)\s+(?:(?:new|collected|total|tracked|active|daily|eligible)\s+)?junior(?:\s*/\s*entry)?(?:\s+it)?\s+(?:it\s+)?(?:listings?|roles?|postings?|jobs?|offers?|positions?)\M',
            'gi'
        ) AS cm
        WHERE (cm[1])::INTEGER <> v_cohort_size
    ) OR EXISTS (
        SELECT 1
        FROM regexp_matches(
            v_text_no_dates,
            '\m(\d+)\s+(?:(?:new|collected|total|tracked|active|daily|eligible)\s+)?junior(?:\s*/\s*entry)?\s+it\M',
            'gi'
        ) AS cm
        WHERE (cm[1])::INTEGER <> v_cohort_size
    ) OR EXISTS (
        SELECT 1
        FROM regexp_matches(v_text_no_dates, '\mcohort(?:\s+size)?\s*[:=]?\s*(\d+)\M', 'gi') AS cm
        WHERE (cm[1])::INTEGER <> v_cohort_size
    ) THEN
        RETURN QUERY SELECT FALSE, 'altered_cohort_size'::TEXT; RETURN;
    END IF;

    IF v_coverage_status = 'incomplete' THEN
        IF v_text !~* '(\m(incomplete|partial|missing|unavailable|errored|failed)\M[^.]{0,60}\m(coverage|sources?)\M|\m(coverage|sources?)\M[^.]{0,60}\m(incomplete|partial|missing|unavailable|errored|failed)\M)' THEN
            RETURN QUERY SELECT FALSE, 'missing_incomplete_coverage_warning'::TEXT; RETURN;
        END IF;
    ELSE
        IF v_text ~* '(\m(incomplete|partial)\M[^.]{0,40}\m(coverage|sources?)\M|\m(coverage|sources?)\M[^.]{0,40}\m(incomplete|partial)\M)'
           OR (
               v_text ~* '\m(missing|unavailable|errored|failed)\M[^.]{0,30}\msources?\M'
               AND v_text !~* '\mno\s+(missing|unavailable|errored|failed)\s+sources?\M'
           ) THEN
            RETURN QUERY SELECT FALSE, 'false_incomplete_coverage_claim'::TEXT; RETURN;
        END IF;
    END IF;

    SELECT COALESCE(array_agg(BTRIM(s.src_val) ORDER BY char_length(BTRIM(s.src_val)) DESC, s.ord ASC), ARRAY[]::TEXT[])
    INTO v_incomplete_sources
    FROM jsonb_array_elements_text(
        CASE WHEN jsonb_typeof(p_summary->'incomplete_sources') = 'array'
             THEN p_summary->'incomplete_sources'
             ELSE '[]'::jsonb
        END
    ) WITH ORDINALITY AS s(src_val, ord)
    WHERE BTRIM(s.src_val) <> '';

    IF jsonb_typeof(v_techs) = 'array' THEN
        FOR v_top_row IN
            SELECT
                BTRIM(t.elem->>'tech_name') AS tech_name,
                COALESCE((t.elem->>'mention_count')::INTEGER, 0) AS mention_count,
                COALESCE((SELECT td.case_sensitive FROM tech_dictionary td WHERE td.tech_name = BTRIM(t.elem->>'tech_name')), FALSE) AS case_sensitive
            FROM jsonb_array_elements(v_techs) WITH ORDINALITY AS t(elem, ord)
            WHERE t.ord <= 5
              AND NULLIF(BTRIM(t.elem->>'tech_name'), '') IS NOT NULL
            ORDER BY t.ord
        LOOP
            v_top_names := v_top_names || v_top_row.tech_name;
            v_top_counts := v_top_counts || v_top_row.mention_count;
            v_top_maj := v_top_maj || (v_cohort_size >= 2 AND v_top_row.mention_count * 2 > v_cohort_size);
            v_top_cs := v_top_cs || v_top_row.case_sensitive;
        END LOOP;
    END IF;
    v_top_count := COALESCE(array_length(v_top_names, 1), 0);

    v_masked_no_dates := v_text_no_dates;
    IF v_top_count > 0 THEN
        FOR v_top_row IN
            SELECT idx
            FROM generate_series(1, v_top_count) AS idx
            ORDER BY char_length(v_top_names[idx]) DESC, idx ASC
        LOOP
            v_left_bound := CASE WHEN v_top_names[v_top_row.idx] ~ '^[#+]' THEN '(?<![[:alnum:]_#+])' ELSE '(?<![[:alnum:]_])' END;
            v_right_bound := CASE WHEN v_top_names[v_top_row.idx] ~ '[#+]$' THEN '(?![[:alnum:]_#+])' ELSE '(?![[:alnum:]_])' END;
            v_pattern := v_left_bound || escape_regex_literal(v_top_names[v_top_row.idx]) || v_right_bound;
            v_flags := CASE WHEN v_top_cs[v_top_row.idx] THEN 'g' ELSE 'gi' END;
            v_top_patterns := v_top_patterns || v_pattern;
            v_top_flags := v_top_flags || v_flags;
            v_masked_no_dates := regexp_replace(
                v_masked_no_dates,
                v_pattern,
                '@@TECH_' || v_top_row.idx || '@@',
                v_flags
            );
        END LOOP;
    END IF;

    IF v_cohort_size = 0 THEN
        IF v_text_no_dates !~* '(\m(0|zero|no|none)\M[^.]{0,30}\m(listings?|postings?|roles?|jobs?|offers?)\M|\m(listings?|postings?|roles?|jobs?|offers?)\M[^.]{0,30}\m(0|zero|no|none)\M)' THEN
            RETURN QUERY SELECT FALSE, 'missing_zero_cohort_statement'::TEXT; RETURN;
        END IF;
        IF v_text ~* '\m(majority|more than half|over half)\M' THEN
            RETURN QUERY SELECT FALSE, 'invalid_majority_empty_cohort'::TEXT; RETURN;
        END IF;
    ELSIF v_top_count = 0 THEN
        IF v_text ~* '\m(majority|more than half|over half)\M' THEN
            RETURN QUERY SELECT FALSE, 'invalid_majority_no_techs'::TEXT; RETURN;
        END IF;
        IF v_text_no_dates !~* '\m(no|none|zero|0|without)\M[^.]{0,50}\m(technolog\w*|tech|tools?|dictionary)\M' THEN
            RETURN QUERY SELECT FALSE, 'missing_no_tech_statement'::TEXT; RETURN;
        END IF;
    ELSE
        IF v_text !~* '\mmost\s+frequently\s+mentioned\M' THEN
            RETURN QUERY SELECT FALSE, 'missing_frequency_heading'::TEXT; RETURN;
        END IF;

        FOR v_idx IN 1 .. v_top_count LOOP
            v_placeholder := '@@TECH_' || v_idx || '@@';
            IF position(v_placeholder IN v_masked_no_dates) = 0 THEN
                RETURN QUERY SELECT FALSE, ('missing_top_tech: ' || v_top_names[v_idx])::TEXT; RETURN;
            END IF;

            v_exact_matches := 0;
            v_pattern := v_placeholder || '[^.;,\n@]{0,45}?\m(\d+)\s*(?:/|out\s+of|of)\s*(\d+)\M';
            FOR v_match IN SELECT matches FROM regexp_matches(v_masked_no_dates, v_pattern, 'gi') AS matches LOOP
                v_num := (v_match.matches[1])::INTEGER;
                v_den := (v_match.matches[2])::INTEGER;
                IF v_num <> v_top_counts[v_idx] OR v_den <> v_cohort_size THEN
                    RETURN QUERY SELECT FALSE, ('altered_tech_count: ' || v_top_names[v_idx])::TEXT; RETURN;
                END IF;
                v_exact_matches := v_exact_matches + 1;
            END LOOP;

            IF v_exact_matches = 0 THEN
                v_pattern := '\m(\d+)\s*(?:/|out\s+of|of)\s*(\d+)\s+(?:of\s+the\s+|junior\s+it\s+)?(?:listings?\s+)?(?:mentioned|included|referenced|named)\s+' || v_placeholder;
                FOR v_match IN SELECT matches FROM regexp_matches(v_masked_no_dates, v_pattern, 'gi') AS matches LOOP
                    v_num := (v_match.matches[1])::INTEGER;
                    v_den := (v_match.matches[2])::INTEGER;
                    IF v_num <> v_top_counts[v_idx] OR v_den <> v_cohort_size THEN
                        RETURN QUERY SELECT FALSE, ('altered_tech_count: ' || v_top_names[v_idx])::TEXT; RETURN;
                    END IF;
                    v_exact_matches := v_exact_matches + 1;
                END LOOP;
            END IF;

            IF v_exact_matches = 0 THEN
                RETURN QUERY SELECT FALSE, ('missing_tech_fraction: ' || v_top_names[v_idx])::TEXT; RETURN;
            END IF;
        END LOOP;
    END IF;

    -- Verify every non-coverage fraction in the message matches the cohort summary.
    v_frac_scan := regexp_replace(
        v_masked_no_dates,
        '\m' || v_sources_covered::TEXT || '\s*(?:/|out\s+of|of)\s*' || v_sources_enabled::TEXT || '(?=\s*(?:\)|,|\.|;)?\s*(?:of\s+)?(?:the\s+)?(?:enabled\s+)?sources?\M)',
        ' __COV_FRAC__ ',
        'gi'
    );
    v_frac_scan := regexp_replace(
        v_frac_scan,
        '(\m(?:coverage|sources?)\M[^.;\n@]{0,45}?)\m' || v_sources_covered::TEXT || '\s*(?:/|out\s+of|of)\s*' || v_sources_enabled::TEXT || '\M',
        '\1__COV_FRAC__',
        'gi'
    );
    FOR v_match IN SELECT matches FROM regexp_matches(v_frac_scan, '\m(\d+)\s*(/|out\s+of|of)\s*(\d+)\M', 'gi') AS matches LOOP
        v_num := (v_match.matches[1])::INTEGER;
        v_sep := lower(v_match.matches[2]);
        v_den := (v_match.matches[3])::INTEGER;
        IF v_sep = '/' THEN
            IF v_top_count = 0 OR v_den <> v_cohort_size OR NOT (v_num = ANY(v_top_counts)) THEN
                RETURN QUERY SELECT FALSE, 'unexpected_fraction'::TEXT; RETURN;
            END IF;
        ELSE
            IF v_cohort_size = 0 OR v_den <> v_cohort_size OR (NOT (v_num = ANY(v_top_counts)) AND v_num <> v_listings_with_tech) THEN
                RETURN QUERY SELECT FALSE, 'unexpected_fraction'::TEXT; RETURN;
            END IF;
        END IF;
    END LOOP;

    -- Reject any extra enabled tech_dictionary entry outside the top-5 list, ignoring
    -- incomplete source names and all reported top-5 technologies (masked longest-first once).
    v_tech_base := v_text_no_dates;
    IF COALESCE(array_length(v_incomplete_sources, 1), 0) > 0 THEN
        FOR v_idx IN 1 .. array_length(v_incomplete_sources, 1) LOOP
            v_tech_base := regexp_replace(
                v_tech_base,
                '(?<![[:alnum:]_])' || escape_regex_literal(v_incomplete_sources[v_idx]) || '(?![[:alnum:]_])',
                ' __SRC__ ',
                'gi'
            );
        END LOOP;
    END IF;
    FOR v_pos IN 1 .. COALESCE(array_length(v_top_patterns, 1), 0) LOOP
        v_tech_base := regexp_replace(
            v_tech_base,
            v_top_patterns[v_pos],
            ' __TOP_TECH__ ',
            v_top_flags[v_pos]
        );
    END LOOP;

    FOR v_dict_row IN
        SELECT td.tech_name, td.match_regex, td.strip_regex, td.case_sensitive
        FROM tech_dictionary td
        WHERE td.enabled IS TRUE
          AND NOT (td.tech_name = ANY(v_top_names))
        ORDER BY td.tech_name
    LOOP
        v_probe := CASE
            WHEN v_dict_row.strip_regex IS NOT NULL THEN regexp_replace(v_tech_base, v_dict_row.strip_regex, ' ', 'gi')
            ELSE v_tech_base
        END;
        IF (v_dict_row.case_sensitive AND v_probe ~ v_dict_row.match_regex)
           OR (NOT v_dict_row.case_sensitive AND v_probe ~* v_dict_row.match_regex) THEN
            RETURN QUERY SELECT FALSE, ('unexpected_technology: ' || v_dict_row.tech_name)::TEXT; RETURN;
        END IF;
    END LOOP;

    -- Strict majority guard: only allow when cohort_size >= 2, at least one top-5 tech is majority,
    -- and majority wording is never attached to a non-majority technology.
    IF v_text ~* '\m(majority|more than half|over half)\M' THEN
        IF v_cohort_size < 2 THEN
            RETURN QUERY SELECT FALSE, 'invalid_majority_small_cohort'::TEXT; RETURN;
        END IF;
        IF NOT (TRUE = ANY(v_top_maj)) THEN
            RETURN QUERY SELECT FALSE, 'false_majority_claim'::TEXT; RETURN;
        END IF;

        FOR v_sentence_row IN
            SELECT s AS sent_text
            FROM regexp_split_to_table(v_masked_no_dates, '[.;!\n]+') AS s
            WHERE s ~* '\m(majority|more than half|over half)\M'
        LOOP
            v_sent_clean := v_sentence_row.sent_text;
            FOR v_pos IN 1 .. v_top_count LOOP
                IF v_top_maj[v_pos] IS TRUE THEN
                    v_sent_clean := regexp_replace(
                        v_sent_clean,
                        '@@TECH_' || v_pos || '@@(?:\s*\([^)]*\))?\s*\([^)]*\m(?:majority|more than half|over half)\M[^)]*\)',
                        '@@TECH_' || v_pos || '@@',
                        'gi'
                    );
                END IF;
            END LOOP;

            IF v_sent_clean ~* '\m(majority|more than half|over half)\M' THEN
                v_has_maj_tech := FALSE;
                v_has_non_maj_tech := FALSE;
                FOR v_pos IN 1 .. v_top_count LOOP
                    IF position('@@TECH_' || v_pos || '@@' IN v_sent_clean) > 0 THEN
                        IF v_top_maj[v_pos] IS TRUE THEN
                            v_has_maj_tech := TRUE;
                        ELSE
                            v_has_non_maj_tech := TRUE;
                        END IF;
                    END IF;
                END LOOP;
                IF v_has_non_maj_tech OR NOT v_has_maj_tech THEN
                    RETURN QUERY SELECT FALSE, 'wrong_tech_majority_claim'::TEXT; RETURN;
                END IF;
            END IF;
        END LOOP;
    END IF;

    RETURN QUERY SELECT TRUE, NULL::TEXT;
END;
$$;

CREATE OR REPLACE FUNCTION prepare_daily_junior_it_digest(
    p_report_date DATE DEFAULT ((NOW() AT TIME ZONE 'Europe/Rome')::date - 1),
    p_llm_configured BOOLEAN DEFAULT FALSE,
    p_llm_endpoint TEXT DEFAULT NULL,
    p_llm_model TEXT DEFAULT NULL
)
RETURNS TABLE (
    report_date DATE,
    already_persisted BOOLEAN,
    should_call_llm BOOLEAN,
    should_deliver BOOLEAN,
    generation_mode TEXT,
    fallback_reason TEXT,
    llm_call_count INTEGER,
    delivery_status TEXT,
    message_text TEXT,
    cohort_summary JSONB,
    llm_request_body JSONB
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_existing daily_junior_it_digests%ROWTYPE;
    v_inserted daily_junior_it_digests%ROWTYPE;
    v_raw RECORD;
    v_ranked_techs JSONB;
    v_summary JSONB;
    v_fallback TEXT;
    v_endpoint TEXT := NULLIF(BTRIM(COALESCE(p_llm_endpoint, '')), '');
    v_model TEXT := NULLIF(BTRIM(COALESCE(p_llm_model, '')), '');
    v_llm_configured BOOLEAN := (COALESCE(p_llm_configured, FALSE) AND v_endpoint IS NOT NULL AND v_model IS NOT NULL);
    v_should_call_llm BOOLEAN;
    v_llm_call_count INTEGER;
    v_fallback_reason TEXT;
    v_request_body JSONB;
    c_system_prompt CONSTANT TEXT :=
        'You write a concise, factual daily English Telegram digest summarizing technologies mentioned in junior IT job listings using ONLY the aggregated JSON metrics provided. '
        || 'Rules: '
        || '1. Write one short plain-text English paragraph (under 900 characters). Do not use markdown code fences, bullet lists, or URLs. '
        || '2. Include the exact report_date (YYYY-MM-DD), timezone (Europe/Rome), the phrase "junior IT", and the exact cohort_size. '
        || '3. Include the exact phrase "Most frequently mentioned technologies:" followed by every technology in ranked_technologies (top 5) with its exact mention_count/cohort_size fraction (N/M). Never alter, round, or replace counts with percentages, and never mention any technology not listed in ranked_technologies. '
        || '4. Mention the word "majority" (or "more than half") ONLY for a technology where is_majority is true AND cohort_size >= 2. Never call a technology with mention_count * 2 <= cohort_size a majority. '
        || '5. Report every listed technology strictly as an observed mention and finish with the sentence "Counts reflect listing frequency only." Never frame any skill as obligatory, needed, or a precondition, and do not add extra disclaimers. '
        || '6. If coverage_status is "incomplete", explicitly note that source coverage was incomplete, include sources_covered/sources_enabled, and list incomplete_sources. If coverage_status is "complete", do not claim coverage was incomplete or partial.';
BEGIN
    SELECT d.* INTO v_existing
    FROM daily_junior_it_digests d
    WHERE d.report_date = v_report_date;

    IF FOUND THEN
        RETURN QUERY SELECT
            v_existing.report_date,
            TRUE,
            FALSE,
            (v_existing.delivery_status <> 'delivered'),
            v_existing.generation_mode,
            v_existing.fallback_reason,
            v_existing.llm_call_count,
            v_existing.delivery_status,
            v_existing.message_text,
            v_existing.cohort_summary,
            NULL::JSONB;
        RETURN;
    END IF;

    SELECT s.* INTO v_raw
    FROM get_daily_junior_it_cohort_summary(v_report_date) s;

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'tech_name', t.elem->>'tech_name',
                'mention_count', (t.elem->>'mention_count')::INTEGER,
                'cohort_size', (t.elem->>'cohort_size')::INTEGER,
                'is_majority', (t.elem->>'is_majority')::BOOLEAN,
                'tech_rank', (t.elem->>'tech_rank')::INTEGER
            )
            ORDER BY t.ord
        ),
        '[]'::jsonb
    )
    INTO v_ranked_techs
    FROM jsonb_array_elements(COALESCE(v_raw.technologies, '[]'::jsonb)) WITH ORDINALITY AS t(elem, ord)
    WHERE t.ord <= 5;

    v_summary := jsonb_build_object(
        'report_date', v_raw.report_date::TEXT,
        'timezone', v_raw.timezone,
        'cohort_size', v_raw.cohort_size,
        'listings_with_tech', v_raw.listings_with_tech,
        'listings_without_tech', v_raw.listings_without_tech,
        'sources_enabled', v_raw.sources_enabled,
        'sources_covered', v_raw.sources_covered,
        'coverage_status', v_raw.coverage_status,
        'incomplete_sources', to_jsonb(COALESCE(v_raw.incomplete_sources, ARRAY[]::TEXT[])),
        'ranked_technologies', v_ranked_techs
    );

    v_fallback := render_daily_junior_it_digest_template(v_summary);
    v_should_call_llm := (v_llm_configured IS TRUE AND v_raw.cohort_size > 0);
    v_llm_call_count := CASE WHEN v_should_call_llm THEN 1 ELSE 0 END;
    v_fallback_reason := CASE
        WHEN v_should_call_llm THEN 'llm_in_flight'
        WHEN v_raw.cohort_size = 0 THEN 'empty_cohort'
        ELSE 'llm_not_configured'
    END;

    INSERT INTO daily_junior_it_digests (
        report_date,
        timezone,
        cohort_size,
        listings_with_tech,
        coverage_status,
        incomplete_sources,
        cohort_summary,
        message_text,
        generation_mode,
        fallback_reason,
        llm_endpoint,
        llm_model,
        llm_call_count
    )
    VALUES (
        v_raw.report_date,
        v_raw.timezone,
        v_raw.cohort_size,
        v_raw.listings_with_tech,
        v_raw.coverage_status,
        COALESCE(v_raw.incomplete_sources, ARRAY[]::TEXT[]),
        v_summary,
        v_fallback,
        'template_fallback',
        v_fallback_reason,
        CASE WHEN v_llm_configured THEN v_endpoint ELSE NULL END,
        CASE WHEN v_llm_configured THEN v_model ELSE NULL END,
        v_llm_call_count
    )
    ON CONFLICT (report_date) DO NOTHING
    RETURNING * INTO v_inserted;

    IF NOT FOUND THEN
        SELECT d.* INTO v_existing
        FROM daily_junior_it_digests d
        WHERE d.report_date = v_report_date;

        RETURN QUERY SELECT
            v_existing.report_date,
            TRUE,
            FALSE,
            (v_existing.delivery_status <> 'delivered'),
            v_existing.generation_mode,
            v_existing.fallback_reason,
            v_existing.llm_call_count,
            v_existing.delivery_status,
            v_existing.message_text,
            v_existing.cohort_summary,
            NULL::JSONB;
        RETURN;
    END IF;

    IF v_should_call_llm THEN
        v_request_body := jsonb_build_object(
            'model', v_model,
            'temperature', 0.2,
            'max_tokens', 1200,
            'messages', jsonb_build_array(
                jsonb_build_object('role', 'system', 'content', c_system_prompt),
                jsonb_build_object('role', 'user', 'content', v_summary::TEXT)
            )
        );
    ELSE
        v_request_body := NULL::JSONB;
    END IF;

    RETURN QUERY SELECT
        v_inserted.report_date,
        FALSE,
        v_should_call_llm,
        TRUE,
        v_inserted.generation_mode,
        v_inserted.fallback_reason,
        v_inserted.llm_call_count,
        v_inserted.delivery_status,
        v_inserted.message_text,
        v_inserted.cohort_summary,
        v_request_body;
END;
$$;

CREATE OR REPLACE FUNCTION finalize_daily_junior_it_digest(
    p_report_date DATE,
    p_candidate_text TEXT DEFAULT NULL,
    p_llm_error TEXT DEFAULT NULL
)
RETURNS TABLE (
    report_date DATE,
    generation_mode TEXT,
    fallback_reason TEXT,
    llm_call_count INTEGER,
    delivery_status TEXT,
    message_text TEXT,
    is_valid BOOLEAN,
    validation_reason TEXT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_existing daily_junior_it_digests%ROWTYPE;
    v_updated daily_junior_it_digests%ROWTYPE;
    v_err TEXT := NULLIF(BTRIM(COALESCE(p_llm_error, '')), '');
    v_cand TEXT := NULLIF(BTRIM(COALESCE(p_candidate_text, '')), '');
    v_check RECORD;
    v_generation_mode TEXT := 'template_fallback';
    v_reason TEXT;
    v_message_text TEXT;
    v_is_valid BOOLEAN := FALSE;
BEGIN
    SELECT d.* INTO v_existing
    FROM daily_junior_it_digests d
    WHERE d.report_date = v_report_date
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No prepared daily digest row found for report_date=%', v_report_date;
    END IF;

    -- Protect already-finalized digests (especially 'llm') from accidental duplicate overwrites.
    IF v_existing.generation_mode = 'llm' AND v_existing.fallback_reason IS NULL THEN
        RETURN QUERY SELECT
            v_existing.report_date,
            v_existing.generation_mode,
            v_existing.fallback_reason,
            v_existing.llm_call_count,
            v_existing.delivery_status,
            v_existing.message_text,
            TRUE,
            NULL::TEXT;
        RETURN;
    END IF;

    IF v_existing.fallback_reason IS DISTINCT FROM 'llm_in_flight' THEN
        RETURN QUERY SELECT
            v_existing.report_date,
            v_existing.generation_mode,
            v_existing.fallback_reason,
            v_existing.llm_call_count,
            v_existing.delivery_status,
            v_existing.message_text,
            FALSE,
            v_existing.fallback_reason;
        RETURN;
    END IF;

    IF v_err IS NOT NULL THEN
        v_reason := 'llm_error: ' || LEFT(v_err, 300);
    ELSIF v_cand IS NULL THEN
        v_reason := 'llm_error: empty_response';
    ELSE
        SELECT v.is_valid, v.rejection_reason INTO v_check
        FROM verify_daily_junior_it_digest_text(v_cand, v_existing.cohort_summary) v;

        IF v_check.is_valid IS TRUE THEN
            v_generation_mode := 'llm';
            v_reason := NULL;
            v_message_text := v_cand;
            v_is_valid := TRUE;
        ELSE
            v_reason := 'fact_drift: ' || COALESCE(v_check.rejection_reason, 'rejected');
        END IF;
    END IF;

    IF v_generation_mode = 'template_fallback' THEN
        v_message_text := render_daily_junior_it_digest_template(v_existing.cohort_summary);
    END IF;

    UPDATE daily_junior_it_digests d
    SET
        generation_mode = v_generation_mode,
        fallback_reason = v_reason,
        message_text = v_message_text,
        updated_at = NOW()
    WHERE d.report_date = v_report_date
    RETURNING * INTO v_updated;

    RETURN QUERY SELECT
        v_updated.report_date,
        v_updated.generation_mode,
        v_updated.fallback_reason,
        v_updated.llm_call_count,
        v_updated.delivery_status,
        v_updated.message_text,
        v_is_valid,
        v_reason;
END;
$$;

CREATE OR REPLACE FUNCTION mark_daily_digest_delivered(
    p_report_date DATE,
    p_telegram_chat_id TEXT DEFAULT NULL,
    p_telegram_message_id TEXT DEFAULT NULL
)
RETURNS TABLE (
    report_date DATE,
    delivery_status TEXT,
    delivered_at TIMESTAMPTZ,
    delivery_attempts INTEGER,
    telegram_chat_id TEXT,
    telegram_message_id TEXT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_updated daily_junior_it_digests%ROWTYPE;
BEGIN
    UPDATE daily_junior_it_digests d
    SET
        delivery_status = 'delivered',
        delivered_at = COALESCE(d.delivered_at, NOW()),
        delivery_attempts = CASE
            WHEN d.delivery_status = 'delivered' THEN d.delivery_attempts
            ELSE d.delivery_attempts + 1
        END,
        telegram_chat_id = COALESCE(NULLIF(BTRIM(p_telegram_chat_id), ''), d.telegram_chat_id),
        telegram_message_id = COALESCE(NULLIF(BTRIM(p_telegram_message_id), ''), d.telegram_message_id),
        last_delivery_error = NULL,
        updated_at = NOW()
    WHERE d.report_date = v_report_date
    RETURNING * INTO v_updated;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No daily digest row found for report_date=%', v_report_date;
    END IF;

    RETURN QUERY SELECT
        v_updated.report_date,
        v_updated.delivery_status,
        v_updated.delivered_at,
        v_updated.delivery_attempts,
        v_updated.telegram_chat_id,
        v_updated.telegram_message_id;
END;
$$;

CREATE OR REPLACE FUNCTION mark_daily_digest_delivery_failed(
    p_report_date DATE,
    p_error TEXT
)
RETURNS TABLE (
    report_date DATE,
    delivery_status TEXT,
    delivery_attempts INTEGER,
    last_delivery_error TEXT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_updated daily_junior_it_digests%ROWTYPE;
BEGIN
    UPDATE daily_junior_it_digests d
    SET
        delivery_status = CASE WHEN d.delivery_status = 'delivered' THEN 'delivered' ELSE 'failed' END,
        delivered_at = CASE WHEN d.delivery_status = 'delivered' THEN d.delivered_at ELSE NULL END,
        delivery_attempts = CASE
            WHEN d.delivery_status = 'delivered' THEN d.delivery_attempts
            ELSE d.delivery_attempts + 1
        END,
        last_delivery_error = CASE
            WHEN d.delivery_status = 'delivered' THEN d.last_delivery_error
            ELSE COALESCE(NULLIF(BTRIM(p_error), ''), 'unknown_delivery_error')
        END,
        updated_at = NOW()
    WHERE d.report_date = v_report_date
    RETURNING * INTO v_updated;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No daily digest row found for report_date=%', v_report_date;
    END IF;

    RETURN QUERY SELECT
        v_updated.report_date,
        v_updated.delivery_status,
        v_updated.delivery_attempts,
        v_updated.last_delivery_error;
END;
$$;

-- 9d. Daily Junior IT Brief & Structured Job Cards (PNG chart + batched LLM cards).
CREATE TABLE IF NOT EXISTS daily_junior_it_card_runs (
    report_date DATE PRIMARY KEY,
    timezone TEXT NOT NULL DEFAULT 'Europe/Rome',
    cohort_size INTEGER NOT NULL CHECK (cohort_size >= 0),
    cards_selected INTEGER NOT NULL CHECK (cards_selected >= 0),
    chart_sent BOOLEAN NOT NULL DEFAULT FALSE,
    messages_sent INTEGER NOT NULL DEFAULT 0 CHECK (messages_sent >= 0),
    llm_batch_calls INTEGER NOT NULL DEFAULT 0 CHECK (llm_batch_calls >= 0),
    llm_cards_enriched INTEGER NOT NULL CHECK (llm_cards_enriched >= 0) DEFAULT 0,
    fallback_cards INTEGER NOT NULL CHECK (fallback_cards >= 0) DEFAULT 0,
    delivery_status TEXT NOT NULL DEFAULT 'pending' CHECK (delivery_status IN ('pending', 'delivered', 'failed')),
    delivered_at TIMESTAMPTZ,
    delivery_attempts INTEGER NOT NULL DEFAULT 0 CHECK (delivery_attempts >= 0),
    telegram_chat_id TEXT,
    last_delivery_error TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    CONSTRAINT chk_daily_jr_cards_delivery_consistency CHECK ((delivery_status = 'delivered') = (delivered_at IS NOT NULL))
);

DROP VIEW IF EXISTS v_daily_junior_it_card_runs;
CREATE VIEW v_daily_junior_it_card_runs
WITH (security_invoker = true) AS
SELECT
    r.report_date,
    r.timezone,
    r.cohort_size,
    r.cards_selected,
    r.chart_sent,
    r.messages_sent,
    r.llm_batch_calls,
    r.llm_cards_enriched,
    r.fallback_cards,
    r.delivery_status,
    r.delivered_at,
    r.delivery_attempts,
    r.telegram_chat_id,
    r.last_delivery_error,
    r.created_at,
    r.updated_at
FROM daily_junior_it_card_runs r
ORDER BY r.report_date DESC;

CREATE OR REPLACE FUNCTION escape_telegram_html(p_text TEXT)
RETURNS TEXT
LANGUAGE sql
IMMUTABLE
PARALLEL SAFE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
    SELECT replace(
        replace(
            replace(
                replace(COALESCE(p_text, ''), '&', '&amp;'),
                '<', '&lt;'
            ),
            '>', '&gt;'
        ),
        '"', '&quot;'
    );
$$;

CREATE OR REPLACE FUNCTION prepare_daily_junior_it_brief_chart(
    p_report_date DATE DEFAULT ((NOW() AT TIME ZONE 'Europe/Rome')::date - 1),
    p_max_cards INTEGER DEFAULT 15
)
RETURNS TABLE (
    report_date DATE,
    report_date_iso TEXT,
    already_delivered BOOLEAN,
    cohort_size INTEGER,
    cards_selected INTEGER,
    should_send BOOLEAN,
    chart_request_body JSONB,
    chart_caption TEXT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_max_cards INTEGER := GREATEST(1, LEAST(COALESCE(p_max_cards, 15), 25));
    v_day_start TIMESTAMPTZ := (v_report_date::timestamp AT TIME ZONE 'Europe/Rome');
    v_day_end TIMESTAMPTZ := ((v_report_date + 1)::timestamp AT TIME ZONE 'Europe/Rome');
    v_win_start TIMESTAMPTZ := ((v_report_date - 6)::timestamp AT TIME ZONE 'Europe/Rome');
    v_existing daily_junior_it_card_runs%ROWTYPE;
    v_cohort_size INTEGER := 0;
    v_cards_selected INTEGER := 0;
    v_with_tech INTEGER := 0;
    v_remote_cnt INTEGER := 0;
    v_hybrid_cnt INTEGER := 0;
    v_onsite_cnt INTEGER := 0;
    v_unspec_cnt INTEGER := 0;
    v_salary_cnt INTEGER := 0;
    v_salary_min_eur INTEGER := NULL;
    v_salary_max_eur INTEGER := NULL;
    v_7d_cohort INTEGER := 0;
    v_labels JSONB := '[]'::jsonb;
    v_data_7d JSONB := '[]'::jsonb;
    v_data_day JSONB := '[]'::jsonb;
    v_top_day_text TEXT := NULL;
    v_work_parts TEXT[] := ARRAY[]::TEXT[];
    v_work_line TEXT := '';
    v_salary_line TEXT := '';
    v_top_line TEXT := '';
    v_cards_line TEXT := '';
    v_caption TEXT := '';
    v_chart_body JSONB := NULL;
BEGIN
    SELECT r.* INTO v_existing
    FROM daily_junior_it_card_runs r
    WHERE r.report_date = v_report_date;

    IF FOUND AND v_existing.delivery_status = 'delivered' THEN
        RETURN QUERY SELECT
            v_existing.report_date,
            to_char(v_existing.report_date, 'YYYY-MM-DD'),
            TRUE,
            v_existing.cohort_size,
            v_existing.cards_selected,
            FALSE,
            NULL::JSONB,
            ''::TEXT;
        RETURN;
    END IF;

    WITH day_cohort AS (
        SELECT
            j.source,
            j.source_id,
            j.work_mode,
            j.salary_min_eur_year,
            j.salary_max_eur_year,
            EXISTS (
                SELECT 1
                FROM v_job_technologies vt
                WHERE vt.source = j.source AND vt.source_id = j.source_id
            ) AS has_tech
        FROM v_job_listings_enriched j
        WHERE j.seniority = 'Junior / Entry'
          AND j.role_domain = 'IT'
          AND j.first_seen >= v_day_start
          AND j.first_seen < v_day_end
    )
    SELECT
        COUNT(*)::INTEGER,
        COUNT(*) FILTER (WHERE has_tech)::INTEGER,
        COUNT(*) FILTER (WHERE work_mode = 'Remote')::INTEGER,
        COUNT(*) FILTER (WHERE work_mode = 'Hybrid')::INTEGER,
        COUNT(*) FILTER (WHERE work_mode = 'Onsite')::INTEGER,
        COUNT(*) FILTER (WHERE work_mode NOT IN ('Remote', 'Hybrid', 'Onsite'))::INTEGER,
        COUNT(*) FILTER (WHERE salary_min_eur_year IS NOT NULL)::INTEGER,
        MIN(salary_min_eur_year),
        MAX(COALESCE(salary_max_eur_year, salary_min_eur_year))
    INTO
        v_cohort_size,
        v_with_tech,
        v_remote_cnt,
        v_hybrid_cnt,
        v_onsite_cnt,
        v_unspec_cnt,
        v_salary_cnt,
        v_salary_min_eur,
        v_salary_max_eur
    FROM day_cohort;

    v_cards_selected := LEAST(v_cohort_size, v_max_cards);

    IF v_cohort_size = 0 THEN
        RETURN QUERY SELECT
            v_report_date,
            to_char(v_report_date, 'YYYY-MM-DD'),
            FALSE,
            0,
            0,
            FALSE,
            NULL::JSONB,
            ''::TEXT;
        RETURN;
    END IF;

    SELECT COUNT(DISTINCT (j.source, j.source_id))::INTEGER
    INTO v_7d_cohort
    FROM v_job_listings_enriched j
    WHERE j.seniority = 'Junior / Entry'
      AND j.role_domain = 'IT'
      AND j.first_seen >= v_win_start
      AND j.first_seen < v_day_end;

    WITH win_cohort AS (
        SELECT DISTINCT
            j.source,
            j.source_id,
            (j.first_seen >= v_day_start AND j.first_seen < v_day_end) AS in_day
        FROM v_job_listings_enriched j
        WHERE j.seniority = 'Junior / Entry'
          AND j.role_domain = 'IT'
          AND j.first_seen >= v_win_start
          AND j.first_seen < v_day_end
    ),
    tech_agg AS (
        SELECT
            vt.tech_name,
            COUNT(DISTINCT (vt.source, vt.source_id))::INTEGER AS cnt_7d,
            COUNT(DISTINCT (vt.source, vt.source_id)) FILTER (WHERE wc.in_day)::INTEGER AS cnt_day
        FROM win_cohort wc
        JOIN v_job_technologies vt
          ON vt.source = wc.source AND vt.source_id = wc.source_id
        GROUP BY vt.tech_name
        ORDER BY cnt_7d DESC, cnt_day DESC, vt.tech_name ASC
        LIMIT 8
    )
    SELECT
        COALESCE(jsonb_agg(ta.tech_name ORDER BY ta.cnt_7d DESC, ta.cnt_day DESC, ta.tech_name ASC), '["No matched tech"]'::jsonb),
        COALESCE(jsonb_agg(ta.cnt_7d ORDER BY ta.cnt_7d DESC, ta.cnt_day DESC, ta.tech_name ASC), '[0]'::jsonb),
        COALESCE(jsonb_agg(ta.cnt_day ORDER BY ta.cnt_7d DESC, ta.cnt_day DESC, ta.tech_name ASC), '[0]'::jsonb)
    INTO v_labels, v_data_7d, v_data_day
    FROM tech_agg ta;

    SELECT string_agg(format('%s (%s/%s)', escape_telegram_html(t.tech_name), t.mention_count, t.cohort_size), ', ')
    INTO v_top_day_text
    FROM (
        SELECT dt.tech_name, dt.mention_count, dt.cohort_size
        FROM get_daily_junior_it_tech_counts(v_report_date) dt
        LIMIT 5
    ) t;

    v_chart_body := jsonb_build_object(
        'width', 900,
        'height', 480,
        'backgroundColor', '#0F172A',
        'format', 'png',
        'chart', jsonb_build_object(
            'type', 'horizontalBar',
            'data', jsonb_build_object(
                'labels', v_labels,
                'datasets', jsonb_build_array(
                    jsonb_build_object(
                        'label', format('7-day mentions (%s listings)', v_7d_cohort),
                        'backgroundColor', '#6366F1',
                        'data', v_data_7d
                    ),
                    jsonb_build_object(
                        'label', format('%s (%s listings)', to_char(v_report_date, 'YYYY-MM-DD'), v_cohort_size),
                        'backgroundColor', '#10B981',
                        'data', v_data_day
                    )
                )
            ),
            'options', jsonb_build_object(
                'title', jsonb_build_object(
                    'display', TRUE,
                    'text', format('Junior IT Top Technologies - %s (7-Day vs Day)', to_char(v_report_date, 'YYYY-MM-DD')),
                    'fontColor', '#F8FAFC',
                    'fontSize', 16
                ),
                'legend', jsonb_build_object(
                    'position', 'bottom',
                    'labels', jsonb_build_object('fontColor', '#E2E8F0')
                ),
                'scales', jsonb_build_object(
                    'xAxes', jsonb_build_array(
                        jsonb_build_object(
                            'ticks', jsonb_build_object('beginAtZero', TRUE, 'precision', 0, 'fontColor', '#CBD5E1'),
                            'gridLines', jsonb_build_object('color', 'rgba(148,163,184,0.2)')
                        )
                    ),
                    'yAxes', jsonb_build_array(
                        jsonb_build_object(
                            'ticks', jsonb_build_object('fontColor', '#F8FAFC', 'fontSize', 12),
                            'gridLines', jsonb_build_object('color', 'rgba(148,163,184,0.1)')
                        )
                    )
                )
            )
        )
    );

    IF v_remote_cnt > 0 THEN v_work_parts := v_work_parts || format('Remote %s', v_remote_cnt); END IF;
    IF v_hybrid_cnt > 0 THEN v_work_parts := v_work_parts || format('Hybrid %s', v_hybrid_cnt); END IF;
    IF v_onsite_cnt > 0 THEN v_work_parts := v_work_parts || format('Onsite %s', v_onsite_cnt); END IF;
    IF v_unspec_cnt > 0 THEN v_work_parts := v_work_parts || format('Unspecified %s', v_unspec_cnt); END IF;
    IF COALESCE(array_length(v_work_parts, 1), 0) > 0 THEN
        v_work_line := E'\n• <b>Work mode:</b> ' || array_to_string(v_work_parts, ' · ');
    END IF;

    IF v_salary_cnt > 0 THEN
        v_salary_line := format(
            E'\n• <b>Disclosed pay:</b> %s/%s (€%sk–€%sk/yr)',
            v_salary_cnt,
            v_cohort_size,
            round(v_salary_min_eur / 1000.0)::INTEGER,
            round(v_salary_max_eur / 1000.0)::INTEGER
        );
    ELSE
        v_salary_line := E'\n• <b>Disclosed pay:</b> none';
    END IF;

    IF NULLIF(v_top_day_text, '') IS NOT NULL THEN
        v_top_line := E'\n• <b>Day top tech:</b> ' || LEFT(v_top_day_text, 350);
    END IF;

    IF v_cards_selected < v_cohort_size THEN
        v_cards_line := format(E'\n\nShowing top %s of %s structured job cards below.', v_cards_selected, v_cohort_size);
    ELSE
        v_cards_line := format(E'\n\nShowing %s structured job %s below.', v_cards_selected, CASE WHEN v_cards_selected = 1 THEN 'card' ELSE 'cards' END);
    END IF;

    v_caption := format(
        '<b>Junior IT Daily Brief — %s (Europe/Rome)</b>' || E'\n• <b>Listings:</b> %s (%s with matched tech)%s%s%s%s',
        to_char(v_report_date, 'YYYY-MM-DD'),
        v_cohort_size,
        v_with_tech,
        v_work_line,
        v_salary_line,
        v_top_line,
        v_cards_line
    );

    IF char_length(v_caption) > 1000 THEN
        v_caption := format(
            '<b>Junior IT Daily Brief — %s (Europe/Rome)</b>' || E'\n• <b>Listings:</b> %s (%s with matched tech)%s%s%s',
            to_char(v_report_date, 'YYYY-MM-DD'),
            v_cohort_size,
            v_with_tech,
            v_work_line,
            v_salary_line,
            v_cards_line
        );
    END IF;

    INSERT INTO daily_junior_it_card_runs (
        report_date,
        timezone,
        cohort_size,
        cards_selected
    )
    VALUES (
        v_report_date,
        'Europe/Rome',
        v_cohort_size,
        v_cards_selected
    )
    ON CONFLICT (report_date) DO UPDATE
    SET
        cohort_size = EXCLUDED.cohort_size,
        cards_selected = EXCLUDED.cards_selected,
        updated_at = NOW()
    WHERE daily_junior_it_card_runs.delivery_status <> 'delivered';

    RETURN QUERY SELECT
        v_report_date,
        to_char(v_report_date, 'YYYY-MM-DD'),
        FALSE,
        v_cohort_size,
        v_cards_selected,
        TRUE,
        v_chart_body,
        v_caption;
END;
$$;

CREATE OR REPLACE FUNCTION get_daily_junior_it_card_batches(
    p_report_date DATE DEFAULT ((NOW() AT TIME ZONE 'Europe/Rome')::date - 1),
    p_batch_size INTEGER DEFAULT 3,
    p_max_cards INTEGER DEFAULT 15,
    p_llm_model TEXT DEFAULT NULL
)
RETURNS TABLE (
    report_date DATE,
    report_date_iso TEXT,
    batch_index INTEGER,
    total_batches INTEGER,
    batch_cards JSONB,
    llm_request_body JSONB
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_batch_size INTEGER := GREATEST(1, LEAST(COALESCE(p_batch_size, 3), 10));
    v_max_cards INTEGER := GREATEST(1, LEAST(COALESCE(p_max_cards, 15), 25));
    v_day_start TIMESTAMPTZ := (v_report_date::timestamp AT TIME ZONE 'Europe/Rome');
    v_day_end TIMESTAMPTZ := ((v_report_date + 1)::timestamp AT TIME ZONE 'Europe/Rome');
    v_model TEXT := NULLIF(BTRIM(COALESCE(p_llm_model, '')), '');
    c_system_prompt CONSTANT TEXT :=
        'You extract concise, strictly grounded structured summaries for junior IT job postings. '
        || 'Return ONLY a valid JSON array with one object per card_id in the input (no markdown code fences, no extra text). '
        || 'Schema for each object: '
        || '{"card_id": <int>, "role_summary": "<1 short English sentence <=150 chars>", '
        || '"requirements": ["<up to 5 short items explicitly asked for in description_excerpt>"], '
        || '"nice_to_have": ["<up to 3 short optional/plus items explicitly marked optional, or []>"], '
        || '"notes": "<short English note for explicit constraints such as unpaid, internship/working student, contract length, required local language, or onsite/timezone constraint; otherwise null>"}. '
        || 'Rules: Keep internal reasoning very brief and output the compact JSON array immediately. Use ONLY facts explicitly written in that item''s description_excerpt. Never invent tools, skills, languages, or constraints. '
        || 'If a description is not in English, translate the summary into concise English and mention any required local language in notes.';
BEGIN
    RETURN QUERY
    WITH selected_cards AS (
        SELECT
            ROW_NUMBER() OVER (
                ORDER BY
                    (j.salary_min_eur_year IS NOT NULL) DESC,
                    COALESCE((
                        SELECT COUNT(*)
                        FROM v_job_technologies vt
                        WHERE vt.source = j.source AND vt.source_id = j.source_id
                    ), 0) DESC,
                    j.first_seen DESC,
                    j.source ASC,
                    j.source_id ASC
            )::INTEGER AS card_id,
            j.source,
            j.source_id,
            j.title,
            j.company,
            j.country_or_area,
            j.work_mode,
            j.salary_min_eur_year,
            j.salary_max_eur_year,
            j.url,
            LEFT(clean_job_text(COALESCE(j.description, '')), 2200) AS description_excerpt,
            COALESCE((
                SELECT array_agg(vt.tech_name ORDER BY vt.tech_name)
                FROM v_job_technologies vt
                WHERE vt.source = j.source AND vt.source_id = j.source_id
            ), ARRAY[]::TEXT[]) AS matched_techs
        FROM v_job_listings_enriched j
        WHERE j.seniority = 'Junior / Entry'
          AND j.role_domain = 'IT'
          AND j.first_seen >= v_day_start
          AND j.first_seen < v_day_end
        LIMIT v_max_cards
    ),
    batched AS (
        SELECT
            sc.*,
            (((sc.card_id - 1) / v_batch_size) + 1)::INTEGER AS b_idx
        FROM selected_cards sc
    ),
    totals AS (
        SELECT COALESCE(MAX(b.b_idx), 0)::INTEGER AS tot_batches
        FROM batched b
    )
    SELECT
        v_report_date,
        to_char(v_report_date, 'YYYY-MM-DD'),
        b.b_idx,
        t.tot_batches,
        jsonb_agg(
            jsonb_build_object(
                'card_id', b.card_id,
                'source', b.source,
                'source_id', b.source_id,
                'title', b.title,
                'company', b.company,
                'country_or_area', b.country_or_area,
                'work_mode', b.work_mode,
                'salary_min_eur_year', b.salary_min_eur_year,
                'salary_max_eur_year', b.salary_max_eur_year,
                'url', b.url,
                'matched_techs', to_jsonb(b.matched_techs)
            )
            ORDER BY b.card_id
        ) AS batch_cards,
        CASE
            WHEN v_model IS NULL THEN NULL::JSONB
            ELSE jsonb_build_object(
                'model', v_model,
                'temperature', 0.1,
                'max_tokens', 4500,
                'messages', jsonb_build_array(
                    jsonb_build_object('role', 'system', 'content', c_system_prompt),
                    jsonb_build_object(
                        'role', 'user',
                        'content', jsonb_agg(
                            jsonb_build_object(
                                'card_id', b.card_id,
                                'title', b.title,
                                'company', b.company,
                                'location', b.country_or_area,
                                'work_mode', b.work_mode,
                                'description_excerpt', b.description_excerpt
                            )
                            ORDER BY b.card_id
                        )::TEXT
                    )
                )
            )
        END AS llm_request_body
    FROM batched b
    CROSS JOIN totals t
    GROUP BY b.b_idx, t.tot_batches
    ORDER BY b.b_idx;
END;
$$;

CREATE OR REPLACE FUNCTION format_daily_junior_it_card_batch_messages(
    p_report_date DATE,
    p_batch_cards JSONB,
    p_llm_raw_content TEXT DEFAULT NULL,
    p_llm_error TEXT DEFAULT NULL
)
RETURNS TABLE (
    message_index INTEGER,
    message_html TEXT,
    llm_enriched_count INTEGER,
    fallback_count INTEGER,
    batch_llm_called INTEGER
)
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_raw TEXT := NULLIF(BTRIM(COALESCE(p_llm_raw_content, '')), '');
    v_err TEXT := NULLIF(BTRIM(COALESCE(p_llm_error, '')), '');
    v_clean TEXT;
    v_start INTEGER;
    v_rev_end INTEGER;
    v_end INTEGER;
    v_slice TEXT;
    v_parsed JSONB := NULL;
    v_llm_attempted INTEGER := CASE WHEN (v_raw IS NOT NULL OR v_err IS NOT NULL) THEN 1 ELSE 0 END;
    v_llm_enriched INTEGER := 0;
    v_fallback INTEGER := 0;
    v_card RECORD;
    v_card_id INTEGER;
    v_llm_item JSONB;
    v_role_summary TEXT;
    v_reqs TEXT;
    v_nice TEXT;
    v_notes TEXT;
    v_techs TEXT;
    v_sal_min INTEGER;
    v_sal_max INTEGER;
    v_sal_text TEXT;
    v_url TEXT;
    v_meta_line TEXT;
    v_block TEXT;
    v_blocks TEXT[] := ARRAY[]::TEXT[];
    v_chunks TEXT[] := ARRAY[]::TEXT[];
    v_curr TEXT := '';
    v_idx INTEGER;
    v_total_chunks INTEGER;
BEGIN
    IF p_batch_cards IS NULL OR jsonb_typeof(p_batch_cards) <> 'array' OR jsonb_array_length(p_batch_cards) = 0 THEN
        RETURN;
    END IF;

    IF v_err IS NULL AND v_raw IS NOT NULL THEN
        v_clean := regexp_replace(v_raw, '^\s*```(?:json)?\s*|\s*```\s*$', '', 'gi');
        v_start := strpos(v_clean, '[');
        v_rev_end := strpos(reverse(v_clean), ']');
        IF v_start > 0 AND v_rev_end > 0 THEN
            v_end := char_length(v_clean) - v_rev_end + 1;
            IF v_end >= v_start THEN
                v_slice := substring(v_clean FROM v_start FOR v_end - v_start + 1);
                BEGIN
                    v_parsed := v_slice::jsonb;
                    IF jsonb_typeof(v_parsed) <> 'array' THEN
                        v_parsed := NULL;
                    END IF;
                EXCEPTION WHEN others THEN
                    v_parsed := NULL;
                END;
            END IF;
        END IF;
    END IF;

    FOR v_card IN
        SELECT elem
        FROM jsonb_array_elements(p_batch_cards) WITH ORDINALITY AS c(elem, ord)
        ORDER BY c.ord
    LOOP
        v_card_id := COALESCE((v_card.elem->>'card_id')::INTEGER, 0);
        v_sal_min := CASE WHEN (v_card.elem->>'salary_min_eur_year') ~ '^\d+$' THEN (v_card.elem->>'salary_min_eur_year')::INTEGER ELSE NULL END;
        v_sal_max := CASE WHEN (v_card.elem->>'salary_max_eur_year') ~ '^\d+$' THEN (v_card.elem->>'salary_max_eur_year')::INTEGER ELSE NULL END;

        IF v_sal_min IS NOT NULL THEN
            IF v_sal_max IS NOT NULL AND v_sal_max <> v_sal_min THEN
                v_sal_text := format(' · 💰 €%sk–€%sk/yr', round(v_sal_min / 1000.0)::INTEGER, round(v_sal_max / 1000.0)::INTEGER);
            ELSE
                v_sal_text := format(' · 💰 €%sk/yr', round(v_sal_min / 1000.0)::INTEGER);
            END IF;
        ELSE
            v_sal_text := '';
        END IF;

        v_url := BTRIM(COALESCE(v_card.elem->>'url', ''));
        v_meta_line := format(
            '📍 %s · 💼 %s%s%s',
            escape_telegram_html(COALESCE(NULLIF(BTRIM(v_card.elem->>'country_or_area'), ''), 'Not specified')),
            escape_telegram_html(COALESCE(NULLIF(BTRIM(v_card.elem->>'work_mode'), ''), 'Not specified')),
            v_sal_text,
            CASE
                WHEN v_url ~* '^https?://' THEN format(' · 🔗 <a href="%s">Open</a>', escape_telegram_html(v_url))
                ELSE ''
            END
        );

        SELECT string_agg(escape_telegram_html(BTRIM(t.val)), ', ')
        INTO v_techs
        FROM jsonb_array_elements_text(
            CASE WHEN jsonb_typeof(v_card.elem->'matched_techs') = 'array' THEN v_card.elem->'matched_techs' ELSE '[]'::jsonb END
        ) WITH ORDINALITY AS t(val, ord)
        WHERE NULLIF(BTRIM(t.val), '') IS NOT NULL
          AND t.ord <= 8;

        v_llm_item := NULL;
        IF v_parsed IS NOT NULL THEN
            SELECT item
            INTO v_llm_item
            FROM jsonb_array_elements(v_parsed) AS item
            WHERE (item->>'card_id') ~ '^\d+$'
              AND (item->>'card_id')::INTEGER = v_card_id
            LIMIT 1;
        END IF;

        v_role_summary := NULLIF(BTRIM(COALESCE(v_llm_item->>'role_summary', '')), '');

        v_block := format(
            '<b>#%s · %s — %s</b>' || E'\n' || '%s',
            v_card_id,
            escape_telegram_html(LEFT(COALESCE(NULLIF(BTRIM(v_card.elem->>'title'), ''), 'Untitled role'), 120)),
            escape_telegram_html(LEFT(COALESCE(NULLIF(BTRIM(v_card.elem->>'company'), ''), 'Unknown company'), 80)),
            v_meta_line
        );

        IF v_llm_item IS NOT NULL AND v_role_summary IS NOT NULL THEN
            v_block := v_block || format(E'\n• <b>Role:</b> %s', escape_telegram_html(LEFT(v_role_summary, 180)));

            SELECT string_agg(escape_telegram_html(LEFT(BTRIM(r.val), 60)), ', ')
            INTO v_reqs
            FROM jsonb_array_elements_text(
                CASE WHEN jsonb_typeof(v_llm_item->'requirements') = 'array' THEN v_llm_item->'requirements' ELSE '[]'::jsonb END
            ) WITH ORDINALITY AS r(val, ord)
            WHERE NULLIF(BTRIM(r.val), '') IS NOT NULL
              AND r.ord <= 5;
            IF NULLIF(v_reqs, '') IS NOT NULL THEN
                v_block := v_block || format(E'\n• <b>Asked for:</b> %s', v_reqs);
            END IF;

            SELECT string_agg(escape_telegram_html(LEFT(BTRIM(n.val), 60)), ', ')
            INTO v_nice
            FROM jsonb_array_elements_text(
                CASE WHEN jsonb_typeof(v_llm_item->'nice_to_have') = 'array' THEN v_llm_item->'nice_to_have' ELSE '[]'::jsonb END
            ) WITH ORDINALITY AS n(val, ord)
            WHERE NULLIF(BTRIM(n.val), '') IS NOT NULL
              AND n.ord <= 3;
            IF NULLIF(v_nice, '') IS NOT NULL THEN
                v_block := v_block || format(E'\n• <b>Nice to have:</b> %s', v_nice);
            END IF;

            v_notes := NULLIF(BTRIM(COALESCE(v_llm_item->>'notes', '')), '');
            IF v_notes IS NOT NULL AND lower(v_notes) NOT IN ('null', 'none', 'n/a', '-') THEN
                v_block := v_block || format(E'\n• <b>Notes:</b> %s', escape_telegram_html(LEFT(v_notes, 160)));
            END IF;

            IF NULLIF(v_techs, '') IS NOT NULL THEN
                v_block := v_block || format(E'\n• <b>Detected tech:</b> %s', v_techs);
            END IF;

            v_llm_enriched := v_llm_enriched + 1;
        ELSE
            v_block := v_block || format(
                E'\n• <b>Detected tech:</b> %s' || E'\n<i>(Structured summary unavailable; showing extracted metadata)</i>',
                COALESCE(NULLIF(v_techs, ''), 'None matched')
            );
            v_fallback := v_fallback + 1;
        END IF;

        v_blocks := v_blocks || v_block;
    END LOOP;

    FOR v_idx IN 1 .. COALESCE(array_length(v_blocks, 1), 0) LOOP
        IF v_curr = '' THEN
            v_curr := v_blocks[v_idx];
        ELSIF char_length(v_curr) + 2 + char_length(v_blocks[v_idx]) <= 3800 THEN
            v_curr := v_curr || E'\n\n' || v_blocks[v_idx];
        ELSE
            v_chunks := v_chunks || v_curr;
            v_curr := v_blocks[v_idx];
        END IF;
    END LOOP;
    IF v_curr <> '' THEN
        v_chunks := v_chunks || v_curr;
    END IF;

    v_total_chunks := COALESCE(array_length(v_chunks, 1), 0);
    FOR v_idx IN 1 .. v_total_chunks LOOP
        RETURN QUERY SELECT
            v_idx,
            v_chunks[v_idx],
            CASE WHEN v_idx = 1 THEN v_llm_enriched ELSE 0 END,
            CASE WHEN v_idx = 1 THEN v_fallback ELSE 0 END,
            CASE WHEN v_idx = 1 THEN v_llm_attempted ELSE 0 END;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION record_daily_junior_it_cards_outcome(
    p_report_date DATE,
    p_chart_sent BOOLEAN,
    p_messages_sent INTEGER,
    p_llm_batch_calls INTEGER,
    p_llm_cards_enriched INTEGER,
    p_fallback_cards INTEGER,
    p_telegram_chat_id TEXT DEFAULT NULL,
    p_delivery_error TEXT DEFAULT NULL
)
RETURNS TABLE (
    report_date DATE,
    delivery_status TEXT,
    delivered_at TIMESTAMPTZ,
    delivery_attempts INTEGER,
    chart_sent BOOLEAN,
    messages_sent INTEGER,
    llm_batch_calls INTEGER,
    llm_cards_enriched INTEGER,
    fallback_cards INTEGER,
    telegram_chat_id TEXT,
    last_delivery_error TEXT
)
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
#variable_conflict use_column
DECLARE
    v_report_date DATE := COALESCE(p_report_date, (NOW() AT TIME ZONE 'Europe/Rome')::date - 1);
    v_existing daily_junior_it_card_runs%ROWTYPE;
    v_updated daily_junior_it_card_runs%ROWTYPE;
    v_err TEXT := NULLIF(BTRIM(COALESCE(p_delivery_error, '')), '');
    v_msgs INTEGER := GREATEST(COALESCE(p_messages_sent, 0), 0);
    v_is_delivered BOOLEAN := (v_err IS NULL AND v_msgs > 0);
BEGIN
    SELECT r.* INTO v_existing
    FROM daily_junior_it_card_runs r
    WHERE r.report_date = v_report_date
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'No prepared daily card run row found for report_date=%', v_report_date;
    END IF;

    IF v_existing.delivery_status = 'delivered' THEN
        RETURN QUERY SELECT
            v_existing.report_date,
            v_existing.delivery_status,
            v_existing.delivered_at,
            v_existing.delivery_attempts,
            v_existing.chart_sent,
            v_existing.messages_sent,
            v_existing.llm_batch_calls,
            v_existing.llm_cards_enriched,
            v_existing.fallback_cards,
            v_existing.telegram_chat_id,
            v_existing.last_delivery_error;
        RETURN;
    END IF;

    UPDATE daily_junior_it_card_runs r
    SET
        chart_sent = COALESCE(p_chart_sent, FALSE),
        messages_sent = v_msgs,
        llm_batch_calls = GREATEST(COALESCE(p_llm_batch_calls, 0), 0),
        llm_cards_enriched = GREATEST(COALESCE(p_llm_cards_enriched, 0), 0),
        fallback_cards = GREATEST(COALESCE(p_fallback_cards, 0), 0),
        telegram_chat_id = COALESCE(NULLIF(BTRIM(p_telegram_chat_id), ''), r.telegram_chat_id),
        delivery_status = CASE WHEN v_is_delivered THEN 'delivered' ELSE 'failed' END,
        delivered_at = CASE WHEN v_is_delivered THEN NOW() ELSE NULL END,
        delivery_attempts = r.delivery_attempts + 1,
        last_delivery_error = CASE
            WHEN v_is_delivered THEN NULL
            ELSE LEFT(COALESCE(v_err, 'no_card_messages_sent'), 500)
        END,
        updated_at = NOW()
    WHERE r.report_date = v_report_date
    RETURNING * INTO v_updated;

    RETURN QUERY SELECT
        v_updated.report_date,
        v_updated.delivery_status,
        v_updated.delivered_at,
        v_updated.delivery_attempts,
        v_updated.chart_sent,
        v_updated.messages_sent,
        v_updated.llm_batch_calls,
        v_updated.llm_cards_enriched,
        v_updated.fallback_cards,
        v_updated.telegram_chat_id,
        v_updated.last_delivery_error;
END;
$$;

-- 10. Read-only privileges for Grafana reader.
GRANT SELECT ON job_listings TO grafana_reader;
GRANT SELECT ON ingestion_checkpoints TO grafana_reader;
GRANT SELECT ON ingestion_sources TO grafana_reader;
GRANT SELECT ON ingestion_source_daily_status TO grafana_reader;
GRANT SELECT ON tech_dictionary TO grafana_reader;
GRANT SELECT ON currency_rates TO grafana_reader;
GRANT SELECT ON job_technologies TO grafana_reader;
GRANT SELECT ON daily_junior_it_digests TO grafana_reader;
GRANT SELECT ON daily_junior_it_card_runs TO grafana_reader;
GRANT SELECT ON v_job_listings_enriched TO grafana_reader;
GRANT SELECT ON v_job_locations TO grafana_reader;
GRANT SELECT ON v_job_technologies TO grafana_reader;
GRANT SELECT ON v_job_listings_table TO grafana_reader;
GRANT SELECT ON v_source_health TO grafana_reader;
GRANT SELECT ON v_tech_candidates TO grafana_reader;
GRANT SELECT ON v_daily_junior_it_digests TO grafana_reader;
GRANT SELECT ON v_daily_junior_it_card_runs TO grafana_reader;
