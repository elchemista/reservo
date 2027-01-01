# Reservo · Come aggiungere un database o un tipo di risorsa

[Configurazione](RULES.md) · [Cluster e Fly.io](CLUSTER.md) · [Sottoscrizioni e avvisi](EVENTI.md) · Contratti della prima versione. Vedi le firme in [Reservo.Storage](../lib/reservo/storage.ex).

| Voglio… | Cosa implemento |
|---|---|
| Usare PostgreSQL con il mio repository Ecto | Configuro l'adapter predefinito `Reservo.Storage.Postgres` |
| Salvare e cercare gli stessi dati in MongoDB o DynamoDB | Implemento le cinque funzioni del behaviour `Reservo.Storage` e preparo collezioni e indici |
| Prenotare un'auto descritta da una mia struct | Implemento `@behaviour Reservo.Resource` nella struct o in un modulo dedicato, oppure passo `Reservo.Resource.Input` |
| Aggiungere un filtro come il numero di cabine | Dichiaro un attributo intero del mio catalogo e lo includo nella conversione |

Il [behaviour Elixir](https://hexdocs.pm/elixir/Module.html#module-behaviours) definisce le funzioni che il modulo adapter deve implementare. Il [protocollo](https://hexdocs.pm/elixir/Protocol.html) sceglie la conversione in base al tipo del primo argomento. Una stessa barca può essere salvata in database diversi senza cambiare la sua conversione.

## 1. Configurazione per istanza

Nella cartella `../yat_portale/`, relativa alla radice di Reservo, confrontare [`Yat.AdapterResolver.boats_repository/1`][src-1], [`Yat.Inventory.provider_for/2`][src-2] e [`Yat.AdapterResolverTest · L121`][src-3]. La [mappa locale dei repository](PORTALE.md#persistenza-e-risorse) distingue i contratti dalle implementazioni.

```elixir
# Default
engine = Reservo.new(repo: MyApp.Repo)

# Forma esplicita equivalente
engine = Reservo.new(storage: {Reservo.Storage.Postgres, [repo: MyApp.Repo]})

# Esempio futuro con un adapter fornito dall'applicazione
engine = Reservo.new(storage: {MyApp.MongoStorage, [pool: MyApp.Mongo]})
```

Il chiamante configura il modulo e le opzioni sul server. L'istanza contiene il modulo, la configurazione opaca e l'identità dell'eventuale indice ETS. Due istanze nella stessa BEAM devono poter usare adapter diversi senza condividere tabelle o cursori. L'applicazione avvia i pool ed esegue le migrazioni specifiche del database. Il motore dipende solo dai contratti Elixir. Confinare Ecto, Postgrex, schemi e migrazioni nell'adapter predefinito, con dipendenze opzionali e una prova di compilazione senza driver SQL.

## 2. Un protocollo per le risorse

Per scegliere i campi leggere [`Yat.Fleet.Boat.cast/2`][src-4], [`Yat.Fleet.Boat.normalize_checkin_days/1`][src-5], [`Yat.Fleet.Boat.Extra.normalize_unit/1`][src-6] e [`Yat.Search.Projection.from_boat/1`][src-7]. Per la forma dei dati dopo il caricamento vedere [`Yat.Fleet.Boats.ReadModel.shape/1`][src-8]. Il [behaviour `Reservo.Resource`](RULES.md) legge `capacity/1`, `time_zone/1`, `rules/1` e, se presente, `attributes/1` dalla singola scheda. Si può passare la struct direttamente oppure la coppia `{MyApp.BoatResource, boat}`. L'applicazione sceglie il modulo. Le callback sono pure e vengono chiamate solo al momento della registrazione e della modifica.

Chi già usa il protocollo `Reservo.Bookable` può continuare a restituire la proiezione completa. Per una struct con entrambi i contratti il protocollo ha precedenza. La coppia esplicita usa sempre il behaviour.

```elixir
defimpl Reservo.Bookable, for: MyApp.Boat do
  def to_resource(boat) do
    %Reservo.Resource.Input{
      capacity: boat.max_guests,
      time_zone: boat.port_time_zone,
      rules: %{check_in_time: boat.check_in_time, check_out_time: boat.check_out_time},
      attributes: %{"type" => boat.kind, "cabins" => boat.cabins}
    }
  end
end
```

La libreria fornisce già la conversione identità per `Reservo.Resource.Input`. La conversione estrae solo i campi dichiarati. Evitare un ripiego automatico su `Any` o su tutte le mappe. Nome del cliente, mandato, proprietario, versione e decisioni di accesso restano fuori dall'input.

`register_resource(engine, value, opts)` normalizza e valida l'input, assegna un ID stabile e lo restituisce. Per aggiornare, il chiamante passa separatamente ID, revisione attesa e nuova descrizione. Il protocollo non effettua letture o scritture. Le stesse validazioni valgono per ogni tipo.

## 3. Le cinque funzioni di persistenza

```elixir
defmodule Reservo.Storage do
  @moduledoc "Consistent reads and atomic, versioned writes for Reservo."
  alias Reservo.{Allocation, Booking, Resource}
  alias Reservo.Storage.{Batch, Bundle, ChangeSet, Page, Receipt, Selector, Slice}

  @type store :: term()
  @type reader :: term()
  @type id :: binary()
  @type key ::
          {:resource, id()}
          | {:booking, id()}
          | {:bookings, id(), Reservo.Window.t()}
          | {:block, id()}
          | {:command, caller_id :: id(), command_id :: id()}
  @type entity :: [Booking.t()] | Resource.t() | Booking.t() | Allocation.t() | Receipt.t()
  @type reason ::
          :not_found | :migration_required | :invalid_query | :invalid_cursor | :snapshot_expired
          | :stale_revision | :slot_taken | :hold_expired | :idempotency_conflict
          | :unavailable | :commit_unknown | :transaction_retry | :snapshot_isolation
  @type result(value) :: {:ok, value} | {:error, reason()}

  @doc "Runs related reads against one consistent view and releases it on exit."
  @callback snapshot(store(), (reader() -> result(a))) :: result(a) when a: var

  @doc "Reads one record by its typed key."
  @callback fetch(reader(), key()) :: result(entity())

  @doc "Returns a bounded, ordered page of candidate IDs and revisions."
  @callback scan(reader(), Selector.t(), Page.t()) :: result(Batch.t())

  @doc "Loads the data needed for a batch of resources over a time interval."
  @callback load(reader(), [id()], Slice.t()) :: result([Bundle.t()])

  @doc "Atomically persists validated changes if the expected revisions still match."
  @callback commit(store(), ChangeSet.t()) :: result(Receipt.t())
end
```

Le sole rappresentazioni specifiche del driver sono `store` e `reader`. `store` contiene le opzioni dell'istanza. `reader` è valido esclusivamente dentro la funzione passata a `snapshot`. Tutti gli altri tipi appartengono alla libreria. `ChangeSet` è un elenco tipizzato di modifiche di Reservo, indipendente da `Ecto.Changeset`.

Ogni adapter dichiara `@behaviour Reservo.Storage` e marca le cinque funzioni con `@impl true`. La scelta del modulo avviene una volta per istanza. Per esempio, una lettura per ID nel motore si riduce a queste chiamate.

```elixir
{adapter, store} = engine.storage

adapter.snapshot(store, fn reader ->
  adapter.fetch(reader, {:booking, booking_id})
end)
```

| Funzione | Perché è necessaria | Errore da evitare |
|---|---|---|
| `snapshot/2` | Vedere gli stessi dati fra scansione, carico e lettura delle revisioni | Abbinare una tariffa nuova a un calendario vecchio |
| `fetch/2` | Leggere per ID un singolo ordine o il risultato di un tentativo precedente | Caricare il calendario per ritrovare una prenotazione |
| `scan/3` | Usare gli indici nativi per selezionare solo ID e revisioni | Scaricare ogni documento per un filtro sulla capacità |
| `load/3` | Leggere in blocco i dati dei candidati e solo per il periodo utile | Eseguire una query per risorsa o duplicare per ogni listino tutti gli intervalli |
| `commit/2` | Salvare tutte le modifiche correlate o nessuna | Lasciare un ordine senza occupazione o perdere la data originale durante uno spostamento |

### Riferimenti per le cinque callback

| Contratto Reservo | Da leggere in `yat_portale` | Differenza da implementare |
|---|---|---|
| `snapshot/2` | [`Yat.Fleet.Boats.Loader.load_stream/2`][src-9], [`YatWeb.BookingStreamTest · L21`][src-10] | Il portale mostra chi consuma il cursore. Aggiungere una vista coerente che comprenda tutte le letture del lotto |
| `fetch/2` | [`Yat.Boats.Repository.fetch_document/1`][src-11] (callback), [`Yat.Boats.Repositories.Mongo.fetch_document/1`][src-12], [`Yat.Bookings.fetch/1`][src-13] | Esporre chiavi tipizzate ed esiti comuni, inclusa la ricevuta del comando |
| `scan/3` | [`Yat.Boats.Repositories.Mongo.find_all/2`][src-14], [`Yat.Search.QueryEngine.select_chunked/2`][src-15] (priv.), [`Yat.SearchProjection.Repositories.ETS.take_next/3`][src-16] | Estrarre coppie ID e revisione con selezione autorizzata e cursore limitato allo snapshot |
| `load/3` | [`Yat.Bookings.Repositories.Mongo.preload_booking/4`][src-17], [`Yat.Search.Store.page/2`][src-18], [`Yat.SearchProjection.Repositories.ETS.page/2`][src-19] | Caricare risorse, listini e intervalli per gruppi di ID. Evitare di replicare la lettura del singolo dettaglio in ciclo |
| `commit/2` | [`Yat.Bookings.Repository.transition/4`][src-20] (callback), [`Yat.Bookings.Repositories.Mongo.transition/4`][src-21], [`Yat.Fleet.Sync.Policy.sanitize_patch/2`][src-22] | Estendere il controllo dello stato al confronto delle revisioni e alla scrittura atomica di occupazioni, ordine, ricevuta ed eventi |

### Formato di lettura

- **Chiavi.** ID canonici binari stabili, revisioni intere crescenti, istanti UTC con precisione dichiarata e importi interi in unità minime. L'adapter converte i formati del driver senza perdere precisione. `fetch` restituisce `{:error, :not_found}` per una chiave assente. Un guasto restituisce un errore distinto.
- **Selector.** La ricerca contiene coppie risorsa/listino, capacità minima, predicati tipizzati e un eventuale filtro `hours`. Questo filtro può essere una richiesta con uno o due orari locali o un intervallo esatto da convertire nel fuso della risorsa. Con date flessibili vale `nil`. L'adapter può lasciare al motore il controllo degli orari. Deve conservare tutti i candidati compatibili, inclusi orari liberi e deroghe stagionali. PostgreSQL registra il fuso e gli orari possibili in microsecondi dalla mezzanotte locale. Un indice GIN parziale sulle righe attive accelera il confronto degli orari locali. Il valore `-1` indica orario libero.
- **Inventario.** La scansione per ETS include anche ID e revisioni delle risorse disattivate o prive di listino. L'indice conserva solo ID, revisione e fuso per le schede escluse dalla [finestra configurata](RULES.md#choose-a-window-for-ets). Gli orari chiesti dall'utente incidono solo sulla ricerca.
- **Page e Batch.** `Page` porta limite positivo e cursore inizialmente nullo. `Batch` restituisce una lista di `{resource_id, revision}` senza duplicati in ordine stabile di ID e un cursore successivo o `nil`. Il cursore dell'adapter vale solo per quel lettore e selettore. Il cursore pubblico dei risultati appartiene al motore. È opaco e temporaneo. Usa JSON con valori scalari e una firma dei risultati e delle revisioni. Un aggiornamento estraneo ai risultati non lo invalida. Se una pagina restituisce `:invalid_cursor`, ricominciare dalla prima pagina con la selezione autorizzata aggiornata.
- **Slice e Bundle.** `Slice` specifica finestra, listini ammessi e dati richiesti. Per ogni ID, `Bundle` contiene la risorsa, la revisione, le versioni di tariffa pertinenti e le occupazioni attive che intersecano la finestra, comprese quelle iniziate prima. Includere il margine necessario per preparazione e riassetto. Con `selection: []` si possono omettere i listini. Con `allocations?: false` si può omettere il calendario, per esempio durante la modifica di una tariffa. Se la copertura è insufficiente, ampliare la lettura prima di decidere. Una risorsa senza occupazioni ha una lista vuota. Una risposta incompleta è un errore.
- **Snapshot.** Restituire direttamente il risultato della funzione e liberare il lettore anche su errore o eccezione. In caso di scadenza interrompere la scansione e scartare l'intera generazione incompleta. Nessun cursore nativo deve uscire dal lettore.

### Esempio di query portabile

Cerchiamo risorse attive con almeno otto posti e due cabine, partenza da Sorrento e totale entro 2.000 €. La selezione contiene `{R1, L1}` e `{R2, L2}`. La coppia `{R1, L2}` rimane esclusa anche se entrambi gli ID compaiono nella selezione.

| Passo | Adapter PostgreSQL | Possibile adapter MongoDB |
|---|---|---|
| `scan` | Filtri parametrizzati per stato, capacità e attributi indicizzati. Selezione per coppia e paginazione per ID | Filtro su campi tipizzati con `$gte`, selezione per coppia e proiezione di ID e revisione. Usare `$elemMatch` per i predicati sullo stesso listino incorporato |
| `load` | Leggere i record per lotto di ID e usare l'intersezione fra intervalli | Leggere per lotto con `$in` e filtrare gli intervalli con `start < fine` ed `end > inizio` |
| Motore | Verifica definitiva dei filtri, disponibilità, extra obbligatori, budget e ordinamento | Identico codice Elixir |

Gli attributi ammettono anche liste di stringhe. Per `{:contains_all, tags}` conservare le coppie per cui lo stesso listino contiene tutte le etichette richieste dopo aver unito gli attributi della risorsa e del listino. Le chiavi del listino hanno precedenza. Per le ricerche per sole date la finestra di caricamento include un margine per i fusi orari. Il motore calcola l’intervallo effettivo dopo aver letto la risorsa.

L'adapter può delegare un filtro costoso al motore restituendo un insieme più ampio di candidati **entro la selezione autorizzata**. Deve preservare ogni candidato possibile. Il motore ricontrolla i predicati sulla stessa coppia e considera tutti i lotti necessari prima di paginare. Un campo o un operatore sconosciuto produce `:invalid_query`. Nomi di colonne, percorsi BSON, operatori nativi ed espressioni libere restano sotto il controllo dell'adapter.

## 4. Una scrittura atomica, poche modifiche elementari

Il motore decide cosa cambiare. L'adapter applica un `ChangeSet` che contiene la chiave `{caller_id, command_id}`, l'impronta degli input normalizzati, le revisioni attese, le modifiche e il risultato con gli eventi da conservare. `caller_id` deriva dall'applicazione autenticata. L'impronta comprende operazione, destinatari e condizioni richieste, escludendo valori generati durante il tentativo come l'ora di esecuzione.

| Modifica | Dati e precondizioni |
|---|---|
| `put_resource` | Nuova risorsa se assente, oppure dati e stato aggiornati con revisione attesa |
| `append_rate_plan` | Nuova versione di un listino della risorsa. Conservare quelle già utilizzate |
| `put_booking` | Nuovo ordine se assente, oppure nuova versione con controllo di quella precedente |
| `release` | Rilasciare un'occupazione attiva identificata per ID e risorsa, verificando l'ordine o il blocco di origine |
| `allocate` | Inserire un'occupazione con ID, risorsa, intervallo effettivo e riferimento all'ordine o al blocco |

Confermare produce `put_booking` e `allocate`. Spostare produce `release`, `put_booking` e `allocate` insieme. Cancellare produce `release` e `put_booking`. Un blocco manuale usa solo `allocate`. I comandi pubblici e la validazione delle transizioni restano comuni a tutti gli adapter.

`fetch(reader, {:bookings, resource_id, window})` restituisce solo la versione più recente di ogni pratica sovrapposta. Verificare che non esista una versione successiva anche se tale versione riguarda un'altra risorsa. Una correzione senza cambio di periodo o risorsa salva solo `put_booking` e conserva lo stesso ID di occupazione.

Per le opzioni, `expires_at` è una scadenza reale. Una lettura ignora le occupazioni scadute e una nuova allocazione deve poter prendere il loro posto atomicamente. La conversione di un'opzione richiede che sia ancora valida anche durante la scrittura. Il trascorrere del tempo non emette un evento. Pianificare gli eventuali avvisi nell'applicazione ospite. Le righe di `reservo_bookings` e `reservo_commands` ricevono `inserted_at` dal database.

### Garanzie di commit

1. Controllare l'eventuale ricevuta prima delle revisioni. Stessa chiave e stessa impronta restituiscono la ricevuta originale. Stessa chiave con dati diversi restituisce `:idempotency_conflict`. Una chiave univoca deve coprire anche due tentativi simultanei.
2. Verificare che ogni risorsa toccata abbia una precondizione, inclusa la risorsa di origine durante uno spostamento. Confrontare atomicamente le revisioni con quelle lette. Usare `:absent` per le creazioni. Ogni modifica di calendario, tariffa o risorsa avanza la revisione della risorsa una sola volta per comando.
3. Applicare le modifiche e salvare la ricevuta nella stessa operazione atomica. `Receipt` conserva chiave, impronta, risultato originale, nuove revisioni ed [eventi tipizzati](EVENTI.md). Aggiungere al ritorno l'indicatore transitorio `replayed?` per distinguere una ricevuta recuperata da una appena creata. Mantenere invariati gli ID degli eventi anche in caso di concorrenza. Un errore annulla anche il rilascio, l'avanzamento delle revisioni e l'eventuale prenotazione della chiave.
4. Se la revisione è cambiata, restituire `:stale_revision`. Su un comando autonomo Reservo riparte da una lettura corrente, rivaluta le regole e usa al massimo 12 tentativi. I retry usano un ritardo casuale crescente fino a 24 ms per distribuire la contesa. Dopo due conflitti, `Registry.lock/3` serializza i singoli tentativi successivi per istanza e insieme di risorse sul nodo locale. Il lock viene rilasciato prima di attendere o pubblicare eventi. La registrazione con ID esplicito già occupato restituisce `:already_exists` al primo conflitto. Se il chiamante ha già aperto una transazione, il retry spetta al chiamante e riparte dall'intera transazione. Una modifica della versione richiesta esplicitamente dall'utente produce `:stale_version`. Una seconda prenotazione incompatibile produce `:slot_taken`.
5. Se la connessione cade durante il commit, restituire `:commit_unknown` e recuperare la ricevuta con la stessa chiave. Mantenere quella chiave anche per un nuovo tentativo. L'indice ETS legge solo dati confermati e resta ricostruibile dal database.

**Caso limite.** Due operatori leggono la risorsa R alla revisione 12 e scelgono la stessa fascia. Il primo commit passa da 12 a 13. Il secondo fallisce il confronto, rilegge la revisione 13 e trova la fascia occupata. Se la seconda richiesta riguarda un orario compatibile, può invece riuscire dopo la nuova verifica.

### Come garantire lo stesso risultato su database diversi

**PostgreSQL, predefinito.** Leggere da una vista coerente. Nella transazione di scrittura aggiornare le righe delle risorse in ordine stabile con controllo della revisione. Aggiungere una chiave univoca per i comandi e un [vincolo di esclusione sugli intervalli](https://www.postgresql.org/docs/current/rangetypes.html#RANGETYPES-CONSTRAINT). Tradurre la violazione di quel vincolo in `:slot_taken`. Se YAT apre una transazione compatibile sullo stesso repository, partecipare alla transazione dell'applicazione. Un conflitto che richiede il riavvio della transazione esterna deve risalire al chiamante.

**MongoDB, esempio di adapter futuro.** Usare una sessione con letture coerenti. Per collezioni separate, in una [transazione multidocumento](https://www.mongodb.com/docs/manual/core/write-operations-atomicity/) aggiornare per ogni risorsa lo stesso documento con filtro su ID e revisione attesa, controllando il numero di documenti corrispondenti. Inserire poi prenotazione, occupazioni e ricevuta con indice univoco. Due inserimenti su documenti di prenotazione distinti possono altrimenti passare entrambi la verifica iniziale. Gestire i conflitti di scrittura e verificare la [configurazione richiesta per le transazioni](https://www.mongodb.com/docs/manual/core/transactions-production-consideration/). Rifiutare all'avvio una configurazione incapace di rispettare il contratto.

**DynamoDB, esempio di adapter futuro.** Concentrare le scritture dello stesso inventario in una regione. Verificare le occupazioni su una vista coerente e condizionare l’aggiornamento della risorsa alla revisione letta. Ogni modifica del calendario deve avanzarla. Nella stessa [`TransactWriteItems`](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/transaction-apis.html) includere le modifiche a prenotazione e occupazioni e l'inserimento condizionale della ricevuta. Per uno spostamento proteggere entrambe le risorse. Conservare la ricevuta per i retry applicativi anche oltre i 10 minuti di validità del token AWS. Se il comando supera i limiti della transazione, rifiutarlo senza dividerlo in scritture indipendenti.

Una singola istanza usa un solo adapter autorevole per risorse, prezzi, occupazioni e comandi. L'atomicità riguarda questi dati. Un mandato conservato dall'host in PostgreSQL e una prenotazione in un database esterno richiederebbero un coordinamento applicativo distinto. In YAT entrambi restano nello stesso PostgreSQL.

### Eventi e sottoscrizioni

Riferimenti per l'ascolto delle modifiche — [`Yat.Bookings.Repositories.Mongo.watch_status_changes/1`][src-23], [`Yat.Mongo.Utils.watch/3`][src-24] e [`Yat.SearchProjection.BoatWatcher.handle_cast/2`][src-25]. Per invalidare una chiave vedere [`Yat.SearchProjection.Cache.delete/2`][src-26].

La registrazione degli eventi è parte di `commit/2`. La [propagazione tra nodi](CLUSTER.md) si configura sul motore e lascia invariate le cinque callback. Le sottoscrizioni locali sono indipendenti dal driver. Un adapter può anticipare l'aggiornamento dell'indice con un segnale nativo, lasciando a `scan/3` il recupero delle revisioni perse. Non serve aggiungere una callback obbligatoria di ascolto.

Per garantire l'avviso a un titolare offline serve una scrittura persistente nella transazione. YAT usa il proprio repository con l'adapter PostgreSQL e registra anche la consegna nella transazione esterna. Un adapter privo di transazione condivisa può offrire un'outbox atomica con un consumatore dedicato. La conformità alle cinque callback da sola non certifica la consegna esterna. Verificare a parte le [prove sugli eventi](EVENTI.md).

## 5. Prova di conformità per ogni adapter

Riprendere [`Yat.BookingsTest · L86`][src-27] per la normalizzazione degli esiti, [`Yat.Fleet.Sync.PolicyTest · L24`][src-28] per i campi protetti e [`Yat.TestSupport.CountingPricingProvider.quote/2`][src-29] per contare le chiamate. Altri casi nella [mappa dei test](PORTALE.md#test-da-adattare-prima-di-trasferire-codice).

Includere [Reservo.Storage.ContractTest](../lib/reservo/storage/contract_test.ex) in un caso ExUnit. Fornire nel contesto un motore con accesso a uno storage di test dedicato. Le scritture usano processi indipendenti e devono poter eseguire il commit senza condividere una transazione. La suite lascia le risorse create nello storage. Esempi completi per [Memory](../test/reservo/memory_contract_test.exs) e [PostgreSQL](../test/reservo/postgres_test.exs).

```elixir
defmodule MyApp.StorageTest do
  use ExUnit.Case

  setup do
    store = MyApp.TestStore.start!()
    %{engine: Reservo.new(storage: {MyApp.Storage, store})}
  end

  use Reservo.Storage.ContractTest, adapter: MyApp.Storage
end
```

La suite verifica la contesa su una fascia, i retry simultanei, il riuso della chiave con dati diversi, il rollback dopo un rilascio, i trasferimenti e la scadenza degli hold. Verificare anche la durabilità specifica del database, ad esempio dopo una disconnessione durante il commit. Tutte le prove devono funzionare con `cluster: :local`.

- [ ] Registrare una barca e un'auto con lo stesso adapter. Verificare che dati privati e campi imprevisti rimangano fuori dalla persistenza.
- [ ] Cambiare i dati fra due lotti. Lo snapshot corrente resta coerente, quello successivo vede la modifica. Un errore libera lettore e connessione.
- [ ] Provare coppie incrociate, selezione vuota, due listini sulla stessa risorsa, ID stabili, più pagine e cursore invalido. Confrontare il risultato finale con la ricerca ETS.
- [ ] Provare una fascia occupata a cavallo della finestra, due fasce adiacenti e un riassetto. Controllare che il numero di letture cresca con i lotti.
- [ ] Inviare in parallelo due conferme distinte per la stessa risorsa e fascia. Deve esistere una sola occupazione attiva.
- [ ] Ripetere lo stesso comando in parallelo e dopo una risposta persa. Verificare una sola ricevuta, gli stessi ID evento e un solo incremento della revisione. Cambiare i parametri e aspettarsi `:idempotency_conflict`.
- [ ] Forzare un errore fra rilascio e nuova occupazione. L'ordine originale, entrambi i calendari e le revisioni rimangono invariati.
- [ ] Modificare un listino, disattivare una risorsa, perdere un avviso e riavviare l'indice. A parità di dati confermati, ETS e database restituiscono le stesse opzioni.

Prima di ampliare il behaviour misurare il costo di `scan` e `load`. Eventuali notifiche native servono ad anticipare una ricarica. La correttezza deve restare verificabile con le cinque primitive anche senza un canale di eventi.

[src-1]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/adapter_resolver.ex#L11
[src-2]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/inventory.ex#L16
[src-3]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/adapter_resolver_test.exs#L121
[src-4]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat.ex#L240
[src-5]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat.ex#L295
[src-6]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat_extra.ex#L101
[src-7]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/projection.ex#L30
[src-8]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/read_model.ex#L12
[src-9]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/loader.ex#L29
[src-10]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/booking_stream_test.exs#L21
[src-11]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repository.ex#L13
[src-12]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repositories/mongo.ex#L44
[src-13]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/bookings.ex#L295
[src-14]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repositories/mongo.ex#L21
[src-15]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/query_engine.ex#L99
[src-16]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/repositories/ets.ex#L59
[src-17]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L201
[src-18]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/store.ex#L15
[src-19]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/repositories/ets.ex#L27
[src-20]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repository.ex#L20
[src-21]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L109
[src-22]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/policy.ex#L129
[src-23]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L243
[src-24]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/utils/mongo_utils.ex#L72
[src-25]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/boat_watcher.ex#L38
[src-26]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/cache.ex#L50
[src-27]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/bookings_test.exs#L86
[src-28]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/fleet/sync/policy_test.exs#L24
[src-29]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/support/counting_pricing_provider.ex#L6
