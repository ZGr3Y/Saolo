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
- [`postgres/init/02-schema.sql`](postgres/init/02-schema.sql): schema canonico idempotente (`job_listings`, `ingestion_sources`, `tech_dictionary`, `job_technologies`, `currency_rates`), funzioni di normalizzazione e classificazione, trigger Compute-on-Write, interfacce batch JSONB e viste analitiche `security_invoker`.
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
- **Compute-on-Write**: il trigger `BEFORE INSERT OR UPDATE` calcola `work_mode`, `country_or_area`, seniority (`seniority`, `seniority_source`, `min_years_experience`), stipendio normalizzato (`salary_*`), i termini candidati per la scoperta tecnologica (`skill_terms`) e il `tsvector` di ricerca **solo quando cambiano gli input** (titolo, azienda, località, descrizione, campi nativi, importi grezzi). Le tecnologie sono materializzate in `job_technologies` da un trigger `AFTER` su titolo/descrizione. Le query della dashboard leggono valori già calcolati.
- **Ricerca full-text indicizzata**: `search_tsv` (titolo peso A, azienda B, descrizione pulita C) con indice `GIN` `idx_job_listings_search_tsv`.
- **Ricalibrazione senza churn**: `refresh_job_listings_derived()` riapplica le regole di classificazione, stipendio, pulizia azienda e scoperta tecnologica alle righe esistenti scrivendo solo quelle i cui valori derivati cambiano (eseguita automaticamente da `02-schema.sql`).
- **Pruning delle esecuzioni n8n**: `EXECUTIONS_DATA_PRUNE=true`, max 24 h / 100 esecuzioni, nessun salvataggio delle esecuzioni riuscite (`EXECUTIONS_DATA_SAVE_ON_SUCCESS=none`), salvataggio completo degli errori.

---

## Normalizzazione, seniority, stipendi e tecnologie (PostgreSQL)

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

### Nomi azienda

`normalize_company_name()` rimuove i prefissi di registro commerciale che alcune fonti antepongono al nome (es. `200510503Z Thermo Fisher Scientific Pte. Ltd.` → `Thermo Fisher Scientific Pte. Ltd.`: 8–9 cifre seguite da una lettera e da uno spazio, il formato UEN di Singapore). Nomi che iniziano con cifre ma non sono prefissi (`12Build`, `1&1 Versatel`, `100X Ventures`) restano invariati. Applicata dal trigger Compute-on-Write a ogni scrittura (anche diretta) e alle righe esistenti da `refresh_job_listings_derived()`.

### Stipendi (`derive_job_salary`)

Ogni annuncio conserva gli importi **nella valuta e nel periodo dichiarati** (`salary_min`, `salary_max`, `salary_currency`, `salary_period`) e la loro normalizzazione in **EUR/anno** (`salary_min_eur_year`, `salary_max_eur_year`), con l'origine in `salary_source`:

