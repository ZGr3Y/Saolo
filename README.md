# Job Market Analytics

**From public job postings to an interactive view of the job market.**

This demonstrator collects listings from selected job boards, makes them comparable and visualizes them in Grafana. It helps explore roles, seniority, technologies, work modes and reported salaries.

```mermaid
flowchart LR
    A["🌐 Public job boards<br/>and company career pages"] --> B["📥 n8n<br/>collects listings"]
    B --> C[("🗃️ PostgreSQL<br/>cleans, enriches and stores")]
    C --> D["📊 Grafana<br/>explores and filters"]
```

## What can you explore?

| Question | Dashboard view |
|---|---|
| What roles are available? | Listings, companies and sources |
| Which jobs are suitable for junior candidates? | Seniority and experience filters |
| Which technologies are mentioned? | Technology rankings and search |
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
    A & B & C --> N["n8n · scheduled ingestion"]
    N --> P[("PostgreSQL · unified data and enrichment")]
    P --> G["Grafana · interactive dashboard"]
```

| Component | Role |
|---|---|
| **n8n** | Retrieves listings from public APIs and feeds. |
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

Set `POSTGRES_PASSWORD` and `GRAFANA_READER_PASSWORD` in `.env`, then start the services:

```bash
docker compose up -d
docker compose ps
```

Configure the PostgreSQL credential in n8n at [localhost:5678](http://localhost:5678), then import and publish the three active workflows in [`n8n/workflows/`](n8n/workflows/): `corporate-ats-snapshots.json`, `jobstream-incremental.json` and `public-job-feeds.json`. Configure the Grafana PostgreSQL datasource to explore the dashboard at [localhost:3000](http://localhost:3000). See the [technical reference](TECHNICAL.md#getting-started) for setup details and existing installations.

## Reading the results

The dashboard describes **only the collected sources**, not the entire job market. Classifications and technology matches use rules and can be imperfect. Salary comparisons cover only postings that disclose usable amounts and use indicative exchange rates. Publication dates and the time a listing was first collected are different fields.

For the data model, workflows, verification scripts and detailed limitations, see the [technical reference](TECHNICAL.md).
