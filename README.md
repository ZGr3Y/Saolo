# Job Market Analytics Demo (n8n + PostgreSQL + Grafana)

Demo funzionante di acquisizione, normalizzazione, persistenza e visualizzazione degli annunci di lavoro con **n8n**, **PostgreSQL 16** e **Grafana**, orchestrata tramite **Docker Compose**.

> **Nota di perimetro**: questa è una demo dimostrativa, non il progetto TAP definitivo. Tutte le statistiche esposte si riferiscono **esclusivamente alle fonti acquisite** (bacheca Greenhouse di GitLab e annunci in lingua inglese di JobStream), non all'intero mercato del lavoro. Il campo `first_seen` indica la data/ora di **prima acquisizione** nel database locale, non necessariamente la data di pubblicazione originale dell'annuncio.

---

## Architettura

```text
  Greenhouse API (snapshot GitLab) ──┐
                                     ├──▶ n8n (ogni 10 min) ──▶ PostgreSQL 16 (jobs) ──▶ Grafana 13.3.2
  JobStream API (stream EN + rem.) ──┘        │                      │
                                              └─ checkpoint & sync ──┴─ tech_dictionary + viste (read-only grafana_reader)
```

### Componenti e container

| Servizio | Immagine (fissata con digest) | Endpoint | Volume persistente |
|---|---|---|---|
| `jobs-db` | `postgres:16@sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a` (16.16) | `jobs-db:5432` (rete `jobs-net`) | `jobs_data` |
| `n8n` | `docker.n8n.io/n8nio/n8n@sha256:9a83f64039070a846723cdf7d95b85db9ad1e6fadb38cad1ca12eceb04e04f33` (2.49.8) | `http://localhost:5678` | `n8n_data` |
| `grafana` | `grafana/grafana:13.3.2-ubuntu@sha256:968928c8bc1fa005af703eb608676b5942241a7139848d981086ea83ed96e3c1` | `http://localhost:3000` | `grafana_data` |

Rete Docker condivisa: `jobs-net` (`external: true` in `compose.yaml`).

---

## Struttura del repository

- [`compose.yaml`](compose.yaml): orchestrazione riproducibile dei tre servizi con healthcheck, dipendenze e volumi/rete esterni preservati.
- [`.env.example`](.env.example): template delle variabili d'ambiente (senza password reali); `.env` è ignorato da [`.gitignore`](.gitignore).
- [`postgres/init/01-init.sh`](postgres/init/01-init.sh): creazione iniziale del ruolo read-only `grafana_reader` (eseguito solo su volume `jobs_data` vuoto).
- [`postgres/init/02-schema.sql`](postgres/init/02-schema.sql): schema idempotente (`job_listings`, `ingestion_checkpoints`, `tech_dictionary`, `job_technologies`), funzione `clean_job_text()`, trigger di sincronizzazione e viste analitiche (`v_job_listings_enriched`, `v_job_locations`, `v_job_technologies`, `v_job_listings_table`).
- [`n8n/workflows/job-market-ingestion.json`](n8n/workflows/job-market-ingestion.json): workflow n8n versionabile senza credenziali/segreti.
- [`grafana/provisioning/dashboards/dashboards.yaml`](grafana/provisioning/dashboards/dashboards.yaml): provider di provisioning automatico dashboard.
- [`grafana/dashboards/job-market-analytics.json`](grafana/dashboards/job-market-analytics.json): dashboard Grafana completa (`uid: job-market-analytics`).
- [`grafana/provisioning/datasources/postgres.yaml.example`](grafana/provisioning/datasources/postgres.yaml.example): template di provisioning datasource per installazioni da zero.

---

## Logica di acquisizione e affidabilità

### Workflow n8n (`Job Market Ingestion (Greenhouse + JobStream)`)

- **Schedulazione**: `Schedule Trigger` attivo e pubblicato ogni **10 minuti** (`Europe/Rome`), affiancato da `Manual Trigger` per esecuzioni su richiesta.
- **Greenhouse (snapshot)**:
  - Chiama `https://boards-api.greenhouse.io/v1/boards/gitlab/jobs?content=true`.
  - Verifica con `If Greenhouse Non-Empty` che `jobs.length > 0` prima di processare o riconciliare (protezione da risposte vuote o errori transitori).
  - Normalizza i campi con `Edit Fields` (trim degli spazi, campi case-sensitive, nessuna alterazione di `first_seen`).
  - Riconcilia gli annunci non più presenti nello snapshot marcando `removed = TRUE` e `removed_at = NOW()` in PostgreSQL e registra lo stato in `ingestion_checkpoints`.
- **JobStream (flusso incrementale)**:
  - Legge l'ultimo checkpoint da `ingestion_checkpoints` (fallback a `NOW() - 24h`) con un margine di sovrapposizione di 5 minuti, formattato in `Europe/Stockholm` come richiesto dall'API `updated-after`.
  - Usa `alwaysOutputData: true` sulla chiamata HTTP così i cicli senza nuovi eventi (`[]`) completano correttamente senza bloccare `Merge` e aggiornano `last_run_at`.
  - Ramo attivi (`Filter`): filtra `identified_language = 'en'` e `removed = false`, normalizza con `Edit Fields1` (incluso `.trim()` su `url` per evitare spazi iniziali).
  - Ramo rimossi (`Filter JobStream Removed`): intercetta gli eventi con `removed = true` (che JobStream invia con `identified_language = null` e campi descrittivi nulli) e aggiorna **solo** i record già tracciati (`UPDATE job_listings SET removed = TRUE ...`), preservando `title`, `company`, `location`, `description`, `url` e `first_seen` senza inserire tombstone di altre lingue.
  - Aggiorna il checkpoint persistente su `ingestion_checkpoints` tramite `Aggregate` + `Update JobStream Checkpoint`.