1. **`api_native`**: campi strutturati della fonte, conservati grezzi in `salary_raw_*`. Jobicy `salaryMin`/`salaryMax`/`salaryCurrency`/`salaryPeriod`, Himalayas `minSalary`/`maxSalary`/`currency`/`salaryPeriod`, Lever `salaryRange{min,max,currency,interval}`. Importi non numerici (`""`, testo) vengono ignorati invece di far fallire il batch; una consegna senza importi non cancella quelli già acquisiti.
2. **`text_regex`**: importi espliciti nella descrizione pulita, in ordine: intervalli con simbolo (`$85,200 - $144,000 USD`, `£50k–£70k`, `CA$120,000`, `$70-80k`), intervalli con valuta finale (`60.000 - 80.000 EUR`, `35 000 - 45 000 kr`), importi singoli preceduti da una parola di contesto (`Salary`, `Gehalt`, `lön`, `salaire`, `RAL`, …). Ogni occorrenza è scartata se la frase la qualifica come **non retributiva**: funding/raccolte (`raised`, `Series B`, `$50M`), fatturato e valutazioni, budget, bonus (anche *signing bonus*), equity/stock/RSU, rimborsi, *referral*, `401(k)`. Separatori di migliaia `,` `.` `'` e spazi (anche U+202F), trattini Unicode e intervalli con rapporto max/min > 15 scartati.
3. **Periodo**: dalla frase che segue l'importo (`per hour`, `/hr`, `pro Monat`, `par an`, `per månad`, `p.a.`, …, escluso l'orario di lavoro come *based on 40 hours per week*) o da un qualificatore precedente (`monthly gross salary`, `Jahresgehalt`, `RAL`); in assenza, dall'ordine di grandezza (≥ 12.000 annuo, ≥ 1.000 mensile, < 300 orario).
4. **Normalizzazione**: fattori annuali `hour × 2080`, `day × 260`, `week × 52`, `month × 12`; conversione con la tabella statica e versionata **`currency_rates`** (13 valute, `as_of` 29/11/2026, tassi **indicativi**). Dopo aver modificato un tasso: `SELECT refresh_job_listings_derived();`. Valori fuori da 5.000–1.000.000 EUR/anno sono scartati (vincolo `chk_job_listings_salary`).

Copertura sul corpus locale al 29/11/2026 (annunci attivi): Jobicy 58% (quasi tutto `api_native`), Himalayas 61%, Greenhouse 46%, Lever 31%, Arbeitnow 16%, JobStream 0% (il feed non espone importi); 38% complessivo.

### Tecnologie

