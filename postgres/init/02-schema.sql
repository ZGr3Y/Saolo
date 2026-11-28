-- Idempotent schema setup & analytical views for Job Market Analytics demo.
-- Safe to run on both an empty database and an existing jobs_data volume.

CREATE TABLE IF NOT EXISTS job_listings (
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    title TEXT,
    company TEXT,
    location TEXT,
    description TEXT,
    url TEXT,
    removed BOOLEAN DEFAULT FALSE,
    first_seen TIMESTAMPTZ DEFAULT NOW(),
    PRIMARY KEY (source, source_id)
);

-- Additive columns for freshness, out-of-order protection, and removal tracking.
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS last_seen TIMESTAMPTZ DEFAULT NOW();
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS source_updated_at TIMESTAMPTZ;
ALTER TABLE job_listings ADD COLUMN IF NOT EXISTS removed_at TIMESTAMPTZ;

CREATE INDEX IF NOT EXISTS idx_job_listings_active_first_seen
    ON job_listings (removed, first_seen DESC);

CREATE INDEX IF NOT EXISTS idx_job_listings_source_removed
    ON job_listings (source, removed);

-- Clean up whitespace artifacts (e.g., leading space in JobStream URLs, trailing spaces in titles)
-- while preserving first_seen and primary keys.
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

-- Persistent ingestion checkpoints per source.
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

-- HTML cleanup helper: Greenhouse descriptions arrive with HTML tags and encoded entities (&lt;p&gt;, &quot;, etc.).
CREATE OR REPLACE FUNCTION clean_job_text(raw_text TEXT)
RETURNS TEXT
LANGUAGE SQL
IMMUTABLE
STRICT
PARALLEL SAFE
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

-- Configurable technology dictionary with explicit boundary delimiters and false-positive guards.
CREATE TABLE IF NOT EXISTS tech_dictionary (
    tech_name TEXT PRIMARY KEY,
    category TEXT NOT NULL,
    match_regex TEXT NOT NULL,
    strip_regex TEXT,
    case_sensitive BOOLEAN NOT NULL DEFAULT FALSE,
    enabled BOOLEAN NOT NULL DEFAULT TRUE
);

-- Disable dictionary trigger during idempotent seed/resync to avoid double recomputation.
DROP TRIGGER IF EXISTS trg_tech_dictionary_resync ON tech_dictionary;