- **Idempotenza e aggiornamenti fuori ordine**:
  - `INSERT ... ON CONFLICT (source, source_id) DO UPDATE` preserva `first_seen` e aggiorna `last_seen`.
  - La clausola `WHERE job_listings.source_updated_at IS NULL OR EXCLUDED.source_updated_at IS NULL OR EXCLUDED.source_updated_at >= job_listings.source_updated_at` scarta eventuali aggiornamenti più vecchi rispetto allo stato già salvato.

### Normalizzazione testuale, tecnologie e seniority (PostgreSQL)

- **Pulizia HTML**: `clean_job_text()` decodifica le entità HTML codificate (es. `&lt;p&gt;`, `&quot;`, `&amp;`), rimuove i tag HTML sostituendoli con spazi e normalizza gli spazi bianchi.
- **Dizionario tecnologie (`tech_dictionary`)**: tabella configurabile con regex delimitate (`(^|[^[:alnum:]_])...([^[:alnum:]_]|$)`), flag `case_sensitive` (es. `Go` e `Swift` sensibili alle maiuscole) e `strip_regex` (es. rimozione di `Go-to-Market` prima di cercare `Go`) per prevenire falsi positivi come `Java` in `JavaScript`, `SQL` in `PostgreSQL`, `Git` in `GitLab` o `swift` come aggettivo inglese.
- **Conteggio unico per annuncio**: la tabella `job_technologies` (sincronizzata via trigger su `job_listings` e `tech_dictionary`) ha chiave primaria `(source, source_id, tech_name)`, garantendo al massimo 1 match per tecnologia per annuncio e tempi di query nell'ordine di pochi millisecondi.
- **Seniority trasparente da titolo**: classificata in `v_job_listings_enriched` in `Junior / Entry`, `Mid / Intermediate`, `Senior`, `Staff / Principal / Lead`, `Manager / Director / Exec` (escludendo falsi match come `Mid-Market` o `Executive Assistant`) e `Non classificabile` quando il titolo non contiene indicatori espliciti.

---

## Dashboard Grafana

La dashboard **Job Market Analytics** (`uid: job-market-analytics`) è provisionata automaticamente in [`grafana/dashboards/job-market-analytics.json`](grafana/dashboards/job-market-analytics.json) con filtri interattivi (`Fonte`, `Azienda`, `Seniority`, `Stato`, intervallo temporale `Periodo`) e include:

1. Banner informativo su perimetro dati, significato di `first_seen` e metodologia.
2. KPI **Annunci unici acquisiti**, **Nuovi annunci acquisiti oggi**, **Posizioni Junior / Entry**, **Annunci rimossi rilevati**.
3. **Distribuzione per fonte** e **Distribuzione per Seniority (da titolo)**.
4. **Andamento giornaliero dei nuovi annunci (`first_seen`)**.
5. **Titoli professionali più frequenti** (raggruppamento per titolo esatto) e **Posizioni junior più frequenti**.
6. **Aziende con più annunci** e **Distribuzione geografica (Paesi / Aree normalizzate)**.
7. **Ranking tecnologie più menzionate** e **Ranking tecnologie negli annunci junior**.
8. **Tabella consultabile degli annunci** con tecnologie rilevate e link cliccabili originali.
9. **Tabella stato pipeline & checkpoint persistenti**.

---

## Avvio e gestione

### Ambiente esistente (riutilizzo volumi `jobs_data`, `n8n_data`, `grafana_data`)

1. Assicurati che `.env` sia presente (copia da `.env.example` e imposta `POSTGRES_PASSWORD`).
2. Avvia o aggiorna lo stack senza ricreare i volumi:

```bash
docker compose up -d
```

3. Verifica lo stato dei servizi:

```bash
docker compose ps
```

4. Applicazione idempotente di eventuali modifiche allo schema SQL su DB già avviato:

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

4. Avvia lo stack e importa/pubblica il workflow n8n (`n8n/workflows/job-market-ingestion.json`) configurando la credenziale Postgres in n8n UI (`http://localhost:5678`).

---

## Limitazioni tecniche attuali

- **Copertura limitata delle fonti**: gli annunci provengono solo dalla board GitLab su Greenhouse (244 annunci attivi di una singola azienda tech) e dal feed JobStream svedese filtrato per `identified_language = 'en'`, quindi distribuzione aziendale e tecnologica riflettono fortemente questo campione.
- **Seniority dal solo titolo**: annunci con titoli generici (es. `Backend Engineer`, `Application Engineer`) risultano `Non classificabile` anche se la descrizione indica anni di esperienza; l'analisi delle descrizioni è lasciata fuori per evitare euristiche arbitrarie in questa fase.
- **Tecnologie negli annunci junior**: nel campione attuale le uniche 2 posizioni esplicitamente junior/student (`Junior Talent Operations Specialist` e `People & Culture Coordinator (P/T Student Role)`) sono ruoli HR/Operations privi di stack tecnico nel testo, quindi il pannello *Ranking tecnologie negli annunci junior* mostra 0 risultati finché non entrano annunci junior tecnici.
- **Dizionario regex statico**: `tech_dictionary` copre ~53 tecnologie principali con delimitatori espliciti; acronimi ambigui di 2 lettere (es. `AI` generico usato nel boilerplate aziendale, o `R` / `C` isolati) non sono inclusi per evitare falsi positivi.
- **Database datasource Grafana su volume esistente**: il file `grafana/provisioning/datasources/postgres.yaml.example` non è montato attivamente di default in `compose.yaml` per non sovrascrivere la password già salvata in `grafana_data` (`grafana.db`).
