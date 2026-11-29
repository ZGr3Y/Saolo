# Job Market Analytics Demo (n8n + PostgreSQL + Grafana)

Demo funzionante di acquisizione, normalizzazione, persistenza e visualizzazione degli annunci di lavoro con **n8n**, **PostgreSQL 16** e **Grafana**, orchestrata tramite **Docker Compose**.

> **Nota di perimetro**: questa è una demo dimostrativa, non il progetto TAP definitivo. Tutte le statistiche esposte si riferiscono **esclusivamente alle 6 fonti acquisite** (bacheche aziendali Greenhouse di GitLab e Adyen, bacheca Lever di Spotify, annunci in lingua inglese di JobStream e i feed pubblici Jobicy, Himalayas e Arbeitnow), non all'intero mercato del lavoro. Il campo `first_seen` indica la data/ora di **prima acquisizione** nel database locale; `published_at` è la data di pubblicazione dichiarata dalla fonte (quando disponibile).

---

## Architettura

```text
  Greenhouse (GitLab, Adyen) ─┐
  Lever (Spotify)            ─┴─▶ Corporate ATS Snapshots (30m) ─┐
  JobStream (Arbetsförmedlingen) ─▶ JobStream Incremental (10m) ─┼─▶ PostgreSQL 16 (jobs) ──▶ Grafana 13.3.2
  Jobicy, Himalayas, Arbeitnow ──▶ Public Job Feeds &           ─┘    │  Compute-on-Write        (grafana_reader,
                                   Closure Checks (60m)               │  trigger + viste         sola lettura)
                                                                      └─ ingestion_sources (registro, ETag, 304, errori)
```

### Fonti attive

| Fonte | `source` / `source_board` | Connettore | Intervallo | Strategia |
|---|---|---|---|---|
| Greenhouse — GitLab Careers | `greenhouse` / `gitlab` | `greenhouse` | 30 min | snapshot completo + riconciliazione rimozioni |
| Greenhouse — Adyen Careers | `greenhouse` / `adyen` | `greenhouse` | 30 min | snapshot completo + riconciliazione rimozioni |
| Lever — Spotify Careers | `lever` / `spotify` | `lever` | 30 min | snapshot completo + riconciliazione rimozioni |
| Arbetsförmedlingen JobStream | `jobstream` | `jobstream` | 10 min | stream incrementale `updated-after` (solo `en`) con eventi di rimozione |
| Jobicy Remote Jobs | `jobicy` | `jobicy` | 60 min | feed paginato + controlli `HEAD` di chiusura |
| Himalayas Remote Jobs | `himalayas` | `himalayas` | 60 min | feed paginato + `expires_at` (sweep scadenze) |
| Arbeitnow Job Board | `arbeitnow` | `arbeitnow` | 60 min | feed + controlli `HEAD` di chiusura |

Il registro `ingestion_sources` è la fonte di verità per endpoint, intervalli, attribuzione, ultimo `ETag`/`Last-Modified` e osservabilità (`total_runs`, `http_304_hits`, `consecutive_failures`, `last_error`), esposto in Grafana tramite `v_source_health`.

### Componenti e container

| Servizio | Immagine (fissata con digest) | Endpoint | Volume persistente |
|---|---|---|---|
| `jobs-db` | `postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a` (16.16) | `jobs-db:5432` (rete `jobs-net`) | `jobs_data` |
| `n8n` | `docker.n8n.io/n8nio/n8n@sha256:9a83f64039070a846723cdf7d95b85db9ad1e6fadb38cad1ca12eceb04e04f33` (2.49.8) | `http://localhost:5678` | `n8n_data` |
| `grafana` | `grafana/grafana:13.3.2-ubuntu@sha256:968928c8bc1fa005af703eb608676b5942241a7139848d981086ea83ed96e3c1` | `http://localhost:3000` | `grafana_data` |

Rete Docker condivisa: `jobs-net` (`external: true` in `compose.yaml`).

---

## Struttura del repository

