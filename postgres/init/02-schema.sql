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
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS work_mode TEXT NOT NULL DEFAULT 'Non specificato';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS country_or_area TEXT NOT NULL DEFAULT 'Non specificata';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS min_years_experience SMALLINT;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS seniority TEXT NOT NULL DEFAULT 'Non specificato';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS seniority_source TEXT NOT NULL DEFAULT 'unclassified';
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS search_tsv TSVECTOR;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS department TEXT;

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
            CHECK (work_mode IN ('Remote', 'Hybrid', 'Onsite', 'Non specificato'));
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
                'Non specificato'
            ));
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'chk_job_listings_seniority_source') THEN
        ALTER TABLE job_listings
            ADD CONSTRAINT chk_job_listings_seniority_source
            CHECK (seniority_source IN ('api_native', 'title_rule', 'years_regex', 'unclassified'));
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

    RETURN 'Non specificato';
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
    -- A native "entry" signal is only trusted when the title does not say otherwise: explicit
    -- senior words, or a manager role without an entry-level noun ("Project Manager" tagged
    -- Entry-level), fall through to the title rules.
    v_native_junior_vetoed := v_title ~ c_senior_override
        OR (v_title ~ c_manager AND v_title !~ c_entry_strong);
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
    seniority := 'Non specificato';
    seniority_source := 'unclassified';
    RETURN NEXT;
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
BEGIN
    NEW.source := BTRIM(NEW.source);
    NEW.source_id := BTRIM(NEW.source_id);
    NEW.source_board := COALESCE(BTRIM(NEW.source_board), '');
    IF NEW.source = 'greenhouse' AND NEW.source_board = '' THEN
        NEW.source_board := 'gitlab';
    END IF;
    NEW.title := NULLIF(BTRIM(NEW.title), '');
    NEW.company := NULLIF(BTRIM(NEW.company), '');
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
       OR NEW.company IS DISTINCT FROM OLD.company
       OR NEW.location IS DISTINCT FROM OLD.location
       OR NEW.description IS DISTINCT FROM OLD.description
       OR NEW.raw_seniority IS DISTINCT FROM OLD.raw_seniority
       OR NEW.experience_required IS DISTINCT FROM OLD.experience_required
       OR NEW.work_mode IS DISTINCT FROM OLD.work_mode
       OR NEW.search_tsv IS NULL THEN

        NEW.work_mode := derive_job_work_mode(
            NEW.location,
            NEW.title,
            CASE
                WHEN TG_OP = 'INSERT' OR NEW.work_mode IS DISTINCT FROM OLD.work_mode
                    THEN NULLIF(NEW.work_mode, 'Non specificato')
                ELSE NULL
            END
        );
        NEW.country_or_area := derive_job_country_or_area(NEW.source, NEW.location);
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

-- Re-apply the (re)calibrated derivation functions to stored rows. Only rows whose derived
-- values actually change are written (zero MVCC churn on an already-calibrated table).
-- work_mode is only upgraded from 'Non specificato': explicit source values are not stored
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
            derive_job_country_or_area(j.source, j.location) AS country_or_area,
            CASE
                WHEN j.work_mode = 'Non specificato' THEN derive_job_work_mode(j.location, j.title, NULL)
                ELSE j.work_mode
            END AS work_mode
        FROM job_listings j
        CROSS JOIN LATERAL classify_job_seniority(
            j.title,
            COALESCE(clean_job_text(COALESCE(j.description, '')), ''),
            j.raw_seniority,
            j.experience_required
        ) c
    )
    UPDATE job_listings j
    SET seniority = calc.seniority,
        seniority_source = calc.seniority_source,
        min_years_experience = calc.min_years_experience,
        country_or_area = calc.country_or_area,
        work_mode = calc.work_mode
    FROM calc
    WHERE j.source = calc.source
      AND j.source_id = calc.source_id
      AND (j.seniority, j.seniority_source, j.min_years_experience, j.country_or_area, j.work_mode)
          IS DISTINCT FROM
          (calc.seniority, calc.seniority_source, calc.min_years_experience, calc.country_or_area, calc.work_mode);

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
            NULLIF(BTRIM(x.company), '') AS company,
            NULLIF(BTRIM(x.location), '') AS location,
            NULLIF(x.description, '') AS description,
            NULLIF(BTRIM(x.url), '') AS url,
            x.source_updated_at,
            x.published_at,
            x.expires_at,
            NULLIF(BTRIM(x.raw_seniority), '') AS raw_seniority,
            x.experience_required,
            NULLIF(BTRIM(x.department), '') AS department,
            COALESCE(
                NULLIF(derive_job_work_mode(NULL, NULL, NULLIF(BTRIM(x.work_mode), '')), 'Non specificato'),
                'Non specificato'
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
            department TEXT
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
            department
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
            d.department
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
            work_mode = CASE
                WHEN EXCLUDED.work_mode <> 'Non specificato' THEN EXCLUDED.work_mode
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
            OR (CASE
                WHEN EXCLUDED.work_mode <> 'Non specificato' THEN EXCLUDED.work_mode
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
    ('SAP',           'Enterprise',    '(^|[^[:alnum:]_])sap([^[:alnum:]_]|$)',                                  '\msap(''|’)?s\s+([[:alpha:]]+\s+){0,3}(investment|investor|acquisition|backing)',                  FALSE, TRUE)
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
DROP VIEW IF EXISTS v_source_health, v_job_listings_table, v_job_technologies, v_job_locations, v_job_listings_enriched;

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
        j.removed,
        j.first_seen,
        j.published_at,
        j.search_tsv,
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
    removed,
    first_seen,
    published_at,
    search_tsv,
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
    j.removed,
    j.first_seen,
    j.published_at,
    j.search_tsv,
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
    j.country_or_area,
    j.location,
    COALESCE(string_agg(td.tech_name, ', ' ORDER BY td.tech_name), '') AS technologies,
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

-- 10. Read-only privileges for Grafana reader.
GRANT SELECT ON job_listings TO grafana_reader;
GRANT SELECT ON ingestion_checkpoints TO grafana_reader;
GRANT SELECT ON ingestion_sources TO grafana_reader;
GRANT SELECT ON tech_dictionary TO grafana_reader;
GRANT SELECT ON job_technologies TO grafana_reader;
GRANT SELECT ON v_job_listings_enriched TO grafana_reader;
GRANT SELECT ON v_job_locations TO grafana_reader;
GRANT SELECT ON v_job_technologies TO grafana_reader;
GRANT SELECT ON v_job_listings_table TO grafana_reader;
GRANT SELECT ON v_source_health TO grafana_reader;