INSERT INTO tech_dictionary (tech_name, category, match_regex, strip_regex, case_sensitive, enabled)
VALUES
    ('Python',        'Language',      '(^|[^[:alnum:]_])python([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('Go',            'Language',      '(^|[^[:alnum:]_])(Go|Golang|golang)([^[:alnum:]_]|$)',                   'go[- ]+to[- ]+market', TRUE,  TRUE),
    ('Ruby',          'Language',      '(^|[^[:alnum:]_])ruby([^[:alnum:]_]|$)',                                 NULL,                  FALSE, TRUE),
    ('Ruby on Rails', 'Framework',     '(^|[^[:alnum:]_])(ruby on rails|rails)([^[:alnum:]_]|$)',                NULL,                  FALSE, TRUE),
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
    ('React',         'Framework',     '(^|[^[:alnum:]_])(react|reactjs|react\.js)([^[:alnum:]_]|$)',           NULL,                  FALSE, TRUE),
    ('Vue.js',        'Framework',     '(^|[^[:alnum:]_])(vue\.js|vuejs|vue)([^[:alnum:]_]|$)',                  NULL,                  FALSE, TRUE),
    ('Angular',       'Framework',     '(^|[^[:alnum:]_])angular([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Node.js',       'Framework',     '(^|[^[:alnum:]_])(node\.js|nodejs)([^[:alnum:]_]|$)',                    NULL,                  FALSE, TRUE),
    ('Django',        'Framework',     '(^|[^[:alnum:]_])django([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('FastAPI',       'Framework',     '(^|[^[:alnum:]_])fastapi([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Spring Boot',   'Framework',     '(^|[^[:alnum:]_])(spring boot|spring framework)([^[:alnum:]_]|$)',       NULL,                  FALSE, TRUE),
    ('GraphQL',       'API',           '(^|[^[:alnum:]_])graphql([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('AWS',           'Cloud & Infra', '(^|[^[:alnum:]_])(aws|amazon web services)([^[:alnum:]_]|$)',            NULL,                  FALSE, TRUE),
    ('GCP',           'Cloud & Infra', '(^|[^[:alnum:]_])(gcp|google cloud platform|google cloud)([^[:alnum:]_]|$)', NULL,              FALSE, TRUE),
    ('Azure',         'Cloud & Infra', '(^|[^[:alnum:]_])azure([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Kubernetes',    'Cloud & Infra', '(^|[^[:alnum:]_])(kubernetes|k8s|aks|eks|gke)([^[:alnum:]_]|$)',         NULL,                  FALSE, TRUE),
    ('Docker',        'Cloud & Infra', '(^|[^[:alnum:]_])docker([^[:alnum:]_]|$)',                               NULL,                  FALSE, TRUE),
    ('Terraform',     'Cloud & Infra', '(^|[^[:alnum:]_])terraform([^[:alnum:]_]|$)',                            NULL,                  FALSE, TRUE),
    ('Ansible',       'Cloud & Infra', '(^|[^[:alnum:]_])ansible([^[:alnum:]_]|$)',                              NULL,                  FALSE, TRUE),
    ('Helm',          'Cloud & Infra', '(^|[^[:alnum:]_])helm([^[:alnum:]_]|$)',                                 NULL,                  FALSE, TRUE),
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
    ('Snowflake',     'Data & DB',     '(^|[^[:alnum:]_])snowflake([^[:alnum:]_]|$)',                            NULL,                  FALSE, TRUE),
    ('Kafka',         'Data & DB',     '(^|[^[:alnum:]_])kafka([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('Spark',         'Data & DB',     '(^|[^[:alnum:]_])(apache spark|pyspark|spark)([^[:alnum:]_]|$)',         NULL,                  FALSE, TRUE),
    ('RabbitMQ',      'Data & DB',     '(^|[^[:alnum:]_])rabbitmq([^[:alnum:]_]|$)',                             NULL,                  FALSE, TRUE),
    ('dbt',           'Data & DB',     '(^|[^[:alnum:]_])dbt([^[:alnum:]_]|$)',                                  NULL,                  FALSE, TRUE),
    ('AI / LLM',      'AI & ML',       '(^|[^[:alnum:]_])(llm|llms|generative ai|genai|machine learning|pytorch|tensorflow|langchain)([^[:alnum:]_]|$)', NULL, FALSE, TRUE),
    ('Salesforce',    'Enterprise',    '(^|[^[:alnum:]_])salesforce([^[:alnum:]_]|$)',                           NULL,                  FALSE, TRUE),
    ('Cisco',         'Networking',    '(^|[^[:alnum:]_])cisco([^[:alnum:]_]|$)',                                NULL,                  FALSE, TRUE),
    ('SAP',           'Enterprise',    '(^|[^[:alnum:]_])sap([^[:alnum:]_]|$)',                                  NULL,                  FALSE, TRUE)
ON CONFLICT (tech_name) DO UPDATE SET
    category = EXCLUDED.category,
    match_regex = EXCLUDED.match_regex,
    strip_regex = EXCLUDED.strip_regex,
    case_sensitive = EXCLUDED.case_sensitive,
    enabled = EXCLUDED.enabled;

-- Materialized match table (at most one row per (source, source_id, tech_name)) kept in sync
-- automatically via triggers on job_listings and tech_dictionary for sub-millisecond dashboard reads.
CREATE TABLE IF NOT EXISTS job_technologies (
    source TEXT NOT NULL,
    source_id TEXT NOT NULL,
    tech_name TEXT NOT NULL REFERENCES tech_dictionary(tech_name) ON DELETE CASCADE,
    PRIMARY KEY (source, source_id, tech_name),
    FOREIGN KEY (source, source_id) REFERENCES job_listings(source, source_id) ON DELETE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_job_technologies_tech_name
    ON job_technologies (tech_name, source, source_id);

CREATE OR REPLACE FUNCTION refresh_job_technologies_for_row(p_source TEXT, p_source_id TEXT, p_title TEXT, p_description TEXT)
RETURNS VOID
LANGUAGE plpgsql
SECURITY DEFINER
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
SECURITY DEFINER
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
SECURITY DEFINER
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
SECURITY DEFINER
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

-- Backfill / sync job_technologies right now for existing rows.
SELECT resync_all_job_technologies();

CREATE TRIGGER trg_tech_dictionary_resync
AFTER INSERT OR UPDATE OR DELETE ON tech_dictionary
FOR EACH STATEMENT
EXECUTE FUNCTION trg_tech_dictionary_resync();

-- Enriched listing view with transparent, title-based seniority classification
-- explicitly separating identifiable tiers from 'Non classificabile'.
DROP VIEW IF EXISTS v_job_listings_table, v_job_technologies, v_job_locations, v_job_listings_enriched;

CREATE OR REPLACE VIEW v_job_listings_enriched AS
SELECT
    j.source,
    j.source_id,
    BTRIM(j.title) AS title,
    COALESCE(NULLIF(BTRIM(j.company), ''), 'Non specificata') AS company,
    BTRIM(j.location) AS location,
    j.description,
    BTRIM(j.url) AS url,
    COALESCE(j.removed, FALSE) AS removed,
    j.first_seen,
    j.last_seen,
    j.source_updated_at,
    j.removed_at,
    CASE
        WHEN BTRIM(j.title) ~* '\m(junior|jr\.?|intern|internship|trainee|graduate|entry[- ]?level|apprentice|student|stage)\M'
             AND BTRIM(j.title) !~* '\m(senior|sr\.?|director|vp|chief|manager)\M'
            THEN 'Junior / Entry'
        WHEN (BTRIM(j.title) ~* '\m(director|head|vp|vice president|chief|manager|mgr)\M'
              OR BTRIM(j.title) ~* '^(field\s+)?(cto|cfo|ceo|ciso|cro)\M')
             AND BTRIM(j.title) !~* '\mexecutive assistant\M'
            THEN 'Manager / Director / Exec'
        WHEN BTRIM(j.title) ~* '\m(staff|principal|lead)\M'
            THEN 'Staff / Principal / Lead'
        WHEN BTRIM(j.title) ~* '\m(senior|sr\.?)\M'
            THEN 'Senior'
        WHEN BTRIM(j.title) ~* '\m(intermediate|mid[- ]?level)\M'
            THEN 'Mid / Intermediate'
        ELSE 'Non classificabile'
    END AS seniority
FROM job_listings j;

-- Normalized location tokens (splitting multi-location Greenhouse strings on ';').
CREATE OR REPLACE VIEW v_job_locations AS
WITH raw_tokens AS (
    SELECT
        j.source,
        j.source_id,
        j.company,
        j.seniority,
        j.removed,
        j.first_seen,
        CASE
            WHEN COALESCE(NULLIF(BTRIM(j.location), ''), '') = '' THEN 'Non specificata'
            ELSE BTRIM(token)
        END AS raw_token
    FROM v_job_listings_enriched j
    LEFT JOIN LATERAL regexp_split_to_table(
        CASE WHEN COALESCE(NULLIF(BTRIM(j.location), ''), '') = '' THEN 'Non specificata' ELSE j.location END,
        ';'
    ) AS token ON TRUE
),
normalized AS (
    SELECT
        source,
        source_id,
        company,
        seniority,
        removed,
        first_seen,
        CASE
            WHEN raw_token = 'Remote Ireland' THEN 'Remote, Ireland'
            WHEN raw_token = 'Remote, US' THEN 'Remote, United States'
            ELSE raw_token
        END AS location_token
    FROM raw_tokens
)
SELECT
    source,
    source_id,
    company,
    seniority,
    removed,
    first_seen,
    location_token,
    CASE
        WHEN location_token = 'Non specificata' THEN 'Non specificata'
        WHEN location_token = 'Remote' THEN 'Remote (Unspecified)'
        WHEN location_token ~* '^Remote,\s*(.+)$' THEN BTRIM(substring(location_token FROM '^Remote,\s*(.+)$'))
        WHEN location_token ~* '^.+,\s*([^,]+)$' THEN BTRIM(substring(location_token FROM '^.+,\s*([^,]+)$'))
        WHEN source = 'jobstream' THEN 'Sweden'
        ELSE location_token
    END AS country_or_area
FROM normalized;

-- Technology matches per listing (at most once per (source, source_id, tech_name)).
CREATE OR REPLACE VIEW v_job_technologies AS
SELECT
    j.source,
    j.source_id,
    j.title,
    j.company,
    j.seniority,
    j.removed,
    j.first_seen,
    jt.tech_name,
    td.category
FROM job_technologies jt
JOIN v_job_listings_enriched j
  ON j.source = jt.source AND j.source_id = jt.source_id
JOIN tech_dictionary td
  ON td.tech_name = jt.tech_name AND td.enabled IS TRUE;

-- Browsable listing view with aggregated detected technologies for table display.
CREATE OR REPLACE VIEW v_job_listings_table AS
SELECT
    j.source,
    j.source_id,
    j.title,
    j.company,
    j.seniority,
    j.location,
    COALESCE(string_agg(jt.tech_name, ', ' ORDER BY jt.tech_name), '') AS technologies,
    j.first_seen,
    j.last_seen,
    j.removed,
    j.url
FROM v_job_listings_enriched j
LEFT JOIN v_job_technologies jt
  ON jt.source = j.source AND jt.source_id = j.source_id
GROUP BY
    j.source, j.source_id, j.title, j.company, j.seniority,
    j.location, j.first_seen, j.last_seen, j.removed, j.url;

-- Read-only privileges for Grafana reader.
GRANT SELECT ON job_listings TO grafana_reader;
GRANT SELECT ON ingestion_checkpoints TO grafana_reader;
GRANT SELECT ON tech_dictionary TO grafana_reader;
GRANT SELECT ON job_technologies TO grafana_reader;
GRANT SELECT ON v_job_listings_enriched TO grafana_reader;
GRANT SELECT ON v_job_locations TO grafana_reader;
GRANT SELECT ON v_job_technologies TO grafana_reader;
GRANT SELECT ON v_job_listings_table TO grafana_reader;