- [`compose.yaml`](compose.yaml): orchestrazione riproducibile dei tre servizi con hardening, healthcheck, dipendenze e volumi/rete esterni preservati.
- [`.env.example`](.env.example): template delle variabili d'ambiente (senza password reali); `.env` è ignorato da [`.gitignore`](.gitignore).
- [`postgres/init/01-init.sh`](postgres/init/01-init.sh): creazione iniziale del ruolo read-only `grafana_reader` (eseguito solo su volume `jobs_data` vuoto).
- [`postgres/init/02-schema.sql`](postgres/init/02-schema.sql): schema canonico idempotente (`job_listings`, `ingestion_sources`, `tech_dictionary`, `job_technologies`), funzioni di normalizzazione e classificazione, trigger Compute-on-Write, interfacce batch JSONB e viste analitiche `security_invoker`.
- [`n8n/workflows/corporate-ats-snapshots.json`](n8n/workflows/corporate-ats-snapshots.json): `Corporate ATS Snapshots (30m)`.
- [`n8n/workflows/jobstream-incremental.json`](n8n/workflows/jobstream-incremental.json): `JobStream Incremental Ingestion (10m)`.
- [`n8n/workflows/public-job-feeds.json`](n8n/workflows/public-job-feeds.json): `Public Job Feeds & Closure Checks (60m)`.
- [`n8n/workflows/job-market-ingestion.json`](n8n/workflows/job-market-ingestion.json): workflow monolitico legacy, **ritirato** (`active: false`), conservato solo come riferimento storico.
- [`grafana/provisioning/dashboards/dashboards.yaml`](grafana/provisioning/dashboards/dashboards.yaml) e [`grafana/dashboards/job-market-analytics.json`](grafana/dashboards/job-market-analytics.json): dashboard provisionata (`uid: job-market-analytics`).
- [`grafana/provisioning/datasources/postgres.yaml.example`](grafana/provisioning/datasources/postgres.yaml.example): template di provisioning datasource per installazioni da zero.
- [`tests/`](tests/): script di verifica end-to-end sullo stack locale (vedi [Verifica](#verifica)).

I workflow sono versionabili senza credenziali/segreti.

---

## Workflow n8n (3 workflow modulari)

Tre workflow indipendenti, pubblicati e attivi (`Europe/Rome`), ciascuno con `Schedule Trigger` e `Manual Trigger`. Ogni fonte è isolata: un errore di rete, HTTP o SQL viene registrato con `record_ingestion_source_error()` senza bloccare le altre.

- **`Corporate ATS Snapshots (30m)`**: legge dinamicamente da `ingestion_sources` le bacheche abilitate con connettore `greenhouse` o `lever` (aggiungere una bacheca richiede solo una riga nel registro). Una richiesta per bacheca con intestazioni condizionali `If-None-Match` / `If-Modified-Since`. **HTTP 304** → `record_ingestion_source_304()` senza alcun upsert; **HTTP 200** → `ingest_ats_board_snapshot()` normalizza Greenhouse `{jobs:[...]}` o Lever `[...]`, esegue un unico upsert batch e `reconcile_board_snapshot()` marca come rimossi (mai cancellati) gli annunci assenti, limitatamente alla coppia `(source, source_board)`. Uno snapshot vuoto non rimuove nulla.
- **`JobStream Incremental Ingestion (10m)`**: checkpoint persistente in `ingestion_sources` con 5 minuti di sovrapposizione (`updated-after` in `Europe/Stockholm`), ramo attivi (`identified_language = 'en'`) aggregato in un upsert batch, ramo rimozioni applicato con `apply_job_removals_batch()` solo ai record già tracciati, avanzamento monotono con `advance_jobstream_checkpoint()`.
- **`Public Job Feeds & Closure Checks (60m)`**: Jobicy (fino a 2 pagine), Himalayas (fino a 3 pagine) e Arbeitnow con richieste condizionali e upsert batch per fonte; `sweep_expired_job_listings()` chiude gli annunci con `expires_at` passato; al massimo **15 richieste `HEAD`/ora** (`select_stale_paginated_urls`) verificano gli URL Jobicy/Arbeitnow non controllati da 24 h: `404`/`410` → rimosso, `200` → vivo, altri esiti ignorati.

Tutte le richieste usano `User-Agent: TAP-JobMarketAnalytics-Demo/1.0 (Academic/Non-Commercial)` e intervalli conservativi (10/30/60 minuti).

---

## Ottimizzazioni computazionali

- **HTTP 304 / richieste condizionali**: `ETag` e `Last-Modified` salvati per fonte; una risposta 304 non produce parsing né scritture (contatore `http_304_hits`).
- **Upsert JSONB batch**: `upsert_job_listings_batch()` riceve l'intero batch in un solo statement (`jsonb_to_recordset` + `INSERT ... ON CONFLICT`), deduplica le chiavi, preserva `first_seen`, scarta aggiornamenti fuori ordine (`source_updated_at`) e salta le righe invariate con una guardia `IS DISTINCT FROM` (zero churn MVCC).
- **Compute-on-Write**: il trigger `BEFORE INSERT OR UPDATE` calcola `work_mode`, `country_or_area`, seniority (`seniority`, `seniority_source`, `min_years_experience`) e il `tsvector` di ricerca **solo quando cambiano gli input** (titolo, azienda, località, descrizione, campi nativi). Le tecnologie sono materializzate in `job_technologies` da un trigger `AFTER` su titolo/descrizione. Le query della dashboard leggono valori già calcolati.
- **Ricerca full-text indicizzata**: `search_tsv` (titolo peso A, azienda B, descrizione pulita C) con indice `GIN` `idx_job_listings_search_tsv`.
- **Ricalibrazione senza churn**: `refresh_job_listings_derived()` riapplica le regole di classificazione alle righe esistenti scrivendo solo quelle i cui valori derivati cambiano (eseguita automaticamente da `02-schema.sql`).
- **Pruning delle esecuzioni n8n**: `EXECUTIONS_DATA_PRUNE=true`, max 24 h / 100 esecuzioni, nessun salvataggio delle esecuzioni riuscite (`EXECUTIONS_DATA_SAVE_ON_SUCCESS=none`), salvataggio completo degli errori.

---

## Normalizzazione, seniority e tecnologie (PostgreSQL)

### Pulizia testo

`clean_job_text()` decodifica le entità HTML (anche doppiamente codificate), rimuove i tag e normalizza gli spazi; tutte le regex lavorano sul testo pulito.

### Cascata di seniority deterministica (`classify_job_seniority`)

Nessun modello generativo: ogni classificazione è riproducibile e ne viene salvata l'origine in `seniority_source`.

1. **`api_native`**: campi strutturati della fonte. Jobicy `jobLevel` e Himalayas `seniority` mappano `Junior/Entry-level` → `Junior / Entry`, `Midweight/Mid-level` → `Mid / Intermediate`, `Senior` → `Senior`; JobStream `experience_required = false` → `Junior / Entry` (regola coperta dalle fixture: nel corpus attuale tutti gli annunci JobStream in inglese richiedono esperienza). Valori generici (`Any`) sono ignorati. I livelli nativi *Director/Manager/Exec* **non** sono considerati affidabili (l'audit sui dati reali ha mostrato Jobicy assegnare `Director` a ruoli individuali come *Account Executive* o *LLM Engineer*) e passano ai livelli successivi. Un segnale entry-level nativo contraddetto dal titolo (parole senior come `Senior`, `Staff`, `Principal`, `Director`, `VP`, `Chief`, `Head`, oppure un ruolo `Manager` senza sostantivo entry-level, es. *Project Manager* etichettato *Entry-level*) non produce mai `Junior / Entry` e passa alle regole sul titolo.
2. **`title_rule`**: regole multilingua sul titolo. Indicatori entry-level forti (`Intern`, `Internship`, `Working Student`, `Werkstudent`, `Praktikum`/`Pflichtpraktikum`/`Praktikant`, `Apprentice`, `Ausbildung`, `Azubi`, `Stagiaire`, `Stage`, `Stagista`, `Tirocinio`, `Alternance`, `Trainee`) prevalgono su parole di ruolo come *Manager* (es. *Werkstudent:in Booking Manager:in*); indicatori deboli (`Junior`, `Graduate`, `New Grad`, `Entry-level`, `Early Career`, `Student`) sono annullati anche da `Lead`. I falsi amici vengono neutralizzati prima del confronto: `Associate Director` (resta Director), `Associate Counsel`, `Executive Assistant`, `Mid-Market`, `Postgraduate`, `Early-Stage`, `Stage Manager` e lo staff dei programmi entry-level (`Internship Program Manager`, `Early Career Recruiter`, `Student Success Manager`). Seguono `Manager / Director / Exec`, `Staff / Principal / Lead`, `Senior`, `Mid / Intermediate` (`Intermediate`, `Mid-level`, `Medior`).
3. **`years_regex`**: anni minimi di esperienza richiesti nella descrizione (`extract_min_years_experience`): `0–1` → `Junior / Entry`, `2–4` → `Mid / Intermediate`, `5+` → `Senior`. Riconosce frasi in inglese, tedesco, francese, svedese e italiano (`5+ years of experience`, `Experience: 3+ years`, `10 years’ … experience`, `2 Jahre Berufserfahrung`, `1 à 2 ans d'expérience`, `3 års erfarenhet`). Ignora storia aziendale (`founded over 25 years ago`, `we have 20 years of experience`, `with over 15 years…`), età minima (`18+ years old`, `18 years of age`, `18 years or older`) e durate contrattuali (`2-year contract`, `3 year fixed-term`). Se l'annuncio indica più requisiti (es. *5+ anni in totale, 1+ anno con Kubernetes*), vale il **più alto** dei minimi dichiarati.
4. **`unclassified`** → `Non specificato`.

### Modalità di lavoro e geografia

`work_mode` (`Remote`, `Hybrid`, `Onsite`, `Non specificato`) usa prima il campo nativo della fonte (es. Lever `workplaceType`, feed remoti), poi località/titolo (`remote`, `hybrid`, `Homeoffice`, `télétravail`, `on-site`, `vor Ort`, …). `country_or_area` rimuove dalla località ogni token di modalità o di sede (`Remote job`, `Homeoffice`, `France (Remote)`, `Anywhere in France`, `London or remote within the UK`, `Munich Office`, `Oxford HQ`, `Europe Timezone`), normalizza alias (`UK`, `USA`, `UAE`, `KSA`, …) e codici di stato USA non ambigui (`New York, NY`, `Seattle, WA` → `United States`; codici che coincidono con paesi ISO o province italiane come `IL`, `CO`, `MI`, `PA` restano invariati). Le località multiple (`;`) sono esplose per token in `v_job_locations`.

### Tecnologie

- **Dizionario configurabile (`tech_dictionary`)**: 53 tecnologie con regex delimitate, flag `case_sensitive` e `strip_regex` per i falsi amici. Calibrazione sui dati reali: `Go` ignora gli usi verbali (*Go beyond*, *Go ahead*, *go-to*, *Go/No-Go*), `React`, `Spark` e `Ruby on Rails` sono sensibili alle maiuscole (*react to*, *spark creativity*, *payment rails* esclusi), `Helm` esclude *at the helm*, `GCP` esclude *ICH-GCP* (Good Clinical Practice), `AI / LLM` esclude il titolo giuridico *LLB, LLM*, `Snowflake`/`Salesforce` escludono gli elenchi di clienti (*Customers, including … Salesforce, rely on …*), `Go` esclude *Go-Live* e *Vinted Go*, `SAP` esclude SAP come investitore.
- **Al massimo 1 match per tecnologia per annuncio**: chiave primaria `(source, source_id, tech_name)` su `job_technologies`.

---

## Sicurezza

- **Container**: immagini fissate per digest, `no-new-privileges`, `pids_limit`, limiti di memoria, log ruotati, porte esposte solo su `127.0.0.1`, nessun segreto nel repository (`.env` ignorato).
- **Database**: Grafana usa il ruolo `grafana_reader` con solo `SELECT`, `default_transaction_read_only = on`, `statement_timeout = 10s` e `idle_in_transaction_session_timeout = 30s`. Tutte le funzioni sono `SECURITY INVOKER` con `search_path` bloccato; tutte le viste sono `security_invoker = true`.
- **Dashboard**: ogni variabile è interpolata con `${var:sqlstring}` (escaping SQL di Grafana); la ricerca libera passa da `websearch_to_tsquery`, che non interpreta mai l'input come SQL né come sintassi `tsquery` arbitraria.
- **Dati**: nessuna riga viene cancellata (rimozioni soft con `removed_at`); le fixture dei test lavorano in transazioni annullate con `ROLLBACK` e nessun dato acquisito è versionato in Git.

## Attribuzione e termini d'uso

Ogni riga della tabella consultabile riporta `source_attribution` (da `ingestion_sources.attribution_text`) e il link diretto all'annuncio originale; il pannello metodologico cita tutte le fonti. Le fonti sono interrogate tramite API/feed pubblici documentati, con `User-Agent` identificativo, richieste condizionali e frequenze conservative; i controlli `HEAD` sono limitati a 15/ora. I dati sono usati a scopo accademico/dimostrativo, non commerciale.

---

## Dashboard Grafana

La dashboard **Job Market Analytics** (`uid: job-market-analytics`) è provisionata automaticamente. Filtri interattivi:

- **`Ricerca`**: testo libero su titolo, azienda e descrizione (`search_tsv @@ websearch_to_tsquery('simple', …)` sull'indice GIN; supporta `"frase esatta"`, `OR`, `-escludi`; un input vuoto o senza termini, es. solo spazi o punteggiatura, non filtra).
- **`Fonte`**, **`Azienda`**, **`Seniority`**, **`Origine Seniority`** (`api_native` / `title_rule` / `years_regex` / `unclassified`), **`Modalità Lavoro`** (`Remote` / `Hybrid` / `Onsite` / `Non specificato`), **`Stato`** (attivi / tutti / solo rimossi) e intervallo temporale.

Pannelli:

1. Banner su perimetro dati, attribuzione e metodologia.
2. KPI **Annunci unici acquisiti**, **Nuovi annunci acquisiti oggi**, **Posizioni Junior / Entry**, **Annunci rimossi rilevati**.
3. **Distribuzione per fonte**, **Distribuzione per Seniority**, **Andamento giornaliero dei nuovi annunci**.
4. **Origine della Seniority (cascata deterministica)** e **Modalità di lavoro**.
5. **Offerte chiuse / rimosse nel tempo (`removed_at`)** e **Pubblicazione originale vs prima acquisizione**.
6. **Titoli professionali più frequenti** (`GROUP BY title` esatto) e **Posizioni junior più frequenti**.
7. **Aziende con più annunci** e **Distribuzione geografica (Paesi / Aree)**.
8. **Ranking tecnologie più menzionate** e **Ranking tecnologie negli annunci junior**.
9. **Tabella consultabile degli annunci** con attribuzione, seniority e relativa origine, modalità di lavoro, tecnologie e link originali.
10. **Source Health & Observability**.

---

## Verifica

Gli script in `tests/` girano sullo stack locale avviato (`jobs-db`, `n8n`, `grafana`); ogni fixture sintetica è eseguita in una transazione chiusa con `ROLLBACK`. `verify_calibration.sh` applica prima lo schema idempotente (lo stesso comando del deployment, che ricalcola i valori derivati cambiati) e poi esegue l'audit sul corpus reale in una transazione `READ ONLY`.

```bash
bash tests/verify_prefactor.sh        # runtime hardening, schema canonico, grafana_reader
bash tests/verify_jobstream.sh        # pipeline incrementale JobStream e rimozioni
bash tests/verify_public_feeds.sh     # feed pubblici, 304, sweep scadenze, HEAD, attribuzione
bash tests/verify_corporate_ats.sh    # snapshot ATS data-driven e riconciliazione
bash tests/verify_calibration.sh      # cascata seniority, geografia, tecnologie, dashboard
```

`verify_calibration.sh` applica lo schema in modo idempotente e verifica:

1. la cascata di seniority su casi multilingua, falsi amici, anni `0–1`/`2–4`/`5+`, età minima, durate contrattuali e storia aziendale;
2. tramite `upsert_job_listings_batch`, la separazione `work_mode`/geografia e i confini delle tecnologie (nessuna fixture resta nel DB);
3. un **audit in sola lettura sul corpus reale** delle 6 fonti: valori Compute-on-Write allineati al classificatore corrente, **zero ruoli non junior in `Junior / Entry`** (nessun titolo senior e nessun requisito ≥ 3 anni), coerenza tra `seniority_source` e `min_years_experience`, Junior presenti da almeno 3 fonti con ranking tecnologico non vuoto, nessun token di modalità/sede nella geografia, nessun match tecnologico duplicato;
4. la dashboard: presenza dei filtri, applicazione di tutti i filtri a ogni pannello, esecuzione di tutte le query come `grafana_reader` su 9 combinazioni (ricerca, sintassi websearch, input con forma di injection, `Junior / Entry`, `Remote`, origine seniority, `removed`, `all`), ricerca che restringe davvero i risultati, pannelli Junior popolati e uso dell'indice GIN.

Istantanea sul corpus locale al 29/11/2026 (i valori cambiano a ogni acquisizione; lo script stampa la distribuzione aggiornata per fonte e origine): 1.314 annunci da 7 bacheche / 6 fonti; **61 annunci `Junior / Entry` attivi da tutte e 6 le fonti** (46 `title_rule`, 9 `years_regex`, 6 `api_native`), revisionati manualmente senza ruoli senior o manageriali; 18,7% `Non specificato`; ricerca `python` 1.314 → 194 annunci; 24 query di pannelli/variabili × 9 combinazioni di filtri eseguite come `grafana_reader` senza errori.

---

## Avvio e gestione

### Ambiente esistente (riutilizzo volumi `jobs_data`, `n8n_data`, `grafana_data`)

1. Assicurati che `.env` sia presente (copia da `.env.example` e imposta `POSTGRES_PASSWORD`).
2. Avvia o aggiorna lo stack senza ricreare i volumi:

```bash
docker compose up -d
docker compose ps
```

3. Applicazione idempotente delle modifiche allo schema SQL su DB già avviato (ricalcola anche i valori derivati che cambiano):

```bash
docker exec -i jobs-db psql -v ON_ERROR_STOP=1 -U jobs -d jobs < postgres/init/02-schema.sql
```

### Installazione da zero su un nuovo host

1. Crea rete e volumi esterni:

```bash
docker network create jobs-net
docker volume create jobs_data
docker volume create n8n_data
docker volume create grafana_data
```

2. Configura `.env` partendo da `.env.example`:

```bash
cp .env.example .env
# Modifica POSTGRES_PASSWORD e GRAFANA_READER_PASSWORD in .env
```

3. Per il provisioning automatico del datasource Grafana su volume nuovo, copia il template e montalo in `compose.yaml` (solo su primo avvio o con `GRAFANA_READER_PASSWORD` allineata):

```bash
cp grafana/provisioning/datasources/postgres.yaml.example grafana/provisioning/datasources/postgres.yaml
```

4. Avvia lo stack e importa/pubblica i workflow n8n attivi (`corporate-ats-snapshots.json`, `jobstream-incremental.json`, `public-job-feeds.json` in `n8n/workflows/`) configurando la credenziale Postgres in n8n UI (`http://localhost:5678`). Il workflow legacy `job-market-ingestion.json` non va pubblicato.

---

## Limitazioni tecniche attuali

- **Campione, non mercato**: 3 aziende tech via ATS, un feed governativo svedese filtrato in inglese e 3 bacheche remote/EU; distribuzioni aziendali, geografiche e tecnologiche riflettono queste fonti. Jobicy e Himalayas espongono solo le prime pagine dei rispettivi feed.
- **Seniority**: la cascata è deterministica ma euristica. Circa il 19% degli annunci resta `Non specificato` (titoli generici come *Account Executive* o *Backend Engineer* senza anni espliciti); frasi come *"5+ years in B2B sales"* senza la parola *experience* non sono estratte per non confondere requisiti e storia aziendale. La soglia `0–1` anni → Junior classifica come entry-level anche ruoli come *SDR* con *1–3 years*. I livelli nativi Director/Manager delle fonti sono ignorati.
- **Geografia**: `country_or_area` normalizza alias, codici USA e token di modalità, ma non mappa le città sul paese (`London`, `Amsterdam` restano città); i codici di stato USA che coincidono con codici paese o province (`IL`, `CO`, `DE`, `IN`, `MI`, `PA`, …) restano invariati anche quando indicano davvero uno stato USA.
- **Tecnologie**: dizionario statico di 53 voci; parole ambigue sono mitigate con `case_sensitive`/`strip_regex` calibrati sui dati attuali ma nuove formulazioni possono richiedere nuove regole (es. menzioni di `SAP` come azienda). Linguaggi con nomi di una lettera (`R`, `C`) e il generico `AI` non sono nel dizionario per evitare falsi positivi.
- **Ricerca**: configurazione `simple` (nessuno stemming, multilingua neutra): `engineer` non trova `engineering`.
- **Chiusure**: Jobicy e Arbeitnow non segnalano le chiusure; i controlli `HEAD` (15/ora, ogni 24 h) le rilevano con ritardo.
- **Datasource Grafana su volume esistente**: `postgres.yaml.example` non è montato di default per non sovrascrivere la password già salvata in `grafana_data`.
