'use strict';

(() => {
  const rawOrder = {
    order_id: 1042,
    pizzeria: 'Centro',
    prodotto: 'Margherita',
    quantita: 2,
    prezzo_unitario: 8,
    creato_il: '2026-11-21T20:15:00+01:00'
  };
  const enrichedOrder = { ...rawOrder, totale: rawOrder.quantita * rawOrder.prezzo_unitario };
  const asJson = value => JSON.stringify(value, null, 2);
  const journeySteps = [
    {
      title: 'Il cliente ordina. Nasce un dato.',
      badge: 'Sorgente', color: '#ffb184', from: 'Cliente', to: 'Gestionale della pizzeria',
      protocol: 'App / sito della pizzeria',
      summary: 'Una cliente ordina due margherite nella pizzeria Centro, a € 8,00 ciascuna.',
      actions: [
        'Il gestionale registra l’ordine #1042 nel proprio database. Questo sistema esiste prima della pipeline di analisi.',
        'L’ordine contiene identificativo, pizzeria, prodotto, quantità, prezzo e orario. Il gestionale lo rende disponibile attraverso un’API.',
        'Fin qui Kafka e Spark non hanno ancora ricevuto niente: la conferma dell’ordine e la sua analisi sono due lavori diversi.'
      ],
      storage: 'Nel database del gestionale. Il JSON è una rappresentazione leggibile della riga, non il formato fisico del database.',
      codeTitle: 'La stessa riga, vista come JSON', code: asJson(rawOrder),
      codeNote: 'Campi e API sono inventati per spiegare il percorso. In questo esempio quantita e prezzo sono numeri.',
      takeaway: 'Prima devi avere una sorgente accessibile. Kafka non inventa gli ordini e non li preleva automaticamente dal gestionale.',
      work: 'Scegli e documenta la sorgente: qui assumiamo un’API che restituisce ordini con ID crescenti.'
    },
    {
      title: 'Un programma acquisisce l’ordine.',
      badge: 'Ingestion', color: '#efb0ca', from: 'Producer Python', to: 'API del gestionale',
      protocol: 'HTTP(S) · GET /api/orders?after=1041',
      summary: 'Il tuo producer chiede gli ordini successivi all’ultimo già acquisito. Nell’esempio l’API restituisce #1042.',
      actions: [
        'Il producer è un programma che tieni in esecuzione. Interroga periodicamente l’API e riceve una risposta JSON.',
        'Per ogni ordine costruisce il messaggio da pubblicare su Kafka. La key scelta è l’ID dell’ordine: "1042".',
        'Salva il progresso della sorgente dopo la pubblicazione riuscita. Un guasto tra pubblicazione e salvataggio può causare una rilettura: i duplicati vanno gestiti.'
      ],
      storage: 'L’originale è ancora nel gestionale. Il producer ha una copia in memoria e deve conservare il proprio cursore di acquisizione per ripartire.',
      codeTitle: 'Risposta JSON dell’API', code: asJson({ orders: [rawOrder], next_after: 1042 }),
      codeNote: 'after=1041 è un cursore dell’API ipotetica: non è un offset Kafka né un checkpoint Spark.',
      takeaway: 'Qui l’ingestion è un producer custom perché abbiamo scelto un’API specifica. Con una sorgente supportata puoi usare Kafka Connect e un connettore appropriato.',
      work: 'Implementi accesso all’API, autenticazione se richiesta, polling, cursore e retry. In alternativa configuri il connettore adatto.'
    },
    {
      title: 'Il producer prepara i byte da inviare.',
      badge: 'Contratto dei dati', color: '#cbb4ee', from: 'Serializer del producer', to: 'Schema Registry',
      protocol: 'HTTP(S) · risoluzione dello schema, poi cache',
      summary: 'In questo esempio scegliamo Avro con Schema Registry. Il messaggio deve rispettare uno schema concordato.',
      actions: [
        'Lo schema descrive campi e tipi: per esempio order_id e quantita sono interi, pizzeria è una stringa.',
        'Il serializer registra o risolve lo schema nel Registry e ne ottiene l’ID; normalmente riusa una cache senza chiamare il servizio per ogni record.',
        'Con il wire format scelto, serializza il valore in Avro e antepone magic byte e schema ID. È il producer a inviare questi byte a Kafka nel passaggio seguente.'
      ],
      storage: 'Il Registry gestisce lo schema; l’ordine resta nel producer fino all’invio. Il payload dell’ordine non transita nel Registry.',
      codeTitle: 'Valore serializzato · vista schematica',
      code: 'Schema scelto: PizzaOrder\nSchema ID di esempio: 7\n\n00 00 00 00 07 [payload Avro binario]\n│  └─────────┘\n│   schema ID, 4 byte\n└ magic byte\n\nKey Kafka: "1042"',
      codeNote: 'I cinque byte di intestazione sono mostrati in esadecimale. Il payload è indicato simbolicamente, non è JSON testuale.',
      takeaway: 'Schema Registry non è un casello attraversato dagli ordini: è un servizio consultato dai client per conoscere il contratto dei dati.',
      work: 'Definisci lo schema, scegli subject e policy di compatibilità e configuri il serializer Avro.'
    },
    {
      title: 'Kafka registra l’evento nel topic.',
      badge: 'Trasporto persistente', color: '#b8a1ef', from: 'Producer Python', to: 'Broker Kafka',
      protocol: 'Protocollo Kafka · topic pizza_orders',
      summary: 'Il producer pubblica il messaggio. Kafka lo aggiunge al log di una partizione e restituisce la conferma secondo la configurazione scelta.',
      actions: [
        'Il topic pizza_orders è il flusso di ordini. Ogni partizione conserva una sequenza ordinata di record.',
        'Per seguire il nostro evento, immaginiamo partizione 0 e offset 87. Sono coordinate del record in Kafka, non nuovi campi dell’ordine.',
        'Spark può leggerlo ora oppure dopo una pausa, se il record è ancora conservato. Leggerlo non lo cancella dal topic.'
      ],
      storage: 'Nel log Kafka, su disco. La configurazione di retention e compaction determina quanto rimane disponibile; la durabilità dipende anche da replica e conferme.',
      codeTitle: 'Il record Kafka, rappresentato in chiaro',
      code: 'topic:      pizza_orders\npartition:  0\noffset:     87\nkey:        "1042"\nvalue:      00 00 00 00 07 [Avro]\n\nOrdine rappresentato: #1042',
      codeNote: 'Partizione, offset e schema ID sono valori illustrativi. La key non elimina automaticamente eventuali record duplicati.',
      takeaway: 'Kafka conserva e distribuisce eventi. Non sta ancora calcolando il totale dell’ordine e non sta disegnando una dashboard.',
      work: 'Configuri broker, topic, rete, retention e producer. Dichiari quale recupero vuoi ottenere e come lo verifichi.'
    },
    {
      title: 'Spark legge, decodifica e calcola.',
      badge: 'Elaborazione', color: '#9bd1f3', from: 'Job Spark', to: 'Kafka · lettura degli eventi',
      protocol: 'readStream · subscribe("pizza_orders")',
      summary: 'Il job Structured Streaming legge i nuovi record. Il nostro ordine entra in un micro-batch insieme agli altri disponibili.',
      actions: [
        'La lettura Kafka produce righe con value binario e metadati, fra cui topic, partizione e offset.',
        'La logica di decodifica usa lo schema corretto per ottenere le colonne dell’ordine. Poi controlla quantità e prezzo; i dati non validi richiedono una politica di scarto o gestione.',
        'Per #1042 calcola totale = 2 × 8 = 16. Il checkpoint aiuta a tracciare progresso e stato; le scritture devono comunque gestire le ripetizioni dopo un guasto.'
      ],
      storage: 'Il record originale rimane in Kafka; le colonne elaborate sono nel job Spark. Non diventano uno storico consultabile finché non vengono scritte in una destinazione.',
      codeTitle: 'Dopo la trasformazione Spark', code: asJson(enrichedOrder),
      codeNote: 'Il campo nuovo è totale: 16. Per gli importi monetari reali scegli un tipo decimale o centesimi interi e regole di arrotondamento esplicite.',
      takeaway: 'Questo è il tuo codice di elaborazione. Un eventuale modello AI lavorerebbe qui, oppure tramite chiamate a un server di inferenza.',
      work: 'Scrivi il job: lettura Kafka, decodifica Avro, controlli, trasformazioni, checkpoint e gestione degli errori.'
    },
    {
      title: 'L’ordine elaborato diventa ricercabile.',
      badge: 'Indicizzazione', color: '#9bdfcd', from: 'Sink del job Spark', to: 'Elasticsearch',
      protocol: 'HTTP(S) · scrittura documenti, normalmente in batch',
      summary: 'Spark scrive l’ordine trasformato nell’indice ordini. Scegliamo order_id come identificativo del documento.',
      actions: [
        'Il sink converte le colonne in un documento per Elasticsearch. Il mapping distingue numeri, date e campi da filtrare.',
        'L’ordine #1042 usa _id "1042". Indicizzarlo di nuovo con lo stesso ID sostituisce il documento, invece di crearne uno con un nuovo ID casuale.',
        'Dopo il refresh dell’indice, l’ordine può comparire nelle ricerche e nelle aggregazioni. Questo richiede una scrittura riuscita: non basta che Spark abbia calcolato la riga.'
      ],
      storage: 'Nell’indice Elasticsearch. L’originale può essere ancora nel gestionale e in Kafka: ogni copia risponde a uno scopo diverso.',
      codeTitle: 'Operazione equivalente · forma semplificata',
      code: 'PUT ordini/_doc/1042\n\n' + asJson(enrichedOrder),
      codeNote: 'È un esempio dell’effetto della scrittura, non il codice completo del sink Spark. ID stabili non rendono atomiche eventuali scritture su più sistemi.',
      takeaway: 'Conservare un documento ricercabile è un lavoro diverso da conservare un log. Kibana userà questo indice, non il topic Kafka.',
      work: 'Configuri mapping e scrittura del sink. Verifichi errori, retry e uso dell’ID stabile.'
    },
    {
      title: 'Se vuoi lo storico, aggiungi un secondo ramo.',
      badge: 'Facoltativo · da Spark', color: '#b8ddcf', from: 'Job Spark · secondo ramo', to: 'Catalogo Iceberg + RustFS',
      protocol: 'Catalogo REST + API S3 · non passa da Elasticsearch',
      summary: 'Lo stesso ordine può alimentare anche una tabella analitica. Questo ramo riparte da Spark: non è il passaggio di Elasticsearch a un altro database.',
      actions: [
        'Spark usa Iceberg per scrivere dati e metadati della tabella su RustFS, tramite API compatibili S3.',
        'Il catalogo coordina il riferimento allo stato corrente della tabella. Un commit riuscito rende disponibile il nuovo snapshot della tabella.',
        'Un engine come Spark SQL potrà leggere la tabella e gli snapshot ancora conservati. Se scrivi anche su Elasticsearch, devi gestire il caso in cui riesca una sola delle due scritture.'
      ],
      storage: 'File dati e metadati nell’object storage RustFS; il catalogo mantiene il riferimento allo stato della tabella. Iceberg è un table format, non un processo che rimpiazza lo storage.',
      codeTitle: 'Tabella e storage · vista logica',
      code: 'Tabella: lake.pizza.orders\n\norder_id   pizzeria   quantita   totale\n1042       Centro     2          16.00\n\nRustFS: dati Parquet + metadati Iceberg\nCatalogo: riferimento allo snapshot corrente',
      codeNote: 'Per il solo percorso verso la dashboard puoi saltare questo ramo. Le due destinazioni non formano automaticamente un’unica transazione.',
      takeaway: 'Scegli il Lakehouse per un’esigenza di storico e analisi. Non è una tappa obbligata per far funzionare Kibana.',
      work: 'Se lo adotti: configuri catalogo, bucket e FileIO; implementi scrittura, recupero e riconciliazione con l’altro sink.'
    },
    {
      title: 'Kibana interroga l’indice e mostra il risultato.',
      badge: 'Risultato per l’utente', color: '#dbed9c', from: 'Kibana', to: 'Elasticsearch · indice ordini',
      protocol: 'HTTP(S) · query e aggregazioni + aggiornamento della vista',
      summary: 'L’utente apre la dashboard. Kibana chiede a Elasticsearch gli ordini di Centro nell’intervallo selezionato.',
      actions: [
        'Kibana invia query e aggregazioni a Elasticsearch. Non legge direttamente Kafka, il checkpoint Spark o i file Iceberg.',
        'Assumiamo che nell’intervallo ci fosse già #1041 da € 24,00. L’aggiunta del documento #1042 da € 16,00 porta il conteggio da 1 a 2 e il totale da € 24,00 a € 40,00.',
        'La vista cambia quando l’ordine è ricercabile e Kibana aggiorna la query. Il tempo complessivo include acquisizione, attesa, elaborazione, scrittura e refresh.'
      ],
      storage: 'I documenti restano in Elasticsearch. Il browser visualizza i risultati delle query: il grafico non è il database degli ordini.',
      codeTitle: 'Cosa chiede la dashboard · vista concettuale',
      code: 'Indice: ordini\nFiltro: pizzeria = "Centro"\nIntervallo: quello selezionato dall’utente\n\nCOUNT documenti = 2\nSUM totale     = 24.00 + 16.00 = 40.00\n\n#1041 → € 24,00\n#1042 → € 16,00',
      codeNote: 'Il dato precedente da € 24,00 è un’ipotesi dell’esempio. Il laboratorio più sotto è separato e riparte da zero.',
      takeaway: 'Il risultato finale risponde a una domanda utile: quanti ordini ha ricevuto Centro e qual è il loro valore nel periodo?',
      work: 'Prepari la dashboard, i filtri e le aggregazioni. Dimostri il percorso di un ID riconoscibile dalla sorgente al risultato.'
    }
  ];

  const get = id => document.getElementById(id);
  const buttons = Array.from(document.querySelectorAll('[data-journey-step]'));
  let current = 0;

  function showStep(index) {
    current = Math.max(0, Math.min(index, journeySteps.length - 1));
    const step = journeySteps[current];
    const position = `Passaggio ${current + 1} di ${journeySteps.length}`;
    const values = {
      'journey-position': position, 'journey-badge': step.badge,
      'journey-step-title': step.title, 'journey-step-summary': step.summary,
      'journey-from': step.from, 'journey-to': step.to, 'journey-protocol': step.protocol,
      'journey-storage': step.storage, 'journey-code-title': step.codeTitle,
      'journey-code': step.code, 'journey-code-note': step.codeNote,
      'journey-takeaway': step.takeaway, 'journey-work': step.work,
      'journey-announcement': `${position} · ${step.badge}`
    };
    Object.entries(values).forEach(([id, value]) => { get(id).textContent = value; });
    get('journey-actions').replaceChildren(...step.actions.map(text => {
      const li = document.createElement('li');
      li.textContent = text;
      return li;
    }));
    get('journey-detail').style.setProperty('--journey-color', step.color);
    get('journey-dashboard').hidden = current !== journeySteps.length - 1;
    get('journey-prev').disabled = current === 0;
    get('journey-next').textContent = current === journeySteps.length - 1 ? 'Ricomincia' : 'Continua';
    buttons.forEach((button, i) => {
      if (i === current) button.setAttribute('aria-current', 'step');
      else button.removeAttribute('aria-current');
    });
  }

  buttons.forEach(button => button.addEventListener('click', () => showStep(Number(button.dataset.journeyStep))));
  get('journey-prev').addEventListener('click', () => showStep(current - 1));
  get('journey-next').addEventListener('click', () => showStep(current === journeySteps.length - 1 ? 0 : current + 1));
  showStep(0);
})();
