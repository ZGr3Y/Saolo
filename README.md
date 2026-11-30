# Job Market Analytics

**From public job postings to an interactive view of the job market.**

This demonstrator collects listings from selected job boards, makes them comparable and visualizes them in Grafana. It helps explore roles, seniority, technologies, work modes and reported salaries.

```mermaid
flowchart LR
    A["🌐 Public job boards<br/>and company career pages"] --> B["📥 n8n<br/>collects listings & sends digests"]
    B --> C[("🗃️ PostgreSQL<br/>cleans, enriches and stores")]
    C --> D["📊 Grafana<br/>explores and filters"]
    B --> E["📨 Telegram<br/>daily junior IT digest"]
```

## What can you explore?

| Question | Dashboard view |
|---|---|
| What roles are available? | Listings, companies and sources |
| Which jobs are suitable for junior candidates? | Seniority and experience filters |
| Which technologies are mentioned? | Technology rankings and search |
| What changed for junior IT roles yesterday? | Daily Telegram digest (plus Grafana parity) |
| Where and how can people work? | Geography and remote, hybrid or on-site work |
| What do jobs pay? | Reported salaries, normalized for comparison |

Listings link back to their original source. Closed listings are retained to support historical analysis.

## How it works

```mermaid
flowchart TB
    subgraph Sources
        A["Greenhouse · Lever"]
        B["JobStream"]
        C["Jobicy · Himalayas · Arbeitnow"]
    end
    A & B & C --> N["n8n · scheduled ingestion & daily digest"]
    N --> P[("PostgreSQL · unified data and enrichment")]
    P --> G["Grafana · interactive dashboard"]
    N --> T["Telegram · daily junior IT digest (00:15 Europe/Rome)"]
```

| Component | Role |
|---|---|
| **n8n** | Retrieves listings from public APIs and feeds, and sends the daily junior IT Telegram digest. |
| **PostgreSQL** | Stores listings and derives fields such as seniority, technologies and salary. |
| **Grafana** | Provides a filterable dashboard for exploring the data. |
| **Docker Compose** | Runs the three services together. |

## Getting started

You need Docker and Docker Compose. For a fresh installation:

```bash
docker network create jobs-net
docker volume create jobs_data
docker volume create n8n_data
docker volume create grafana_data
cp .env.example .env
```

Set `POSTGRES_PASSWORD` and `GRAFANA_READER_PASSWORD` in `.env` (and optionally `DIGEST_LLM_*` / `TELEGRAM_CHAT_ID` for the daily Telegram digest), then start the services:

```bash
docker compose up -d
docker compose ps
```

Configure the PostgreSQL credential (and optionally the `Telegram Digest Bot` credential — never put the bot token in `.env` or Git) in n8n at [localhost:5678](http://localhost:5678), then import and publish the four active workflows in [`n8n/workflows/`](n8n/workflows/): `corporate-ats-snapshots.json`, `jobstream-incremental.json`, `public-job-feeds.json` and `daily-telegram-digest.json`. Configure the Grafana PostgreSQL datasource to explore the dashboard at [localhost:3000](http://localhost:3000). See the [technical reference](TECHNICAL.md#getting-started) for setup details and existing installations.

## Reading the results

The dashboard describes **only the collected sources**, not the entire job market. Classifications and technology matches use rules and can be imperfect. Salary comparisons cover only postings that disclose usable amounts and use indicative exchange rates. Publication dates and the time a listing was first collected are different fields.

For the data model, workflows, verification scripts and detailed limitations, see the [technical reference](TECHNICAL.md).