- **Dizionario configurabile (`tech_dictionary`)**: 197 tecnologie (linguaggi, framework web/mobile, dati, cloud/DevOps, osservabilità, testing, strumenti di produttività e design, piattaforme enterprise/sales, AI/ML, API, sicurezza, CAD/automazione) scelte contando le menzioni sul corpus reale, ognuna con una frase positiva e una negativa nei test. Regex delimitate, flag `case_sensitive` e `strip_regex` per i falsi amici. Calibrazione sui dati reali: `Go` ignora gli usi verbali (*Go beyond*, *Go ahead*, *go-to*, *Go/No-Go*), `React`, `Spark` e `Ruby on Rails` sono sensibili alle maiuscole (*react to*, *spark creativity*, *payment rails* esclusi), `Helm` esclude *at the helm*, `GCP` esclude *ICH-GCP* (Good Clinical Practice), `AI / LLM` esclude il titolo giuridico *LLB, LLM*, `Snowflake`/`Salesforce` escludono gli elenchi di clienti (*Customers, including … Salesforce, rely on …*), `Go` esclude *Go-Live* e *Vinted Go*, `SAP` esclude SAP come investitore. Tra le nuove voci: `Excel` esclude *excel at/in*, `REST APIs` esclude *rest of*/*rest assured*, `RAG` esclude *RAG status*, `Tableau` esclude *tableaux de bord*, `Workday` esclude *workday schedule*, `Shopify` e `Stripe` escludono gli elenchi di clienti; parole comuni (`Slack`, `Notion`, `Zoom`, `Cursor`, `Jest`, `Vite`, `Cypress`, `Elixir`) sono sensibili alle maiuscole; `R` è riconosciuto solo in contesti espliciti (`RStudio`, `R programming`, `R and Python`).
- **Al massimo 1 match per tecnologia per annuncio**: chiave primaria `(source, source_id, tech_name)` su `job_technologies`.
- **Scoperta di tecnologie non in dizionario**: `extract_skill_terms()` estrae, in Compute-on-Write (`skill_terms`), i termini con iniziale maiuscola elencati dopo frasi di competenza (`experience with`, `knowledge of`, `proficient in`, `tech stack`, `tools such as`, `Kenntnisse in`, `Erfahrung mit`, `maîtrise de`, …), scartando parole generiche, lingue, regioni e titoli di studio. La vista **`v_tech_candidates`** mostra quelli presenti in almeno 3 annunci attivi e **non** riconosciuti da nessuna regex del dizionario (es. *Jupyter*, *Gradle*, *KServe*, *InfiniBand*, *LDAP*). Per promuovere un candidato basta una riga:

  ```sql
  INSERT INTO tech_dictionary (tech_name, category, match_regex)
  VALUES ('Jupyter', 'Data & DB', '(^|[^[:alnum:]_])jupyter([^[:alnum:]_]|$)');
  ```

  Il trigger `trg_tech_dictionary_resync` ritagga tutti gli annunci (circa 30 s sul corpus attuale) e il termine sparisce dai candidati.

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
- **`Fonte`**, **`Azienda`**, **`Seniority`**, **`Origine Seniority`** (`api_native` / `title_rule` / `years_regex` / `unclassified`), **`Modalità Lavoro`** (`Remote` / `Hybrid` / `Onsite` / `Non specificato`), **`Fascia Stipendio`** (`Non dichiarato`, `< 30k`, `30k-50k`, `50k-80k`, `80k-120k`, `120k+` sul punto medio in EUR/anno), **`Stato`** (attivi / tutti / solo rimossi) e intervallo temporale.

Pannelli:

1. Banner su perimetro dati, attribuzione e metodologia.
2. KPI **Annunci unici acquisiti**, **Nuovi annunci acquisiti oggi**, **Posizioni Junior / Entry**, **Annunci rimossi rilevati**.
3. **Distribuzione per fonte**, **Distribuzione per Seniority**, **Andamento giornaliero dei nuovi annunci**.
4. **Origine della Seniority (cascata deterministica)** e **Modalità di lavoro**.
5. **Offerte chiuse / rimosse nel tempo (`removed_at`)** e **Pubblicazione originale vs prima acquisizione**.
6. **Stipendi**: KPI **Copertura stipendio (%)**, **Stipendio mediano (EUR/anno)** e **Origine dello stipendio dichiarato** (API vs testo); mediane **per Seniority**, **per Paese / Area** e **per tecnologia**, solo su gruppi con almeno 5 annunci (la dimensione del campione è indicata nell'etichetta, es. `Senior (n=134)`).
7. **Tecnologie candidate (non ancora nel dizionario)** da `v_tech_candidates` (non filtrato: è uno strumento di manutenzione del dizionario).
8. **Titoli professionali più frequenti** (`GROUP BY title` esatto) e **Posizioni junior più frequenti**.
9. **Aziende con più annunci** e **Distribuzione geografica (Paesi / Aree)**.
10. **Ranking tecnologie più menzionate** e **Ranking tecnologie negli annunci junior**.
11. **Tabella consultabile degli annunci** con attribuzione, seniority e relativa origine, modalità di lavoro, tecnologie, **stipendio in EUR/anno e importo originale** con la sua origine, e link originali.
12. **Source Health & Observability**.

---

## Verifica

Gli script in `tests/` girano sullo stack locale avviato (`jobs-db`, `n8n`, `grafana`); ogni fixture sintetica è eseguita in una transazione chiusa con `ROLLBACK`. `verify_calibration.sh` applica prima lo schema idempotente (lo stesso comando del deployment, che ricalcola i valori derivati cambiati) e poi esegue l'audit sul corpus reale in una transazione `READ ONLY`.

```bash
bash tests/verify_prefactor.sh        # runtime hardening, schema canonico, grafana_reader
bash tests/verify_jobstream.sh        # pipeline incrementale JobStream e rimozioni
bash tests/verify_public_feeds.sh     # feed pubblici, 304, sweep scadenze, HEAD, attribuzione
bash tests/verify_corporate_ats.sh    # snapshot ATS data-driven e riconciliazione
bash tests/verify_calibration.sh      # cascata seniority, geografia, tecnologie, dashboard
bash tests/verify_salary_tech.sh      # stipendi, nomi azienda, dizionario esteso e scoperta, dashboard stipendi
```

`verify_calibration.sh` applica lo schema in modo idempotente e verifica:

1. la cascata di seniority su casi multilingua, falsi amici, anni `0–1`/`2–4`/`5+`, età minima, durate contrattuali e storia aziendale;
2. tramite `upsert_job_listings_batch`, la separazione `work_mode`/geografia e i confini delle tecnologie (nessuna fixture resta nel DB);
3. un **audit in sola lettura sul corpus reale** delle 6 fonti: valori Compute-on-Write allineati al classificatore corrente, **zero ruoli non junior in `Junior / Entry`** (nessun titolo senior e nessun requisito ≥ 3 anni), coerenza tra `seniority_source` e `min_years_experience`, Junior presenti da almeno 3 fonti con ranking tecnologico non vuoto, nessun token di modalità/sede nella geografia, nessun match tecnologico duplicato;
4. la dashboard: presenza dei filtri, applicazione di tutti i filtri a ogni pannello, esecuzione di tutte le query come `grafana_reader` su 9 combinazioni (ricerca, sintassi websearch, input con forma di injection, `Junior / Entry`, `Remote`, origine seniority, `removed`, `all`), ricerca che restringe davvero i risultati, pannelli Junior popolati e uso dell'indice GIN.

`verify_salary_tech.sh` verifica `derive_job_salary` su campi nativi, intervalli testuali multi-valuta, periodi e falsi amici (con tassi di test fissi); l'ingestione via `upsert_job_listings_batch` e `ingest_ats_board_snapshot` (stipendi nativi Jobicy/Himalayas/Lever, prefissi azienda, importi malformati, nessuna riscrittura di righe invariate); una frase positiva e una negativa per ogni nuova voce del dizionario, la vista dei candidati e la promozione di un candidato; un audit in sola lettura sul corpus reale (stipendi nativi presenti, valori EUR coerenti con `currency_rates`, mediane plausibili, nessun prefisso di registro, candidati veloci e mai già in dizionario); infine la dashboard stipendi eseguita come `grafana_reader` su 6 combinazioni di `Fascia Stipendio`.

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
- **Tecnologie**: dizionario di 197 voci; parole ambigue sono mitigate con `case_sensitive`/`strip_regex` calibrati sui dati attuali ma nuove formulazioni possono richiedere nuove regole. Le aziende che citano il proprio prodotto (es. annunci Salesforce, HubSpot o Anthropic che menzionano `Salesforce`, `HubSpot`, `Claude`) contano come menzioni. `C` e il generico `AI` non sono nel dizionario per evitare falsi positivi. La scoperta trova solo termini elencati dopo frasi di competenza e include rumore (sigle normative come `GDPR`, `KYC`): va letta come suggerimento. Ogni modifica al dizionario riesegue il matching su tutto il corpus.
- **Stipendi**: tassi di cambio statici e indicativi (non storici per data di pubblicazione); importi testuali senza valuta, espressi in parole o solo come *OTE* non sono estratti; annunci con più intervalli (es. per sede) usano il primo valido; JobStream non pubblica importi. Le mediane riflettono solo gli annunci che dichiarano lo stipendio, tipicamente quelli soggetti a obblighi di trasparenza (es. Stati USA), quindi sovrarappresentano le retribuzioni statunitensi.
- **Ricerca**: configurazione `simple` (nessuno stemming, multilingua neutra): `engineer` non trova `engineering`.
- **Chiusure**: Jobicy e Arbeitnow non segnalano le chiusure; i controlli `HEAD` (15/ora, ogni 24 h) le rilevano con ritardo.
- **Datasource Grafana su volume esistente**: `postgres.yaml.example` non è montato di default per non sovrascrivere la password già salvata in `grafana_data`.
