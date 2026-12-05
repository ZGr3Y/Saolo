# Job Market Analytics

**A complete, lightweight data pipeline that turns real job postings into answers.**
Listings from seven public job boards are ingested by **n8n**, normalized and enriched inside **PostgreSQL 16**, and explored in an interactive **Grafana** dashboard, all orchestrated with **Docker Compose**.

![Stack](https://img.shields.io/badge/stack-n8n%20%7C%20PostgreSQL%2016%20%7C%20Grafana%2013-336791)
![Sources](https://img.shields.io/badge/sources-6%20(7%20boards)-2ea44f)
![Tech dictionary](https://img.shields.io/badge/tech%20dictionary-197%20entries-8250df)
![Tests](https://img.shields.io/badge/verification-10%20end--to--end%20suites-success)
![No secrets](https://img.shields.io/badge/repo-no%20secrets%2C%20no%20data-lightgrey)

> **Scope note**: this is a demonstrator, not the final TAP project. Every statistic refers **only to the 6 ingested sources** (Greenhouse boards of GitLab and Adyen, the Lever board of Spotify, English-language JobStream listings and the public Jobicy, Himalayas and Arbeitnow feeds), not to the whole job market. `first_seen` is the **first ingestion** into the local database; `published_at` is the publication date declared by the source (when available).

**Contents**: [Purpose](#purpose) · [What was built](#what-was-built) · [Technologies](#technologies-and-how-they-are-used) · [Architecture](#architecture) · [Data model](#data-model) · [n8n workflows](#n8n-workflows) · [Processing](#processing-inside-postgresql) · [Dashboard](#grafana-dashboard) · [A look at the data](#a-look-at-the-data) · [Security](#security) · [Verification](#verification) · [Getting started](#getting-started) · [Limitations](#known-limitations)

---

## Purpose

### The question

Anyone looking for a tech job, especially early in their career, asks the same things: *Which roles are in demand? How many openings are really junior? Which technologies come up most? How much work is remote? What does it pay?* Job boards answer one posting at a time, each in its own format. This project gathers listings from several sources into **one consistent data model** and answers those questions with numbers that are **filterable, verifiable and attributed to their source**.

### The technical and educational goal

In the spirit of the TAP course, the goal is not to rewrite existing tools but to **integrate them into a working pipeline**, from the source to the chart, and to be able to justify every choice and measure its limits:

```mermaid
flowchart LR
    A["1 · Ingest<br/>real APIs and feeds"] --> B["2 · Process<br/>clean, classify, extract"]
    B --> C["3 · Store<br/>full history, no deletes"]
    C --> D["4 · Explore<br/>interactive dashboard"]
    D --> E["5 · Prove<br/>repeatable verification"]
    style A fill:#e8f1fb,stroke:#3b82f6
    style B fill:#fdf2e9,stroke:#f97316
    style C fill:#eaf7ee,stroke:#22c55e
    style D fill:#f3eefc,stroke:#8b5cf6
    style E fill:#fbeaea,stroke:#ef4444
```

1. **Ingest** from real APIs and feeds, each with its own protocol (full snapshots, incremental streams, paginated feeds) and its own rate limits.
2. **Process**: clean the text, classify seniority, separate work mode from geography, extract technologies and salaries.
3. **Store** with full history: a closed offer is never deleted, it is marked with its closing date.
4. **Explore** in an interactive dashboard with filters, full-text search and source health.
5. **Prove** that everything works with repeatable verification scripts, on synthetic and real data.

### Guiding principles

| Principle | What it means here |
|---|---|
| **Public and respectful sources** | Only documented, key-free APIs/feeds; an identifying `User-Agent`; conservative frequencies (at most one cycle per hour where required); attribution and a link to the original posting on every row. |
| **Deterministic and explainable** | Seniority, role domain, technologies and salaries use deterministic SQL rules (never a generative model); every value records its provenance (`seniority_source`, `salary_source`), calibrated and verified on real data. Two optional Telegram workflows use an OpenAI-compatible LLM cleanly separated from analytics: `DailyTgDig00001` phrases the daily aggregate summary from counts with fact-drift verification and template fallback, and `DailyJrCards001` enriches up to 15 daily Junior IT listing excerpts (batched 3 per call, ≤2,200 chars each) using Postgres-authoritative metadata and automatic Postgres-only fallback. |
| **Efficient** | Never re-download what has not changed (HTTP 304), never rewrite what has not changed (change-detecting upserts), never recompute on every read what can be computed once on write (*Compute-on-Write*). |
| **Lightweight** | Three containers. Full-text search, classification and analytics live inside PostgreSQL, with no dedicated clusters. |
| **Secure and reproducible** | Images pinned by digest, constrained containers, a read-only dashboard role, no secrets and no ingested data in the repository: a fresh clone starts from empty volumes and collects its own data. |

---

## What was built

### Project evolution

The project started as a minimal demo and grew in steps. Each step is a GitHub issue (parent spec [#1](https://github.com/ZGr3Y/Saolo/issues/1)) with its own verification script.

```mermaid
timeline
    title From a 2-source demo to a multi-source analytics pipeline
    Baseline : 2 sources in one monolithic 10-minute workflow
             : 41% of listings without seniority, 2 juniors out of 305
    Issue 2 · Foundations : Hardened containers, n8n pruning
                          : Canonical idempotent schema, source registry
                          : Read-only grafana_reader, Source Health panel
    Issue 3 · JobStream : Dedicated 10-minute incremental workflow
                        : Removal events, published_at vs first_seen
    Issue 4 · Public feeds : Hourly Jobicy, Himalayas, Arbeitnow
                           : Expiry sweep, bounded HEAD closure checks, attribution
    Issue 5 · Corporate ATS : Registry-driven 30-minute snapshots
                            : HTTP 304 caching, per-board removal reconciliation
    Issue 6 · Calibration : Multilingual seniority cascade on real data
                          : Work mode vs geography, GIN full-text search
    Issue 7 · Salaries and tech : Salaries normalized to EUR per year
                                : 197-entry tech dictionary, discovery of missing tools
    Issue 9 · Daily Telegram digest : Junior IT role_domain & daily coverage tracking
                                    : Single-call LLM + verified fallback report store
                                    : Scheduled 00:15 Europe/Rome Telegram delivery
    Issue 15 · Daily Junior IT brief & cards : QuickChart PNG 7d-vs-day comparison
                                             : Batched LLM structured cards + Postgres fallback
                                             : Scheduled 00:20 Europe/Rome delivery (`DailyJrCards001`)
```

| Phase | What was done | Why |
|---|---|---|
| **Baseline** | 2 sources (Greenhouse GitLab, JobStream) in a single n8n workflow every 10 minutes, basic dashboard. | Starting point: a narrow dataset (41% of listings without seniority, 2 juniors out of 305) and a fragile workflow with no error isolation. |
| **#2 Foundations** | Hardened containers (memory/PID limits, `no-new-privileges`, rotated logs), n8n execution pruning, canonical idempotent schema, `ingestion_sources` registry, read-only `grafana_reader` with timeouts, *Source Health* panel. | Make the platform stable, measurable and secure before adding sources. |
| **#3 JobStream** | Dedicated 10-minute workflow with a persistent checkpoint, removal events, `published_at` kept apart from `first_seen`. | Follow the Swedish incremental stream without losing events and analyse closed offers over time. |
| **#4 Public feeds** | Hourly workflow for Jobicy, Himalayas and Arbeitnow, conditional requests, expiry sweep, bounded `HEAD` checks to discover closures, explicit attribution. | Widen the sample to remote and European offers while honouring the feeds' limits. |
| **#5 Corporate ATS** | 30-minute registry-driven workflow (Greenhouse GitLab/Adyen, Lever Spotify), HTTP 304, per-board removal reconciliation. | Adding a company takes one SQL row, not a workflow edit. |
| **#6 Calibration** | Multilingual seniority cascade calibrated on real listings, work mode separated from geography, indexed full-text search, new filters. | Make junior and geography analytics reliable and listings searchable by keyword. |
| **#7 Salaries and technologies** | Salary extraction and normalization to EUR/year, technology dictionary from 53 to 197 entries, discovery of missing technologies, company-name cleanup, salary panels and filter. | Answer "what does it pay?" and stop ignoring technologies outside the dictionary. |
| **#9 Daily Telegram digest** | `role_domain` (`IT`/`Non-IT`) classification, `ingestion_source_daily_status` coverage tracking, `daily_junior_it_digests` store + fact-drift verifier + deterministic fallback, and scheduled `00:15 Europe/Rome` n8n Telegram workflow (`DailyTgDig00001`). | Deliver one concise, verified daily English summary of junior IT technology demand without duplicate LLM calls, duplicate Telegram sends, or raw listing leaks. |
| **#15 Daily Junior IT brief & cards** | `daily_junior_it_card_runs` store + `v_daily_junior_it_card_runs`, QuickChart PNG generator, batched LLM structured job-card extractor (3 per call, max 15/day) with Postgres-only fallback, HTML chunker, and scheduled `00:20 Europe/Rome` n8n workflow (`DailyJrCards001`). | Send a daily visual technology comparison PNG and structured, description-grounded Junior IT job cards to Telegram without breaking #9–#14 contracts. |

**Today**: 5 active n8n workflows (91 nodes, no `Code` node), 9 tables, 46 SQL functions, 3 triggers and 8 analytical views, a 27-panel dashboard with 9 filters, 10 end-to-end verification suites.

### The journey of one listing

Let us follow one Jobicy posting, *"Junior Data Engineer · Python, Airflow · €45,000–€55,000"*, from the source to the chart.

```mermaid
sequenceDiagram
    autonumber
    participant S as Schedule Trigger (n8n)
    participant H as HTTP Request (n8n)
    participant J as Jobicy API
    participant P as PostgreSQL
    participant G as Grafana
    S->>H: hourly run of "Public Job Feeds"
    H->>P: read last ETag from ingestion_sources
    H->>J: GET /api/jobs with If-None-Match
    alt feed unchanged
        J-->>H: 304 Not Modified
        H->>P: record_ingestion_source_304() and stop, no parsing, no writes
    else feed changed
        J-->>H: 200 OK + JSON page
        H->>P: upsert_job_listings_batch(jsonb) - one statement for the whole page
        Note over P: BEFORE trigger (Compute-on-Write)<br/>seniority · work mode · country<br/>salary EUR/year · company · skill terms · tsvector
        Note over P: AFTER trigger<br/>tech_dictionary regexes → job_technologies
    end
    G->>P: panel queries on views, as grafana_reader
    P-->>G: Junior / Entry · Python, Airflow · band 50k-80k
```

1. **Scheduling** (n8n): every hour the `Schedule Trigger` of the *Public Job Feeds* workflow starts the Jobicy branch.
2. **Conditional request** (n8n `HTTP Request`): the request carries the `ETag` of the last response, stored in `ingestion_sources`. If the feed has not changed the source answers **304** and the cycle ends there.
3. **Mapping** (n8n `Postgres`): on a 200, one query maps the JSON page to the canonical shape (`source`, `source_id`, title, company, description, `jobLevel`, `salaryMin`/`salaryMax`, …) and passes it whole to `upsert_job_listings_batch(jsonb)`.
4. **Batch upsert** (PostgreSQL): a single `INSERT … ON CONFLICT` writes the batch; an identical existing listing is not rewritten (`IS DISTINCT FROM` guard).
5. **Compute-on-Write** (`BEFORE` trigger): on the HTML-free text it derives seniority (`Junior / Entry`, provenance `api_native` from `jobLevel`), work mode and country, salary (45,000–55,000 EUR/year, provenance `api_native`), cleaned company name, candidate skill terms and the full-text vector.
6. **Technologies** (`AFTER` trigger): the `tech_dictionary` regexes record *Python* and *Airflow* in `job_technologies`, one row per technology.
7. **Lifecycle**: when the posting disappears, a `HEAD` check answering `404`/`410` marks it `removed = true` with `removed_at`. The row stays in the database.
8. **Visualization** (Grafana): panels query the views as `grafana_reader`. The listing appears among the juniors, in the junior technology ranking, in the `50k-80k` band (midpoint 50,000) and in the table with its original link.

---

## Technologies and how they are used

```mermaid
flowchart TB
    subgraph DOCKER["Docker Compose · network jobs-net · images pinned by digest"]
        direction LR
        N8N["n8n 2.49.8<br/>ingestion and orchestration"]
        PG[("PostgreSQL 16<br/>storage, processing, search")]
        GF["Grafana 13.3.2<br/>dashboard as code"]
        N8N -- "SQL function calls<br/>(JSONB batches)" --> PG
        GF -- "SELECT on views<br/>as grafana_reader" --> PG
    end
    T["Bash + psql + Python<br/>verification suites"] -. "rolled-back fixtures,<br/>read-only audits" .-> PG
    T -. "runs workflows" .-> N8N
    T -. "runs every panel query" .-> GF
    GIT["Git + GitHub Issues<br/>dev → main"] -. "versions schema, workflows,<br/>dashboard, tests" .-> DOCKER
```

| Technology | Role in the pipeline | Where |
|---|---|---|
| **Docker + Docker Compose** | Reproducible, isolated execution of the services | [`compose.yaml`](compose.yaml) |
| **n8n 2.49.8** | Ingestion and orchestration: scheduling, HTTP calls, per-source error handling | [`n8n/workflows/`](n8n/workflows/) |
| **PostgreSQL 16** (SQL, PL/pgSQL) | Storage, normalization, classification, full-text search, analytical views | [`postgres/init/`](postgres/init/) |
| **Grafana 13.3.2** | Exploration: interactive dashboard provisioned as code | [`grafana/`](grafana/) |
| **Bash, psql, Python 3** | Repeatable end-to-end verification | [`tests/`](tests/) |
| **Git + GitHub Issues** | Versioning and issue-driven development (`dev` → `main`) | [repository](https://github.com/ZGr3Y/Saolo) |

### Docker and Docker Compose

Each service runs in its own container on the `jobs-net` Docker network. `compose.yaml` declares images **pinned by SHA256 digest** (the same hash always yields the same software), start-up dependencies with `healthcheck`s (n8n and Grafana start only once the database is ready), persistent volumes (`jobs_data`, `n8n_data`, `grafana_data`) that survive upgrades, and security limits: maximum memory and process counts, `no-new-privileges`, rotated JSON logs, ports published on `127.0.0.1` only. Passwords come from `.env`, which Git ignores. Compose does not replace the code that ingests or processes data: it describes how the services start and connect.

### n8n: ingestion and orchestration

n8n is a node-based workflow orchestrator. Here it decides **when** and **how** each source is queried and when the daily Telegram reports are generated and delivered. Three ingestion workflows are split by cadence and protocol (10, 30 and 60 minutes) so one source's hourly limit or a `503` never blocks the others, while two daily workflows run at `00:15` (aggregate digest) and `00:20 Europe/Rome` (QuickChart PNG + structured Junior IT job cards). Only native nodes are used:

| Node | Used for |
|---|---|
| `Schedule Trigger`, `Manual Trigger` | Scheduled or on-demand runs |
| `HTTP Request` | `If-None-Match` / `If-Modified-Since` headers, timeouts, 2 retries on `5xx`/`429`; `HEAD` closure checks; QuickChart PNG rendering (`POST`); OpenAI-compatible `/chat/completions` calls (`retryOnFail: false`, `neverError: true`) |
| `If`, `Filter` | Routing, e.g. the 304 branch versus the 200 branch, or `should_call_llm` / `should_send` / `delivery_status !== 'delivered'` guards |
| `Set`, `Split Out`, `Aggregate` | Reshaping items into one batch per source |
| `Postgres` | Reading the source registry and calling the database functions (including digest and card-run state, batching, formatting, and outcome tracking) |
| `Telegram` | Delivering the HTML-escaped plain-text digest (`sendMessage`), the QuickChart PNG (`sendPhoto`), and chunked HTML job cards (`appendAttribution: false`, `retryOnFail: false`, `onError: continueErrorOutput`) |

Transformation logic does not live in JavaScript `Code` nodes but in versioned, testable SQL functions: n8n carries the raw JSON to the database, which normalizes it. Successful executions are not stored, logs are pruned after 24 h and telemetry is off, so n8n's internal SQLite stays small.

### PostgreSQL 16: the processing core

Almost all project logic lives in [`02-schema.sql`](postgres/init/02-schema.sql), an **idempotent** script that can be re-run at any time: it creates or updates tables, functions, triggers and views, then recomputes the derived values that changed.

| Feature | How it is used |
|---|---|
| **Tables and constraints** | 9 tables with `CHECK` constraints and foreign keys: `job_listings` (key `(source, source_id)`, enumerations, experience years, salaries and `removed`/`removed_at` consistency), `job_technologies`, `tech_dictionary`, `currency_rates`, `ingestion_sources` (ETags, checkpoints and health counters), `ingestion_checkpoints`, `ingestion_source_daily_status` (daily coverage), `daily_junior_it_digests` (`generation_mode`, `llm_call_count` `0..1`, and `chk_daily_digest_delivery_consistency`), and `daily_junior_it_card_runs` (`chk_daily_jr_cards_delivery_consistency`). |
| **JSONB** | Batch functions (`upsert_job_listings_batch`, `ingest_ats_board_snapshot`, `apply_job_removals_batch`) take a whole JSON array and expand it with `jsonb_to_recordset` / `jsonb_array_elements`: one call writes a whole feed. |
| **`INSERT … ON CONFLICT` + `IS DISTINCT FROM`** | Upserts that preserve `first_seen`, ignore out-of-order updates and skip unchanged rows (no MVCC churn). |
| **PL/pgSQL and triggers** | A `BEFORE INSERT OR UPDATE` trigger (*Compute-on-Write*) runs the classifiers only when their inputs change; an `AFTER` trigger materializes technologies; a dictionary trigger re-tags the corpus when a technology is added or edited. |
| **Regular expressions (ARE)** | HTML cleanup, multilingual seniority cascade, experience years, bounded technology matching with exclusion lists, salary amounts and periods with lookahead/lookbehind. |
| **Full-text search** | Weighted `tsvector` (title A, company B, description C) with a **GIN** index, queried with `websearch_to_tsquery`: `"phrases"`, `OR` and `-exclusions`, never interpreted as SQL. |
| **Analytical views** | `v_job_listings_enriched`, `v_job_locations`, `v_job_technologies`, `v_job_listings_table`, `v_source_health`, `v_tech_candidates` (which the dashboard reads exclusively), plus `v_daily_junior_it_digests` and `v_daily_junior_it_card_runs`. |
| **In-database security** | `SECURITY INVOKER` functions with a locked `search_path`, `security_invoker` views, a `SELECT`-only `grafana_reader` with forced read-only transactions and a 10 s `statement_timeout`. |

### Grafana: exploration

The dashboard is **provisioned as code**: the JSON in [`grafana/dashboards/`](grafana/dashboards/) is loaded automatically and reloaded on change, so it is versioned with the rest of the project. The PostgreSQL datasource uses `grafana_reader`. **Variables** (Search, Source, Company, Seniority, Seniority Source, Work Mode, Role Domain, Salary Band, Status) are interpolated into SQL with `${var:sqlstring}`, Grafana's escaping that prevents SQL injection. The 27 panels use stats, pie, bar and time-series charts and tables.

### Bash, psql and Python: verification

Each phase has a `tests/verify_*.sh` script that runs against the live stack. Bash drives the steps; SQL unit seams run synthetic fixtures **inside transactions closed with `ROLLBACK`** and real-corpus audits in `READ ONLY` transactions, while cross-process Python CLI and n8n E2E tests (`verify_daily_digest.sh`, `verify_telegram_digest.sh`) isolate synthetic `tdd_*` / `2024-08-*` / `2099-*` fixtures and remove only those synthetic fixtures via `EXIT` traps so live data is never polluted; Python parses the dashboard and workflow JSON to check their structure (filters present, no `Code` node) and runs **every panel query as `grafana_reader`** across several filter combinations. Some scripts also run the real n8n workflows twice in a row to prove HTTP 304 caching and idempotency.

### What was deliberately left out

Kafka, Spark, Elasticsearch/Kibana and LLM-based listing parsers, typical of larger pipelines, were **excluded on purpose**. With a few thousand listings and updates at most every 10 minutes, PostgreSQL handles buffering, processing and full-text search in one service, and three containers are easier to explain, verify and maintain. For seniority, role domain, technologies and salaries, deterministic SQL rules were preferred to generative models: reproducible results, declared provenance, no hallucinations, zero cost. An optional OpenAI-compatible summarizer is used *only* for the two Telegram workflows — never for database classification, analytics, or Grafana: `DailyTgDig00001` phrases the aggregate digest strictly from counts with fact-drift verification and template fallback, while `DailyJrCards001` optionally extracts concise per-card bullets from up to 15 Junior IT description excerpts (3 per call) backed by Postgres-authoritative metadata and automatic Postgres-only fallback.

---

## Architecture

```mermaid
flowchart LR
    subgraph SRC["External sources (public, key-free)"]
        GH["Greenhouse<br/>GitLab · Adyen"]
        LV["Lever<br/>Spotify"]
        JS["JobStream<br/>Arbetsförmedlingen (en)"]
        JC["Jobicy"]
        HM["Himalayas"]
        AN["Arbeitnow (EU)"]
    end
    subgraph N8N["n8n · 5 modular workflows"]
        W30["Corporate ATS Snapshots<br/>every 30 min"]
        W10["JobStream Incremental<br/>every 10 min"]
        W60["Public Job Feeds and<br/>Closure Checks · every 60 min"]
        WDG["Daily Junior IT Telegram Digest<br/>00:15 Europe/Rome"]
        WCD["Daily Junior IT Brief & Cards<br/>00:20 Europe/Rome"]
    end
    subgraph DB["PostgreSQL 16 · database jobs"]
        REG[("ingestion_sources<br/>registry · ETag · checkpoint · errors")]
        JL[("job_listings<br/>Compute-on-Write")]
        JT[("job_technologies")]
        DG[("daily_junior_it_digests<br/>aggregated summary + delivery guard")]
        CR[("daily_junior_it_card_runs<br/>chart + card delivery runs")]
        V["Analytical views<br/>security_invoker"]
    end
    GF["Grafana 13.3.2<br/>Job Market Analytics<br/>(grafana_reader, read-only)"]
    TG["Telegram Bot API<br/>HTML digest, PNG chart & cards"]
    GH & LV --> W30
    JS --> W10
    JC & HM & AN --> W60
    W30 & W10 & W60 <--> REG
    W30 & W10 & W60 --> JL
    JL --> JT
    JL & JT --> V
    REG --> V
    V --> GF
    JL & JT & REG --> DG
    WDG <--> DG
    JL & JT --> CR
    WCD <--> CR
    WDG & WCD --> TG
```

### Active sources

| Source | `source` / `source_board` | Connector | Interval | Strategy |
|---|---|---|---|---|
| Greenhouse · GitLab Careers | `greenhouse` / `gitlab` | `greenhouse` | 30 min | full snapshot + removal reconciliation |
| Greenhouse · Adyen Careers | `greenhouse` / `adyen` | `greenhouse` | 30 min | full snapshot + removal reconciliation |
| Lever · Spotify Careers | `lever` / `spotify` | `lever` | 30 min | full snapshot + removal reconciliation |
| Arbetsförmedlingen JobStream | `jobstream` | `jobstream` | 10 min | `updated-after` incremental stream (`en` only) with removal events |
| Jobicy Remote Jobs | `jobicy` | `jobicy` | 60 min | paginated feed + `HEAD` closure checks |
| Himalayas Remote Jobs | `himalayas` | `himalayas` | 60 min | paginated feed + `expires_at` (expiry sweep) |
| Arbeitnow Job Board | `arbeitnow` | `arbeitnow` | 60 min | feed + `HEAD` closure checks |

The `ingestion_sources` registry is the source of truth for endpoints, intervals, attribution, last `ETag`/`Last-Modified` and observability (`total_runs`, `http_304_hits`, `consecutive_failures`, `last_error`), shown in Grafana through `v_source_health`.

### Services and containers

| Service | Image (pinned by digest) | Endpoint | Persistent volume |
|---|---|---|---|
| `jobs-db` | `postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a` (16.16) | `jobs-db:5432` (network `jobs-net`) | `jobs_data` |
| `n8n` | `docker.n8n.io/n8nio/n8n@sha256:9a83f64039070a846723cdf7d95b85db9ad1e6fadb38cad1ca12eceb04e04f33` (2.49.8) | `http://localhost:5678` | `n8n_data` |
| `grafana` | `grafana/grafana:13.3.2-ubuntu@sha256:968928c8bc1fa005af703eb608676b5942241a7139848d981086ea83ed96e3c1` | `http://localhost:3000` | `grafana_data` |

Shared Docker network: `jobs-net` (`external: true` in `compose.yaml`).

### Repository layout

```text
.
├── compose.yaml                      # 3 services, hardening, healthchecks, external volumes/network
├── .env.example                      # environment template (no real passwords); .env is git-ignored
├── postgres/init/
│   ├── 01-init.sh                    # creates the read-only grafana_reader role (empty volume only)
│   └── 02-schema.sql                 # canonical idempotent schema, functions, triggers, views
├── n8n/workflows/
│   ├── corporate-ats-snapshots.json  # Corporate ATS Snapshots (30m)
│   ├── jobstream-incremental.json    # JobStream Incremental Ingestion (10m)
│   ├── public-job-feeds.json         # Public Job Feeds & Closure Checks (60m)
│   ├── daily-telegram-digest.json    # Daily Junior IT Telegram Digest (00:15 Europe/Rome)
│   ├── daily-junior-it-cards.json    # Daily Junior IT Brief & Cards (00:20 Europe/Rome)
│   └── job-market-ingestion.json     # legacy monolithic workflow, RETIRED (active: false)
├── grafana/
│   ├── dashboards/job-market-analytics.json        # provisioned dashboard (uid job-market-analytics)
│   └── provisioning/                               # dashboard provider + datasource template
├── scripts/
│   └── generate_daily_digest.py                    # single-call LLM / fallback digest CLI
└── tests/verify_*.sh                 # end-to-end verification suites (see Verification)
```

Workflows are versioned without credentials or secrets.

---

## Data model

```mermaid
erDiagram
    ingestion_sources ||--o{ job_listings : "feeds (source, source_board)"
    ingestion_sources ||--o{ ingestion_source_daily_status : "daily coverage (Europe/Rome)"
    job_listings ||--o{ job_technologies : "mentions (max 1 per technology)"
    tech_dictionary ||--o{ job_technologies : "matched by regex"
    currency_rates ||..o{ job_listings : "normalizes salary to EUR"

    ingestion_sources {
        text source_key PK
        text connector
        text board_token
        text attribution_text
        text etag
        timestamptz last_checkpoint
        int http_304_hits
        int consecutive_failures
        text last_error
    }
    ingestion_source_daily_status {
        date report_date PK
        text source_key PK
        int success_runs
        int error_runs
        text last_status
        text last_error
        timestamptz updated_at
    }
    job_listings {
        text source PK
        text source_id PK
        text source_board
        text title
        text department
        text company
        text description
        timestamptz first_seen
        timestamptz published_at
        timestamptz expires_at
        bool removed
        timestamptz removed_at
        text seniority "derived"
        text seniority_source "derived"
        smallint min_years_experience "derived"
        text work_mode "derived"
        text country_or_area "derived"
        text role_domain "derived"
        int salary_min_eur_year "derived"
        int salary_max_eur_year "derived"
        text salary_source "derived"
        text_array skill_terms "derived"
        tsvector search_tsv "derived, GIN"
    }
    job_technologies {
        text source PK
        text source_id PK
        text tech_name PK
    }
    tech_dictionary {
        text tech_name PK
        text category
        text match_regex
        text strip_regex
        bool case_sensitive
        bool enabled
    }
    currency_rates {
        text currency PK
        numeric eur_per_unit
        date as_of
    }
    daily_junior_it_digests {
        date report_date PK
        text timezone
        int cohort_size
        int listings_with_tech
        text coverage_status
        text_array incomplete_sources
        jsonb cohort_summary
        text message_text
        text generation_mode
        text fallback_reason
        text llm_endpoint
        text llm_model
        int llm_call_count
        text delivery_status
        timestamptz delivered_at
        int delivery_attempts
    }
    daily_junior_it_card_runs {
        date report_date PK
        text timezone
        int cohort_size
        int cards_selected
        bool chart_sent
        int messages_sent
        int llm_batch_calls
        int llm_cards_enriched
        int fallback_cards
        text delivery_status
        timestamptz delivered_at
        int delivery_attempts
    }
```

Columns marked *derived* are computed by the `BEFORE` trigger (Compute-on-Write), never by n8n and never at dashboard read time.

---

## n8n workflows

Five independent, published and active workflows (`Europe/Rome`), each with a `Schedule Trigger` and a `Manual Trigger`. Every ingestion source is isolated: a network, HTTP or SQL error is recorded with `record_ingestion_source_error()` without stopping the others.

```mermaid
flowchart TD
    T(["Schedule Trigger"]) --> R["Postgres: read enabled sources<br/>+ last ETag / Last-Modified"]
    R --> H["HTTP Request<br/>If-None-Match · If-Modified-Since"]
    H --> C{"status?"}
    C -- "304" --> N["record_ingestion_source_304()<br/>no parsing, no writes"]
    C -- "200" --> U["one batch call<br/>upsert / ingest_ats_board_snapshot"]
    C -- "error" --> E["record_ingestion_source_error()<br/>other sources continue"]
    U --> X["reconcile_board_snapshot() · sweep_expired_job_listings()<br/>bounded HEAD checks (≤ 15/h)"]
```

- **`Corporate ATS Snapshots (30m)`**: reads the enabled boards with connector `greenhouse` or `lever` from `ingestion_sources` (adding a board needs one registry row). One conditional request per board. **HTTP 304** → `record_ingestion_source_304()` with no upsert; **HTTP 200** → `ingest_ats_board_snapshot()` normalizes Greenhouse `{jobs:[...]}` or Lever `[...]`, runs a single batch upsert, and `reconcile_board_snapshot()` marks missing listings as removed (never deleted), scoped to the `(source, source_board)` pair. An empty snapshot removes nothing.
- **`JobStream Incremental Ingestion (10m)`**: persistent checkpoint in `ingestion_sources` with a 5-minute overlap (`updated-after` in `Europe/Stockholm`), an active branch (`identified_language = 'en'`) aggregated into one batch upsert, a removal branch applied with `apply_job_removals_batch()` only to tracked records, monotonic progress with `advance_jobstream_checkpoint()`.
- **`Public Job Feeds & Closure Checks (60m)`**: Jobicy (up to 2 pages), Himalayas (up to 3 pages) and Arbeitnow with conditional requests and one batch upsert per source; `sweep_expired_job_listings()` closes listings whose `expires_at` has passed; at most **15 `HEAD` requests per hour** (`select_stale_paginated_urls`) check Jobicy/Arbeitnow URLs not checked for 24 h: `404`/`410` → removed, `200` → alive, anything else ignored.
- **`Daily Junior IT Telegram Digest` (`DailyTgDig00001`, daily at `00:15 Europe/Rome`)**: runs entirely on 12 native n8n nodes (no `Code` nodes) using runtime env vars (`N8N_BLOCK_ENV_ACCESS_IN_NODE=false`, `host.docker.internal:host-gateway` for local Ollama/llama.cpp). `Prepare Daily Digest` calls `prepare_daily_junior_it_digest()` for yesterday in `Europe/Rome` (or `$env.DIGEST_REPORT_DATE` when set); if `should_call_llm` is true, `HTTP POST LLM Chat Completions` sends at most **1** request (`retryOnFail: false`, optional `Authorization: Bearer` when `DIGEST_LLM_API_KEY` is non-empty) and `Finalize Daily Digest` validates or falls back via `finalize_daily_junior_it_digest()`. If `delivery_status !== 'delivered'`, `If Telegram Configured` verifies `$env.TELEGRAM_CHAT_ID`, sends HTML-escaped plain text via `Send Telegram Digest` (`Telegram Digest Bot` credential, `parse_mode: "HTML"`, `appendAttribution: false`, `disable_web_page_preview: true`, `retryOnFail: false`, `onError: "continueErrorOutput"`), and persists the outcome via `mark_daily_digest_delivered()` or `mark_daily_digest_delivery_failed()`. Retries after a Telegram failure reuse the persisted digest without calling the LLM again, and runs after `'delivered'` exit cleanly with zero duplicate sends.
- **`Daily Junior IT Brief & Cards` (`DailyJrCards001`, daily at `00:20 Europe/Rome`)**: runs entirely on 14 native n8n nodes (no `Code` nodes) separately from `DailyTgDig00001`. `Prepare Brief & Chart` calls `prepare_daily_junior_it_brief_chart()`, checks `daily_junior_it_card_runs` idempotency (`already_delivered`), and builds a QuickChart Chart.js v2 horizontal bar payload comparing top 7-day vs daily Junior IT technologies. If `should_send`, `HTTP POST QuickChart PNG` renders a PNG chart sent via `Send Telegram Chart Photo` (`sendPhoto`), falling back to `Send Telegram Brief Fallback` if QuickChart fails. `Get Card Batches` (`get_daily_junior_it_card_batches(batch_size=3, max_cards=15)`) partitions selected Junior IT listings into batches of 3 (excerpts truncated to 2,200 chars), calls `HTTP POST LLM Card Batch` when `DIGEST_LLM_*` is configured (`max_tokens: 4500`, `retryOnFail: false`, `neverError: true`), merges Postgres-authoritative title/company/location/work-mode/salary/tech/URL metadata with extracted bullets or automatic Postgres-only fallback in `format_daily_junior_it_card_batch_messages()` (escaped via `escape_telegram_html()`, chunked ≤3,800 chars), delivers messages with `Send Telegram Card Batch`, and records run telemetry via `record_daily_junior_it_cards_outcome()`.

```mermaid
flowchart TD
    S(["Schedule 00:15 Europe/Rome<br/>or Manual Trigger"]) --> P["Prepare Daily Digest<br/>prepare_daily_junior_it_digest()"]
    P --> L{"should_call_llm?"}
    L -- "true" --> H["HTTP POST /chat/completions<br/>retryOnFail=false, neverError=true"]
    H --> F["Finalize Daily Digest<br/>finalize_daily_junior_it_digest()"]
    L -- "false" --> D{"delivery_status !== 'delivered'?"}
    F --> D
    D -- "false (already delivered)" --> Z(["Stop: 0 duplicate sends"])
    D -- "true" --> C{"TELEGRAM_CHAT_ID set?"}
    C -- "false" --> E["Record Delivery Error<br/>mark_daily_digest_delivery_failed()"]
    C -- "true" --> TG["Send Telegram Digest<br/>parse_mode=HTML, appendAttribution=false"]
    TG -- "error output" --> E
    TG -- "main output" --> OK{"Telegram ok?"}
    OK -- "true" --> OKDB["Record Delivery Success<br/>mark_daily_digest_delivered()"]
    OK -- "false" --> E
```

All requests use `User-Agent: TAP-JobMarketAnalytics-Demo/1.0 (Academic/Non-Commercial)` and conservative intervals (10/30/60 minutes).

### Computational optimizations

| Optimization | Effect |
|---|---|
| **HTTP 304 / conditional requests** | `ETag` and `Last-Modified` stored per source; a 304 causes no parsing and no writes (`http_304_hits` counter). |
| **JSONB batch upsert** | `upsert_job_listings_batch()` takes the whole batch in one statement (`jsonb_to_recordset` + `INSERT ... ON CONFLICT`), deduplicates keys, preserves `first_seen`, drops out-of-order updates (`source_updated_at`) and skips unchanged rows with an `IS DISTINCT FROM` guard (zero MVCC churn). |
| **Compute-on-Write** | The `BEFORE INSERT OR UPDATE` trigger computes `work_mode`, `country_or_area`, `role_domain`, seniority (`seniority`, `seniority_source`, `min_years_experience`), normalized salary (`salary_*`), candidate skill terms (`skill_terms`) and the search `tsvector` **only when inputs change** (title, department, company, location, description, native fields, raw amounts). Technologies are materialized in `job_technologies` by an `AFTER` trigger on title/description. Dashboard queries read precomputed values. |
| **Indexed full-text search** | `search_tsv` (title weight A, company B, cleaned description C) with GIN index `idx_job_listings_search_tsv`. |
| **Churn-free recalibration** | `refresh_job_listings_derived()` re-applies classification, salary, company and discovery rules to stored rows and writes only those whose derived values change (run automatically by `02-schema.sql`). |
| **n8n execution pruning** | `EXECUTIONS_DATA_PRUNE=true`, max 24 h / 100 executions, successful executions not saved (`EXECUTIONS_DATA_SAVE_ON_SUCCESS=none`), errors saved in full. |

---

## Processing inside PostgreSQL

```mermaid
flowchart LR
    IN["raw row<br/>title · department · company · location<br/>description · native fields"] --> CL["clean_job_text()<br/>HTML entities, tags, spaces"]
    CL --> SEN["classify_job_seniority()"]
    IN --> RD["classify_job_role_domain()<br/>IT vs Non-IT (title + dept)"]
    CL --> WM["derive_job_work_mode()<br/>derive_job_country_or_area()"]
    CL --> SAL["derive_job_salary()"]
    CL --> SK["extract_skill_terms()"]
    IN --> CO["normalize_company_name()"]
    CL --> TS["search_tsv<br/>A title · B company · C text"]
    CL --> TECH["tech_dictionary regexes<br/>(AFTER trigger)"]
    SEN & RD & WM & SAL & SK & CO & TS --> ROW[("job_listings<br/>derived columns")]
    TECH --> JT[("job_technologies")]
```

### Text cleanup

`clean_job_text()` decodes HTML entities (including double-encoded ones), strips tags and normalizes whitespace; every regex works on the cleaned text.

### Deterministic seniority cascade (`classify_job_seniority`)

No generative model: every classification is reproducible and its provenance is stored in `seniority_source`.

```mermaid
flowchart TD
    A["listing"] --> B{"reliable native level?<br/>Jobicy jobLevel · Himalayas seniority<br/>JobStream experience_required"}
    B -- "yes, not contradicted by title or ≥3 yrs" --> R1["api_native"]
    B -- "no / Director, Manager, Exec / Any" --> C{"title rule matches?<br/>multilingual, false friends removed"}
    C -- "yes" --> R2["title_rule"]
    C -- "no" --> D{"minimum years of experience<br/>in the description?"}
    D -- "0–1 → Junior · 2–4 → Mid · 5+ → Senior" --> R3["years_regex"]
    D -- "no" --> R4["unclassified → Not specified"]
    style R1 fill:#eaf7ee,stroke:#22c55e
    style R2 fill:#e8f1fb,stroke:#3b82f6
    style R3 fill:#fdf2e9,stroke:#f97316
    style R4 fill:#f1f1f1,stroke:#9ca3af
```

1. **`api_native`**: structured source fields. Jobicy `jobLevel` and Himalayas `seniority` map `Junior/Entry-level` → `Junior / Entry`, `Midweight/Mid-level` → `Mid / Intermediate`, `Senior` → `Senior`; JobStream `experience_required = false` → `Junior / Entry` (covered by fixtures: in the current corpus every English JobStream listing requires experience). Generic values (`Any`) are ignored. Native *Director/Manager/Exec* levels are **not** trusted (the real-data audit showed Jobicy assigning `Director` to individual roles such as *Account Executive* or *LLM Engineer*) and fall through. A native entry-level signal contradicted by the title (senior words such as `Senior`, `Staff`, `Principal`, `Director`, `VP`, `Chief`, `Head`, or a `Manager` role without an entry-level noun, e.g. *Project Manager* labelled *Entry-level*) or by `min_years_experience >= 3` extracted from the description never yields `Junior / Entry` and falls through to the title rules.
2. **`title_rule`**: multilingual title rules. Strong entry-level markers (`Intern`, `Internship`, `Working Student`, `Werkstudent`, `Praktikum`/`Pflichtpraktikum`/`Praktikant`, `Apprentice`, `Ausbildung`, `Azubi`, `Stagiaire`, `Stage`, `Stagista`, `Tirocinio`, `Alternance`, `Trainee`) win over role words such as *Manager* (e.g. *Werkstudent:in Booking Manager:in*); weak markers (`Junior`, `Graduate`, `New Grad`, `Entry-level`, `Early Career`, `Student`) are cancelled by `Lead` too. Both strong and weak `Junior / Entry` title matches are vetoed and fall through when `min_years_experience >= 3` is extracted from the description. False friends are neutralized first: `Associate Director` (stays Director), `Associate Counsel`, `Executive Assistant`, `Mid-Market`, `Postgraduate`, `Early-Stage`, `Stage Manager` and entry-level programme staff (`Internship Program Manager`, `Early Career Recruiter`, `Student Success Manager`). Then `Manager / Director / Exec`, `Staff / Principal / Lead`, `Senior`, `Mid / Intermediate` (`Intermediate`, `Mid-level`, `Medior`).
3. **`years_regex`**: minimum years of experience in the description (`extract_min_years_experience`): `0–1` → `Junior / Entry`, `2–4` → `Mid / Intermediate`, `5+` → `Senior`. Recognizes English, German, French, Swedish and Italian phrasing (`5+ years of experience`, `Experience: 3+ years`, `10 years’ … experience`, `2 Jahre Berufserfahrung`, `1 à 2 ans d'expérience`, `3 års erfarenhet`). Ignores company history (`founded over 25 years ago`, `we have 20 years of experience`), minimum age (`18+ years old`, `18 years or older`) and contract lengths (`2-year contract`, `3 year fixed-term`). When a listing states several requirements (*5+ years overall, 1+ year with Kubernetes*), the **highest** minimum wins.
4. **`unclassified`** → `Not specified`.

### Role domain (`classify_job_role_domain`)

`job_listings.role_domain` (`IT` or `Non-IT`, checked by `chk_job_listings_role_domain`) separates technical IT roles from non-IT roles cleanly:

1. **Title + structured department only**: `classify_job_role_domain(title, department)` inspects `title` (and falls back to an IT/Engineering/Data/Security `department` only for generic titles such as `Graduate Engineer` or `Summer Intern`). It **never** inspects `description` technology mentions, so a non-IT listing mentioning Python, SQL, or Salesforce stays `Non-IT`.
2. **Non-IT vetoes first**: multilingual vetoes catch commercial/sales/GTM (`Sales`, `Business Developer`, `Account Executive/Manager`, `SDR`/`BDR`, `Customer Success/Support/Insights`, `Vertrieb`), marketing/content/communications (`Marketing`, `Content Creator`, `Social Media`, `Communications`, `SEO`/`SEM`), HR/people/talent/admin (`Recruiter`, `Talent Acquisition/Operations`, `People & Culture`, `Assistant RH`, `Founder's Associate`, `Office Coordination`), legal/regulatory/financial-ops (`Legal`, `Counsel`, `Regulatory`, `Accounts Payable`, `Financial Risk/Crime`, `Royalty Operations`, `Credit Operations`, `Fund/Asset Management`, non-security `Compliance`), and physical/clinical/energy/AI-trainer roles (`Fitting & Quality`, `Energy Efficiency`, `Clinical Research`, `Language Specialist`, `AI Trainer`). Bare `finance` is intentionally **not** vetoed so roles such as `Junior Data & AI Engineer (Finance)` stay `IT`.
3. **Positive IT role families**: software/systems/platform/web/mobile/embedded/robotics engineering (multilingual EN/DE/FR/SV/NL/IT), data/BI/analytics/AI-ML roles (`Data Engineer`, `Data Scientist`, `Data Analyst`, `BI`, `AI/ML`), and infrastructure/cloud/DevOps/SRE/security/QA/test/IT support/sysadmin roles.

### Daily Junior IT cohort & source coverage

- **`ingestion_source_daily_status`**: records per-source daily `success_runs`, `error_runs`, `last_status`, and `last_error` keyed by `(report_date, source_key)` in `Europe/Rome`. Updated automatically by `record_ingestion_source_daily_status()` inside `record_ingestion_source_success()`, `record_ingestion_source_304()`, `advance_jobstream_checkpoint()`, and `record_ingestion_source_error()`.
- **`get_daily_source_coverage(p_report_date)`**: checks all enabled rows in `ingestion_sources` against `ingestion_source_daily_status` (`success_runs > 0` and `last_status <> 'error'`), with a historical fallback (`last_success_at` or `first_seen` listings during that `Europe/Rome` day without a same-day error) when no daily-status row exists. Returns `'complete'` iff every enabled source is covered, else `'incomplete'` with `incomplete_sources[]`.
- **`get_daily_junior_it_tech_counts(p_report_date)` & `get_daily_junior_it_cohort_summary(p_report_date)`**: scope listings to `seniority = 'Junior / Entry'`, `role_domain = 'IT'`, and the half-open `Europe/Rome` calendar day `[p_report_date 00:00, p_report_date+1 00:00)` on `first_seen` (active and removed rows alike, matching Grafana `Status = All`). Cohort totals count distinct `(source, source_id)` postings and retain eligible zero-tech junior IT listings in the denominator; each technology is counted at most once per listing (`is_majority` requires `cohort_size >= 2` and strictly `mention_count * 2 > cohort_size`; ties share `DENSE_RANK()`). Empty days return `cohort_size = 0` and `technologies = []`.

### Daily digest store, verifier & LLM fallback

- **Persisted report store (`daily_junior_it_digests` & `v_daily_junior_it_digests`)**: keyed by `report_date` (`Europe/Rome`), storing only the aggregated `cohort_summary` JSONB (top-5 `ranked_technologies` counts, cohort totals, and source coverage — never individual listings, titles, companies, URLs, descriptions, or CV data), `message_text`, `generation_mode` (`'llm'` | `'template_fallback'`), `fallback_reason`, `llm_endpoint`, `llm_model`, `llm_call_count` (`0..1`), and Telegram delivery state (`delivery_status`, `delivered_at` enforced via `chk_daily_digest_delivery_consistency`, `delivery_attempts`, `telegram_chat_id`, `telegram_message_id`, `last_delivery_error`). `v_daily_junior_it_digests` uses `security_invoker = true`, and `grafana_reader` holds read-only `SELECT` privileges on both the table and view.
- **Deterministic English renderer (`render_daily_junior_it_digest_template`)**: renders a concise plain-text English message for every case — empty cohorts (`0 junior IT listings`), cohorts with zero recognized technologies, small samples keeping exact `N/M` fractions (never percentages), `"majority"` claims strictly restricted to `mention_count * 2 > cohort_size` with `cohort_size >= 2`, frequency-only wording without mandatory-skill claims, and an explicit incomplete-coverage note listing `sources_covered/sources_enabled` and `incomplete_sources` whenever `coverage_status = 'incomplete'`.
- **Fact-drift & policy verifier (`verify_daily_junior_it_digest_text`)**: validates plain-text format (`20..1200` chars, no markdown code fences, no URLs), exact `report_date` (`YYYY-MM-DD`) and `junior IT` cohort size, exact top-5 `N/M` (or `N of M` / `N out of M`) pairings, all non-coverage fractions, absence of unlisted `tech_dictionary` entries (respecting `case_sensitive`, parent/substring masking of longer top-5 names such as `SQL` inside `PostgreSQL`, and `incomplete_sources`), strict sentence-level `"majority"` attribution, absence of mandatory-skill claims, and strict `coverage_status` consistency.
- **Atomic single-call claim & finalization APIs**: `prepare_daily_junior_it_digest()` claims `report_date` via `INSERT ... ON CONFLICT (report_date) DO NOTHING`, skips LLM calls on repeat runs (`already_persisted = TRUE`), unconfigured endpoints, or empty cohorts, and returns an OpenAI-compatible `llm_request_body` containing strictly the aggregated `cohort_summary` JSON. `finalize_daily_junior_it_digest()` accepts validated LLM prose (`generation_mode = 'llm'`) or reverts cleanly to `render_daily_junior_it_digest_template()` (`fact_drift: ...` or `llm_error: ...`), protecting already-finalized `'llm'` rows from overwrites. `mark_daily_digest_delivered()` and `mark_daily_digest_delivery_failed()` manage delivery state transitions.
- **CLI generator (`scripts/generate_daily_digest.py`)**: standard-library Python 3 CLI (`--date`, `--db-container`, `--json`) executing at most **1** HTTP `POST {DIGEST_LLM_BASE_URL}/chat/completions` request with zero retries, omitting `Authorization` when `DIGEST_LLM_API_KEY` is empty (supporting keyless local Ollama / llama.cpp servers) and sending `Authorization: Bearer ...` when set:

```bash
# Hosted OpenAI-compatible endpoint
DIGEST_LLM_BASE_URL="https://api.openai.com/v1" \
DIGEST_LLM_MODEL="gpt-4o-mini" \
DIGEST_LLM_API_KEY="sk-..." \
DIGEST_LLM_TIMEOUT_SECONDS="30" \
python3 scripts/generate_daily_digest.py --date 2026-11-29 --json

# Keyless local Ollama / llama.cpp OpenAI-compatible server
DIGEST_LLM_BASE_URL="http://127.0.0.1:11434/v1" \
DIGEST_LLM_MODEL="qwen2.5:7b" \
DIGEST_LLM_API_KEY="" \
python3 scripts/generate_daily_digest.py --date 2026-11-29
```

### Work mode and geography

`work_mode` (`Remote`, `Hybrid`, `Onsite`, `Not specified`) uses the native source field first (e.g. Lever `workplaceType`, remote feeds), then location/title (`remote`, `hybrid`, `Homeoffice`, `télétravail`, `on-site`, `vor Ort`, …). `country_or_area` strips every work-mode or office token from the location (`Remote job`, `Homeoffice`, `France (Remote)`, `Anywhere in France`, `London or remote within the UK`, `Munich Office`, `Oxford HQ`, `Europe Timezone`), normalizes aliases (`UK`, `USA`, `UAE`, `KSA`, …) and unambiguous US state codes (`New York, NY`, `Seattle, WA` → `United States`; codes that clash with ISO countries or Italian provinces, such as `IL`, `CO`, `MI`, `PA`, are left unchanged). Multiple locations (`;`) are exploded per token in `v_job_locations`.

### Company names

`normalize_company_name()` strips the business-registry prefixes some sources put in front of the name (e.g. `200510503Z Thermo Fisher Scientific Pte. Ltd.` → `Thermo Fisher Scientific Pte. Ltd.`: 8–9 digits, a letter and a space, the Singapore UEN format). Names that start with digits but are not prefixes (`12Build`, `1&1 Versatel`, `100X Ventures`) are untouched. Applied by the Compute-on-Write trigger on every write (direct writes included) and to stored rows by `refresh_job_listings_derived()`.

### Salaries (`derive_job_salary`)

Each listing keeps the amounts **in the declared currency and period** (`salary_min`, `salary_max`, `salary_currency`, `salary_period`) and their normalization to **EUR/year** (`salary_min_eur_year`, `salary_max_eur_year`), with the provenance in `salary_source`.

```mermaid
flowchart TD
    A["listing"] --> B{"structured amounts?<br/>Jobicy · Himalayas · Lever"}
    B -- "yes" --> N["api_native"]
    B -- "no" --> C{"explicit amount in text?<br/>ranges with symbol or code,<br/>single amount after 'Salary', 'Gehalt', 'RAL'…"}
    C -- "funding · revenue · bonus · equity<br/>401k · budget · reimbursement" --> X["discarded"]
    C -- "yes" --> T["text_regex"]
    C -- "no" --> Z["Not disclosed"]
    N & T --> P["period: hour ×2080 · day ×260<br/>week ×52 · month ×12 · year"]
    P --> F["× currency_rates → EUR/year"]
    F --> K{"5,000 ≤ value ≤ 1,000,000?"}
    K -- "yes" --> OK[("salary_*_eur_year")]
    K -- "no" --> X
```

1. **`api_native`**: structured source fields, kept raw in `salary_raw_*`. Jobicy `salaryMin`/`salaryMax`/`salaryCurrency`/`salaryPeriod`, Himalayas `minSalary`/`maxSalary`/`currency`/`salaryPeriod`, Lever `salaryRange{min,max,currency,interval}`. Non-numeric amounts (`""`, text) are ignored instead of failing the batch; a delivery without amounts does not erase the stored ones; swapped min/max are reordered.
2. **`text_regex`**: explicit amounts in the cleaned description, in order: ranges with a symbol (`$85,200 - $144,000 USD`, `£50k–£70k`, `CA$120,000`, `$70-80k`), ranges with a trailing currency (`60.000 - 80.000 EUR`, `35 000 - 45 000 kr`), single amounts after a context word (`Salary`, `Gehalt`, `lön`, `salaire`, `stipendio`, `RAL`, …) that are not the start of a range. An occurrence is dropped when the sentence qualifies it as **not pay**: funding (`raised`, `Series B`, `$50M`), revenue and valuations, budgets, bonuses (including *signing bonus*), equity/stock/RSUs, reimbursements, *referral*, `401(k)`. Thousands separators `,` `.` `'` and spaces (including U+202F), Unicode dashes; ranges with a max/min ratio above 15 are discarded.
3. **Period**: from the phrase after the amount (`per hour`, `/hr`, `pro Monat`, `par an`, `per månad`, `p.a.`, …, ignoring working hours such as *based on 40 hours per week*) or from a preceding qualifier (`monthly gross salary`, `Jahresgehalt`, `RAL`); otherwise from the magnitude (≥ 12,000 yearly, ≥ 1,000 monthly, < 300 hourly).
4. **Normalization**: annual factors `hour × 2080`, `day × 260`, `week × 52`, `month × 12`; conversion with the static, versioned **`currency_rates`** table (13 currencies, `as_of` 2026-11-29, **indicative** rates). After editing a rate: `SELECT refresh_job_listings_derived();`. Values outside 5,000–1,000,000 EUR/year are discarded (`chk_job_listings_salary`).

### Technologies

- **Configurable dictionary (`tech_dictionary`)**: 197 technologies (languages, web/mobile frameworks, data, cloud/DevOps, observability, testing, productivity and design tools, enterprise/sales platforms, AI/ML, APIs, security, CAD/automation) chosen by counting mentions in the real corpus, each with a positive and a negative phrase in the tests. Bounded regexes, `case_sensitive` and `strip_regex` flags for false friends. Calibrated on real data: `Go` ignores verbal uses (*Go beyond*, *Go ahead*, *go-to*, *Go/No-Go*, *Go-Live*, *Vinted Go*); `React`, `Spark` and `Ruby on Rails` are case-sensitive (*react to*, *spark creativity*, *payment rails* excluded); `Helm` excludes *at the helm*; `GCP` excludes *ICH-GCP*; `AI / LLM` excludes the *LLB, LLM* law degree; `Snowflake`, `Salesforce`, `Shopify` and `Stripe` exclude customer lists (*Customers, including … Salesforce, rely on …*); `SAP` excludes SAP as an investor; `Excel` excludes *excel at/in*; `REST APIs` excludes *rest of*/*rest assured*; `RAG` excludes *RAG status*; `Tableau` excludes *tableaux de bord*; `Workday` excludes *workday schedule*; common words (`Slack`, `Notion`, `Zoom`, `Cursor`, `Jest`, `Vite`, `Cypress`, `Elixir`) are case-sensitive; `R` is recognized only in explicit contexts (`RStudio`, `R programming`, `R and Python`).
- **At most one match per technology per listing**: primary key `(source, source_id, tech_name)` on `job_technologies`.
- **Discovering technologies missing from the dictionary**: `extract_skill_terms()` extracts, on write (`skill_terms`), the capitalized terms listed after skill phrases (`experience with`, `knowledge of`, `proficient in`, `tech stack`, `tools such as`, `Kenntnisse in`, `Erfahrung mit`, `maîtrise de`, …), dropping generic words, languages, regions and degrees. The **`v_tech_candidates`** view lists those found in at least 3 active listings and **not** matched by any dictionary regex (e.g. *Jupyter*, *Gradle*, *KServe*, *InfiniBand*, *LDAP*).

```mermaid
flowchart LR
    D["description:<br/>'experience with Kubernetes,<br/>Jupyter and Gradle'"] --> E["extract_skill_terms()"]
    E --> S["skill_terms<br/>{Kubernetes, Jupyter, Gradle}"]
    S --> V{"matched by<br/>tech_dictionary?"}
    V -- "Kubernetes: yes" --> K["already counted"]
    V -- "Jupyter, Gradle: no<br/>(≥ 3 listings)" --> C["v_tech_candidates<br/>→ dashboard panel"]
    C -- "INSERT INTO tech_dictionary" --> R["trg_tech_dictionary_resync<br/>re-tags the corpus (~30 s)"]
```

Promoting a candidate takes one row:

```sql
INSERT INTO tech_dictionary (tech_name, category, match_regex)
VALUES ('Jupyter', 'Data & DB', '(^|[^[:alnum:]_])jupyter([^[:alnum:]_]|$)');
```

---

## Grafana dashboard

The **Job Market Analytics** dashboard (`uid: job-market-analytics`) is provisioned automatically at `http://localhost:3000`.

**Filters**:

- **`Search`**: free text on title, company and description (`search_tsv @@ websearch_to_tsquery('simple', …)` on the GIN index; supports `"exact phrase"`, `OR`, `-exclude`; an empty or term-less input, e.g. only spaces or punctuation, does not filter).
- **`Source`**, **`Company`**, **`Seniority`**, **`Seniority Source`** (`api_native` / `title_rule` / `years_regex` / `unclassified`), **`Work Mode`** (`Remote` / `Hybrid` / `Onsite` / `Not specified`), **`Role Domain`** (`IT` / `Non-IT`), **`Salary Band`** (`Not disclosed`, `< 30k`, `30k-50k`, `50k-80k`, `80k-120k`, `120k+` on the EUR/year midpoint), **`Status`** (active / all / removed only) and the time range.

Matching daily digest parity in Grafana: selecting **`Seniority = Junior / Entry`**, **`Role Domain = IT`**, **`Status = All (active + removed)`**, and a single `Europe/Rome` calendar day produces the exact cohort size (Panel 1 / Panel 3) and top-20 technology mention counts (Panel 12 / Panel 13) returned by `get_daily_junior_it_cohort_summary()` and `get_daily_junior_it_tech_counts()`. The browsable listings table (Panel 14) also exposes the `Role Domain` column.

**Layout**:

```text
┌──────────────────────────────────────────────────────────────────────────────┐
│ Scope & Methodology                                                          │
├──────────────┬──────────────┬──────────────────┬─────────────────────────────┤
│ Unique       │ New today    │ Junior / Entry   │ Removed listings detected   │  KPIs
├──────────────┴───────┬──────┴──────────────────┴┬────────────────────────────┤
│ Listings by source   │ Listings by seniority    │ Daily new listings         │
├──────────────────────┴──────┬───────────────────┴────────────────────────────┤
│ Seniority source (cascade)  │ Work mode                                      │
├─────────────────────────────┼────────────────────────────────────────────────┤
│ Closed / removed over time  │ Original publication vs first ingestion        │
├──────────────┬──────────────┴───┬────────────────────────────────────────────┤
│ Salary       │ Median salary    │ Declared salary source                     │  Salaries
│ coverage (%) │ (EUR/year)       │                                            │
├──────────────┴──────────┬───────┴────────────────────────────────────────────┤
│ Median by seniority     │ Median by country / area                           │
├─────────────────────────┼────────────────────────────────────────────────────┤
│ Median by technology    │ Candidate technologies (not yet in the dictionary) │
├─────────────────────────┼────────────────────────────────────────────────────┤
│ Most frequent titles    │ Most frequent junior titles                        │
│ Top companies           │ Geographic distribution                            │
│ Top technologies        │ Top technologies in junior listings                │
├─────────────────────────┴────────────────────────────────────────────────────┤
│ Ingested listings: attribution, seniority, work mode, technologies,          │
│ salary (EUR/year + original), original link                                  │
├──────────────────────────────────────────────────────────────────────────────┤
│ Source Health & Observability                                                │
└──────────────────────────────────────────────────────────────────────────────┘
```

Salary medians are computed only for groups with at least 5 listings, and the sample size is shown in the label (e.g. `Senior (n=157)`). The candidate-technologies panel is intentionally unfiltered: it is a dictionary maintenance tool.

---

## A look at the data

A snapshot of the local corpus on **2026-11-29** (1,523 active listings; numbers change with every ingestion cycle). These charts are rendered from the same views the dashboard uses.

```mermaid
pie showData
    title Active listings by source
    "Arbeitnow" : 543
    "Greenhouse (GitLab, Adyen)" : 476
    "Jobicy" : 220
    "Himalayas" : 120
    "Lever (Spotify)" : 98
    "JobStream" : 66
```

```mermaid
xychart-beta
    title "Active listings by seniority"
    x-axis ["Senior", "Mgr/Dir/Exec", "Not specified", "Mid", "Staff/Lead", "Junior"]
    y-axis "Listings" 0 --> 550
    bar [496, 416, 288, 133, 127, 63]
```

```mermaid
pie showData
    title How seniority was decided
    "title_rule" : 862
    "unclassified" : 288
    "api_native" : 217
    "years_regex" : 156
```

```mermaid
xychart-beta
    title "Most mentioned technologies (listings)"
    x-axis ["Python", "AI/LLM", "Kubernetes", "Linux", "SQL", "Salesforce", "CI/CD", "Go", "AWS", "Git"]
    y-axis "Listings" 0 --> 300
    bar [277, 205, 176, 152, 151, 139, 122, 105, 91, 85]
```

```mermaid
xychart-beta
    title "Median salary by seniority (EUR/year, n ≥ 5)"
    x-axis ["Staff/Lead (46)", "Mgr/Dir/Exec (143)", "Senior (157)", "Not specified (80)", "Mid (63)", "Junior (11)"]
    y-axis "EUR/year" 0 --> 200000
    bar [187272, 149866, 134160, 100000, 65291, 37200]
```

```mermaid
xychart-beta
    title "Salary coverage by source (%)"
    x-axis ["Himalayas", "Jobicy", "Greenhouse", "Lever", "Arbeitnow", "JobStream"]
    y-axis "% of active listings" 0 --> 100
    bar [60, 58, 46, 31, 10, 0]
```

```mermaid
pie showData
    title Work mode
    "Not specified" : 849
    "Remote" : 598
    "Hybrid" : 60
    "Onsite" : 16
```

What the snapshot shows: about one listing in three declares a salary (500 out of 1,523), mostly through structured fields (Jobicy, Himalayas) or US pay-transparency ranges (Greenhouse, Lever); junior offers are rare (63, about 4%) and pay roughly a quarter of staff-level roles; Python, AI/LLM and Kubernetes lead the technology ranking. `Not specified` work mode mostly means corporate boards that do not label on-site roles explicitly.

---

## Security

```mermaid
flowchart LR
    subgraph C["Containers"]
        C1["digest-pinned images"] --- C2["no-new-privileges<br/>memory + PID limits"] --- C3["ports on 127.0.0.1<br/>rotated logs"]
    end
    subgraph D["Database"]
        D1["grafana_reader: SELECT only"] --- D2["read-only transactions<br/>statement_timeout 10 s"] --- D3["SECURITY INVOKER<br/>locked search_path"]
    end
    subgraph G["Dashboard"]
        G1["${var:sqlstring} escaping"] --- G2["websearch_to_tsquery<br/>never raw SQL"]
    end
    subgraph R["Repository"]
        R1[".env ignored"] --- R2["no ingested data"] --- R3["soft deletes only"]
    end
```

- **Containers**: images pinned by digest, `no-new-privileges`, `pids_limit`, memory limits, rotated logs, ports exposed on `127.0.0.1` only, no secrets in the repository (`.env` ignored; Telegram bot token kept solely in n8n Credentials `"Telegram Digest Bot"`).
- **Database**: Grafana uses the `grafana_reader` role with `SELECT` only, `default_transaction_read_only = on`, `statement_timeout = 10s` and `idle_in_transaction_session_timeout = 30s`. All functions are `SECURITY INVOKER` with a locked `search_path`; all views are `security_invoker = true`.
- **Dashboard & Telegram workflows**: every dashboard variable is interpolated with `${var:sqlstring}` (Grafana's SQL escaping); free-text search goes through `websearch_to_tsquery`, which never interprets the input as SQL or as arbitrary `tsquery` syntax. `DailyTgDig00001` sends strictly aggregated counts (`cohort_summary`) to the LLM; `DailyJrCards001` sends only bounded public job-description excerpts (`description_excerpt` ≤2,200 chars, batched 3 per call, never personal/CV data) and always keeps Postgres-authoritative metadata and URLs separate from LLM extraction. Both Telegram workflows escape `&`, `<`, `>`, `"` for `parse_mode = HTML`.
- **Data**: ingested production `job_listings` rows are never deleted (soft removal with `removed_at`); SQL unit seams run inside transactions closed with `ROLLBACK`, while cross-process Python CLI / n8n E2E tests (`verify_daily_digest.sh`, `verify_telegram_digest.sh`, `verify_junior_it_cards.sh`, plus live n8n sync runs) isolate synthetic `tdd_*` / `2024-08-*` / `2099-*` fixtures and remove only those synthetic fixtures on `EXIT`. No ingested data is versioned in Git.

### Attribution and terms of use

Every row of the listings table carries `source_attribution` (from `ingestion_sources.attribution_text`) and the direct link to the original posting; the methodology panel credits every source. Sources are queried through documented public APIs/feeds, with an identifying `User-Agent`, conditional requests and conservative frequencies; `HEAD` checks are capped at 15 per hour. Data is used for academic/demonstration purposes only, not commercially.

---

## Verification

The scripts in `tests/` run against the started stack (`jobs-db`, `n8n`, `grafana`). SQL unit seams run synthetic fixtures in transactions closed with `ROLLBACK` and real-corpus audits in `READ ONLY` transactions, while cross-process Python CLI / n8n E2E suites (`verify_daily_digest.sh`, `verify_telegram_digest.sh`, `verify_junior_it_cards.sh`, plus live n8n sync runs) isolate synthetic `tdd_*` / `2024-08-*` / `2099-*` fixtures and remove only those synthetic fixtures on `EXIT`.

```mermaid
flowchart LR
    S0["0 · apply 02-schema.sql<br/>(idempotent)"] --> S1["1 · SQL seams<br/>fixtures in BEGIN … ROLLBACK"]
    S1 --> S2["2 · workflow contracts<br/>JSON checks, live published state"]
    S2 --> S3["3 · live runs<br/>n8n executed twice: 304 + idempotency"]
    S3 --> S4["4 · real-corpus audit<br/>BEGIN READ ONLY"]
    S4 --> S5["5 · dashboard<br/>every query as grafana_reader<br/>× filter combinations"]
```

```bash
bash tests/verify_prefactor.sh        # runtime hardening, canonical schema, grafana_reader
bash tests/verify_jobstream.sh        # JobStream incremental pipeline and removals
bash tests/verify_public_feeds.sh     # public feeds, 304, expiry sweep, HEAD checks, attribution
bash tests/verify_corporate_ats.sh    # registry-driven ATS snapshots and reconciliation
bash tests/verify_calibration.sh      # seniority cascade, geography, technologies, dashboard filters
bash tests/verify_salary_tech.sh      # salaries, company names, extended dictionary and discovery, salary dashboard
bash tests/verify_junior_it_cohort.sh # role_domain IT/Non-IT classification, daily coverage, Europe/Rome counts, Grafana parity
bash tests/verify_daily_digest.sh    # daily digest store, template/verifier, single-call LLM, privacy & fallback
bash tests/verify_telegram_digest.sh # compose/env/workflow contracts, live n8n 3-run Telegram delivery guard & E2E
bash tests/verify_junior_it_cards.sh # DailyJrCards001 contracts, SQL batching/chart/chunking seams & E2E
```

| Suite | What it proves |
|---|---|
| `verify_prefactor.sh` | Container hardening and health, n8n pruning and telemetry off, `SECURITY INVOKER` and `security_invoker` views, `grafana_reader` read-only enforcement, constraints, Compute-on-Write and zero-churn upserts, every dashboard query under `grafana_reader`. |
| `verify_jobstream.sh` | Timestamp parsing, batch removals and monotonic checkpoint; workflow contract; two consecutive live runs. |
| `verify_public_feeds.sh` | Source registry, 304 tracking, expiry sweep, bounded `HEAD` checks, attribution and clickable links; two live runs with growing 304 hits. |
| `verify_corporate_ats.sh` | ATS snapshot normalization, idempotent upsert, board-scoped soft removal; live runs answering 304 on every board. |
| `verify_calibration.sh` | Seniority cascade on multilingual cases, false friends, `0–1`/`2–4`/`5+` years, minimum age, contract lengths and company history; work mode/geography split and technology boundaries; a **read-only audit of the real corpus** (Compute-on-Write values match the current classifier, **zero non-junior roles in `Junior / Entry`**, juniors from at least 3 sources, no work-mode tokens in geography, no duplicate technology matches); the dashboard with 9 filter combinations, including injection-shaped input, and GIN index usage. |
| `verify_salary_tech.sh` | `derive_job_salary` on native fields, multi-currency text ranges, periods and false friends (with fixed test rates); ingestion through `upsert_job_listings_batch` and `ingest_ats_board_snapshot` (native Jobicy/Himalayas/Lever salaries, registry prefixes, malformed amounts, no rewrite of unchanged rows); a positive and a negative phrase for every new dictionary entry, the candidates view and candidate promotion; a read-only audit of the real corpus (EUR values consistent with `currency_rates`, plausible medians, no registry prefixes, fast candidates never already in the dictionary); the salary panels as `grafana_reader` across 6 `Salary Band` combinations. |
| `verify_junior_it_cohort.sh` | `role_domain` (`IT` vs `Non-IT`) classification including department fallback and non-IT roles mentioning software products; `ingestion_source_daily_status` and `get_daily_source_coverage` (`complete` vs `incomplete` and historical fallback); `Europe/Rome` half-open day boundaries and DST transitions; repeated technology mentions deduplicated per listing and zero-tech junior IT rows kept in cohort denominator; empty-day zero counts; read-only live corpus audit; exact numerical parity between Grafana Panels 1, 3, 12, 13 (`grafana_reader`) and `get_daily_junior_it_cohort_summary` / `get_daily_junior_it_tech_counts`. |
| `verify_daily_digest.sh` | `daily_junior_it_digests` constraints and `v_daily_junior_it_digests` (`security_invoker`, `grafana_reader` `SELECT` only); `SECURITY INVOKER` + locked `search_path` on all digest functions; deterministic template rendering and `verify_daily_junior_it_digest_text` guards (parent-substring masking, lowercase prose, majority boundaries, mandatory-skill rejection, coverage warning); end-to-end `scripts/generate_daily_digest.py` runs against an ephemeral local mock OpenAI HTTP server verifying aggregated-metrics-only payload privacy, single-call idempotency, keyless vs Bearer auth, small samples, empty days, incomplete coverage, all 5 unavailability modes, all 5 fact-drift modes, delivery transitions, and zero leaked fixtures. |
| `verify_telegram_digest.sh` | Static contract validation for `compose.yaml` (`N8N_BLOCK_ENV_ACCESS_IN_NODE=false`, `DIGEST_LLM_*`, `TELEGRAM_CHAT_ID`, `host.docker.internal:host-gateway`, retained hardening & pruning env), `.env.example`, and `n8n/workflows/daily-telegram-digest.json` (12 native nodes, `00:15 Europe/Rome` schedule, no `Code` node, no hardcoded secrets); live n8n SQLite published/active check on `DailyTgDig00001`; SQL delivery-guard state transitions in `ROLLBACK`; full 3-run `n8n execute` E2E test against an ephemeral mock OpenAI + Telegram server inside `n8n` (`tg_502` → `failed` → `tg_ok` retry without a duplicate LLM call → `delivered` skip on rerun) with zero leaked DB or n8n SQLite rows. |
| `verify_junior_it_cards.sh` | Static contract validation for `n8n/workflows/daily-junior-it-cards.json` (14 native nodes, `00:20 Europe/Rome` schedule, no `Code` node, no hardcoded secrets); live n8n SQLite published/active check on both `DailyJrCards001` and `DailyTgDig00001`; SQL unit seams in `ROLLBACK` for `escape_telegram_html`, `prepare_daily_junior_it_brief_chart`, `get_daily_junior_it_card_batches` (ordering, `max_cards`, batch splitting), `format_daily_junior_it_card_batch_messages` (HTML escaping, LLM/fallback handling, ≤3,800-char chunking), `record_daily_junior_it_cards_outcome`, and `v_daily_junior_it_card_runs` privileges; full mock `n8n execute` E2E test (`2099-01-16` fixture with QuickChart PNG `sendPhoto`, 3 LLM batches for 7 cards, idempotent rerun skip) with zero leaked rows. |

---

## Getting started

### Existing environment (reusing `jobs_data`, `n8n_data`, `grafana_data`)

1. Make sure `.env` exists (copy `.env.example` and set `POSTGRES_PASSWORD`). Optionally set `DIGEST_LLM_BASE_URL`, `DIGEST_LLM_MODEL`, `DIGEST_LLM_API_KEY` (leave blank for local Ollama `http://host.docker.internal:11434/v1` or llama.cpp `http://host.docker.internal:8080/v1`, or leave all `DIGEST_LLM_*` blank for deterministic template fallback), and `TELEGRAM_CHAT_ID`.
2. Start or update the stack without recreating the volumes:

```bash
docker compose up -d
docker compose ps
```

3. Apply schema changes idempotently to the running database (also recomputes derived values that change):

```bash
docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs < postgres/init/02-schema.sql
```

4. In the n8n UI (`http://localhost:5678`), create a **Telegram API** credential named `Telegram Digest Bot` storing your BotFather token (never put the bot token in `.env` or Git!), and ensure both Telegram workflows (`Daily Junior IT Telegram Digest` and `Daily Junior IT Brief & Cards`) reference it. Import and publish `n8n/workflows/daily-telegram-digest.json` and `n8n/workflows/daily-junior-it-cards.json` if not yet imported.

### Fresh install on a new host

1. Create the external network and volumes:

```bash
docker network create jobs-net
docker volume create jobs_data
docker volume create n8n_data
docker volume create grafana_data
```

2. Configure `.env` from `.env.example`:

```bash
cp .env.example .env
# Set POSTGRES_PASSWORD and GRAFANA_READER_PASSWORD in .env
# Optionally set DIGEST_LLM_BASE_URL, DIGEST_LLM_MODEL, DIGEST_LLM_API_KEY, and TELEGRAM_CHAT_ID
```

3. For automatic provisioning of the Grafana datasource on a new volume, copy the template and mount it in `compose.yaml` (first start only, or with a matching `GRAFANA_READER_PASSWORD`):

```bash
cp grafana/provisioning/datasources/postgres.yaml.example grafana/provisioning/datasources/postgres.yaml
```

4. Start the stack, then import and publish the five active n8n workflows (`corporate-ats-snapshots.json`, `jobstream-incremental.json`, `public-job-feeds.json`, `daily-telegram-digest.json`, `daily-junior-it-cards.json` in `n8n/workflows/`), configuring the `Postgres account` and `Telegram Digest Bot` (shared by both Telegram workflows) credentials in the n8n UI (`http://localhost:5678`). Never store the Telegram bot token in `.env` or Git, and do not publish the legacy `job-market-ingestion.json` workflow.

---

## Known limitations

- **A sample, not the market**: 3 tech companies via ATS, a Swedish government feed filtered to English and 3 remote/EU boards; company, geographic and technology distributions reflect these sources. Jobicy and Himalayas expose only the first pages of their feeds.
- **Seniority**: the cascade is deterministic but heuristic. About 19% of listings stay `Not specified` (generic titles such as *Account Executive* or *Backend Engineer* without explicit years); phrases such as *"5+ years in B2B sales"* without the word *experience* are not extracted, to avoid confusing requirements with company history. The `0–1` years → Junior threshold also labels roles such as *SDR* with *1–3 years* as entry-level. Native Director/Manager levels are ignored.
- **Geography**: `country_or_area` normalizes aliases, US codes and work-mode tokens but does not map cities to countries (`London`, `Amsterdam` stay cities); US state codes that clash with country or province codes (`IL`, `CO`, `DE`, `IN`, `MI`, `PA`, …) stay unchanged even when they really mean a US state.
- **Technologies**: a 197-entry dictionary; ambiguous words are mitigated with `case_sensitive`/`strip_regex` calibrated on current data, but new phrasings may need new rules. Companies citing their own product (e.g. Salesforce, HubSpot or Anthropic listings mentioning `Salesforce`, `HubSpot`, `Claude`) count as mentions. `C` and the generic `AI` are not in the dictionary, to avoid false positives. Discovery only finds terms listed after skill phrases and includes noise (regulatory acronyms such as `GDPR`, `KYC`): read it as a suggestion. Every dictionary change re-runs matching on the whole corpus.
- **Salaries**: static, indicative exchange rates (not historical per publication date); text amounts without a currency, written in words or only as *OTE* are not extracted; listings with several ranges (e.g. per location) use the first valid one; JobStream publishes no amounts. Medians reflect only listings that declare a salary, typically those under pay-transparency laws (e.g. US states), so they over-represent US pay.
- **Search**: `simple` configuration (no stemming, language-neutral): `engineer` does not match `engineering`.
- **Closures**: Jobicy and Arbeitnow do not report closures; `HEAD` checks (15 per hour, every 24 h) detect them with a delay.
- **Grafana datasource on an existing volume**: `postgres.yaml.example` is not mounted by default, so the password already stored in `grafana_data` is not overwritten.
