# Job Market Analytics

**From public job postings to an interactive view of the job market.**

![Stack](https://img.shields.io/badge/stack-n8n%20%7C%20PostgreSQL%2016%20%7C%20Grafana%2013-336791)
![Sources](https://img.shields.io/badge/sources-6%20(7%20boards)-2ea44f)
![Workflows](https://img.shields.io/badge/workflows-5%20active-0969da)
![Verification](https://img.shields.io/badge/verification-10%20suites-success)
![License](https://img.shields.io/badge/license-MIT-blue)

This demonstrator collects listings from selected public job boards, normalizes and enriches them inside **PostgreSQL 16**, visualizes them in **Grafana 13**, and delivers daily Junior IT summaries and structured job cards to **Telegram** via **n8n**.

```mermaid
flowchart LR
    A["Public job boards<br/>and company career pages"] --> B["n8n<br/>5 active workflows"]
    B --> C[("PostgreSQL 16<br/>cleans, enriches and stores")]
    C --> D["Grafana 13<br/>explores and filters"]
    B --> E["Telegram<br/>00:15 digest · 00:20 PNG chart & cards"]
```

## Dashboard preview

![Grafana Job Market Analytics overview](docs/images/grafana-overview.png)

![Grafana technology, salary and source health panels](docs/images/grafana-analytics.png)

## What can you explore?

| Question | View |
|---|---|
| What roles are available? | Listings, companies and sources in Grafana |
| Which jobs are suitable for junior candidates? | Seniority (`Junior / Entry`) and `Role Domain` (`IT` / `Non-IT`) filters |
| Which technologies are mentioned? | 197-entry technology rankings, discovery candidates and full-text search |
| What changed for junior IT roles yesterday? | Daily Telegram digest (`00:15 Europe/Rome`) + Grafana parity |
| What do yesterday's junior IT postings ask for? | Daily Telegram PNG chart (7d vs day) + structured job cards (`00:20 Europe/Rome`) |
| Where and how can people work? | Geography and remote, hybrid or on-site work mode |
| What do jobs pay? | Reported salaries normalized to EUR/year |

Listings link back to their original source. Closed listings are retained to support historical analysis.

## How it works

```mermaid
flowchart TB
    subgraph Sources
        A["Greenhouse · Lever"]
        B["JobStream"]
        C["Jobicy · Himalayas · Arbeitnow"]
    end
    A & B & C --> N["n8n · scheduled ingestion & daily Telegram reporting"]
    N --> P[("PostgreSQL 16 · unified schema & Compute-on-Write")]
    P --> G["Grafana 13 · interactive dashboard"]
    N --> Q["QuickChart PNG + optional OpenAI-compatible LLM"]
    Q --> T["Telegram · 00:15 digest & 00:20 Junior IT chart + cards"]
```

| Component | Role |
|---|---|
| **n8n** | Runs 3 isolated ingestion workflows (10/30/60 min) plus 2 daily Junior IT Telegram workflows (`00:15` digest and `00:20` PNG brief + structured job cards). |
| **PostgreSQL 16** | Stores listings and derives seniority, role domain, work mode, geography, technologies, salaries and full-text index via triggers. |
| **Grafana 13** | Provides a 27-panel filterable dashboard provisioned as code (`grafana_reader`, read-only). |
| **Docker Compose** | Runs the three hardened containers together on `jobs-net`. |

## Prerequisites

- **Docker** and **Docker Compose v2** on **`amd64`** or **`arm64`** (`n8n` and `grafana` images do not publish `linux/386` or `armv6` builds).
- Local loopback ports `127.0.0.1:5678` (n8n) and `127.0.0.1:3000` (Grafana).
- Optional for Telegram workflows: a Telegram BotFather token (stored in n8n Credentials as `Telegram Digest Bot`), `TELEGRAM_CHAT_ID`, QuickChart (`https://quickchart.io/chart`) for the `00:20` PNG chart, and an OpenAI-compatible endpoint (`DIGEST_LLM_*`, e.g. OpenRouter or local Ollama/llama.cpp; leave blank for deterministic Postgres-only fallbacks).

## Getting started

For a fresh installation:

```bash
docker network create jobs-net
docker volume create jobs_data
docker volume create n8n_data
docker volume create grafana_data
cp .env.example .env
```

Set `POSTGRES_PASSWORD` and `GRAFANA_READER_PASSWORD` in `.env` (and optionally `DIGEST_LLM_*` / `TELEGRAM_CHAT_ID` for the Telegram workflows), then start the services:

```bash
docker compose up -d
docker compose ps
```

In n8n at [localhost:5678](http://localhost:5678), configure the `Postgres account` credential (and optionally the `Telegram Digest Bot` credential — never put the bot token in `.env` or Git), then import and publish the **five** active workflows in [`n8n/workflows/`](n8n/workflows/) (do not publish the legacy `job-market-ingestion.json`):

1. `corporate-ats-snapshots.json`
2. `jobstream-incremental.json`
3. `public-job-feeds.json`
4. `daily-telegram-digest.json`
5. `daily-junior-it-cards.json`

Configure the Grafana PostgreSQL datasource (`grafana_reader`) to explore the dashboard at [localhost:3000](http://localhost:3000). To stop the stack while keeping volumes intact, run `docker compose down`. See the [technical reference](TECHNICAL.md#getting-started) for existing installations and datasource provisioning details.

## Verification

Run the end-to-end verification scripts against the running stack:

```bash
bash tests/verify_prefactor.sh
bash tests/verify_telegram_digest.sh
bash tests/verify_junior_it_cards.sh
```

See [`TECHNICAL.md#verification`](TECHNICAL.md#verification) for all 10 verification suites.

## Reading the results

The dashboard describes **only the collected sources**, not the entire job market. Classifications and technology matches use deterministic SQL rules and can be imperfect. Salary comparisons cover only postings that disclose usable amounts and use indicative exchange rates. Publication dates and the time a listing was first collected are different fields.

For the data model, workflows, verification suites and detailed limitations, see the [technical reference](TECHNICAL.md).

## License

Released under the [MIT License](LICENSE).
