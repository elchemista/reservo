# Meccanismi da recuperare da yat_portale

[Configurazione](RULES.md) · [Eventi e avvisi](EVENTI.md) · [Storage](STORAGE.md)

Analisi del codice e dei test del 31 dicembre 2026. I percorsi di questa pagina sono relativi a `yat_portale`. Servono per ritrovare le implementazioni originali durante lo sviluppo. Reservo deve funzionare anche quando il portale è assente.

## Come trovare il codice

**In locale** aprire `../yat_portale/` dalla radice di Reservo e aggiungere il percorso riportato sotto ogni modulo. Dai file in `reservo/docs/` il prefisso è `../../yat_portale/`. Per esempio, `../yat_portale/lib/yat/fleet/prices/bitmap.ex` contiene il calcolo del prezzo a partire dai codici giornalieri.

**Su GitHub** i collegamenti aprono la definizione esatta nella [revisione `dedc865a2c` del portale](https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/tree/dedc865a2c2339ea15a88802d82b6ac4ce013307), ramo `feat/sea-redesign`. Il remoto si chiama `yat`. Il clone locale di riferimento è `yat_portale`, distinto dal gestionale `../yat/`. Serve accesso al repository per aprire i collegamenti remoti.

`/2` indica due argomenti. La dicitura “priv.” identifica una funzione interna da studiare nel suo modulo. Le callback descrivono contratti. I collegamenti `L…` portano ai singoli casi di test. Per ritrovare una funzione dopo modifiche al portale usare il nome del modulo e della funzione.

[Persistenza](#persistenza-e-risorse) · [Eventi](#dove-nasce-un-cambiamento) · [Calendario e prezzi](#prenotazioni-calendario-e-prezzi) · [Ricerca ed ETS](#ricerca-indice-e-lavoro-in-background) · [Prove](#test-da-adattare-prima-di-trasferire-codice)

## Persistenza e risorse

| Modulo e file in `yat_portale` | Punto di partenza per Reservo |
|---|---|
| [`Yat.Application.start/2`][src-1]<br>`lib/yat/application.ex`<br>[`Yat.ensure_boats_cache/0`][src-2] · [`reload_boats_cache/0`][src-3]<br>`lib/yat.ex` | Avvio dei processi, caricamento su richiesta e ricarica. Separare i figli facoltativi per indice e sottoscrizioni dai servizi web |
| [`Yat.AdapterResolver.boats_repository/1`][src-4] · [`bookings_repository/1`][src-5] · [`search_projection_repository/1`][src-6]<br>`lib/yat/adapter_resolver.ex`<br>[`Yat.Inventory.provider_for/2`][src-7]<br>`lib/yat/inventory.ex`<br>[`Yat.Inventory.Provider.get_boat/1`][src-8] (callback)<br>`lib/yat/inventory/provider.ex` | Scelta del modulo e delega. Per Reservo configurare l'adapter sull'istanza. Tenere separati tipo di risorsa e database |
| [`Yat.Fleet.Boat.cast/2`][src-9] · [`normalize_checkin_days/1`][src-10]<br>`lib/yat/fleet/boat/boat.ex`<br>[`Yat.Fleet.Boat.Extra.normalize_unit/1`][src-11] · [`cast/1`][src-12]<br>`lib/yat/fleet/boat/boat_extra.ex` | Campi prenotabili, normalizzazione dei giorni ammessi e unità degli extra. Estrarre solo i dati che servono al protocollo `Bookable` |
| [`Yat.Booking.cast/2`][src-13]<br>`lib/yat/bookings/booking.ex`<br>[`Yat.Booking.Dates.cast/1`][src-14]<br>`lib/yat/bookings/dates.ex`<br>[`Yat.Booking.Price.cast/2`][src-15]<br>`lib/yat/bookings/price.ex` | Esaminare i dati dell'ordine, le date e la copia del prezzo. Convertire nel formato di Reservo prima di validare |
| [`Yat.Boats.Repository.find_all/2`][src-16] (callback) · [`fetch_document/1`][src-17] (callback)<br>`lib/yat/boats/repository.ex`<br>[`Yat.Boats.Repositories.Mongo.find_all/2`][src-18] · [`fetch_details/2`][src-19] · [`fetch_document/1`][src-20]<br>`lib/yat/boats/repositories/mongo.ex` | Confrontare interfaccia e query native su risorse con proiezione dei soli campi utili. Modellare `fetch` e `scan` senza esporre tipi BSON |
| [`Yat.Bookings.Repository.transition/4`][src-21] (callback) · [`preload_booking/4`][src-22] (callback)<br>`lib/yat/bookings/repository.ex`<br>[`Yat.Bookings.Repositories.Mongo.transition/4`][src-23] · [`watch_status_changes/1`][src-24] · [`normalize_change_event/1`][src-25] (priv.) · [`preload_booking/4`][src-26]<br>`lib/yat/bookings/repositories/mongo.ex` | Studiare transizione condizionata dallo stato e letture con dati correlati. Costruire in Reservo la garanzia atomica fra ordine, occupazioni, revisioni e ricevuta |
| [`Yat.SearchProjection.Repository.lookup/2`][src-27] (callback) · [`page/2`][src-28] (callback)<br>`lib/yat/search_projection/repository.ex`<br>[`Yat.SearchProjection.Repositories.ETS.page/2`][src-29] · [`take_next/3`][src-30]<br>`lib/yat/search_projection/repositories/ets.ex`<br>[`Yat.Search.Store.page/2`][src-31]<br>`lib/yat/search/store.ex` | Seguire il percorso dalla facciata al repository di lettura. Adattare le letture per lotto senza esporre la tabella ETS |
| [`Yat.PriceCalendar.Repository.calculate/4`][src-32] (callback) · [`find/2`][src-33] (callback)<br>`lib/yat/price_calendar/repository.ex`<br>[`Yat.PriceCalendar.Repositories.Native.calculate/4`][src-34] · [`find/2`][src-35]<br>`lib/yat/price_calendar/repositories/native.ex`<br>[`Yat.Pricing.range_price/4`][src-36] · [`provider_for_boat/2`][src-37]<br>`lib/yat/pricing.ex`<br>[`Yat.Pricing.Provider.quote/2`][src-38] (callback) · [`preview_price/2`][src-39] (callback)<br>`lib/yat/pricing/provider.ex`<br>[`Yat.Pricing.Providers.Native.quote/2`][src-40]<br>`lib/yat/pricing/providers/native.ex` | Seguire la delega fra anteprima, tariffa e calendario. Il calcolo puro rimane condiviso fra gli adapter |

**Da progettare in Reservo.** Lo snapshot coerente su più lotti, il commit atomico dell'intero comando, il vincolo PostgreSQL, il protocollo generico e la consegna persistente descritti nel piano non hanno un equivalente completo in questi moduli. Vedi la [mappa delle cinque callback](STORAGE.md#riferimenti-per-le-cinque-callback).

## Dove nasce un cambiamento

| Percorso osservato | Cosa conservare | Cosa cambiare |
|---|---|---|
| [`Yat.SearchProjection.BoatWatcher.handle_cast/2`][src-41] · [`start_watch/1`][src-42] (priv.)<br>`lib/yat/search_projection/boat_watcher.ex`<br>[`Yat.Fleet.Boats.watch/0`][src-43] · [`insert/1`][src-44] · [`load/0`][src-45]<br>`lib/yat/fleet/boats.ex`<br>[`Yat.Fleet.Boats.Projector.project_change_document/1`][src-46] · [`key_for/1`][src-47]<br>`lib/yat/fleet/boats/projector.ex` | Un cambiamento della risorsa aggiorna la proiezione interessata | Una revisione stabile e il calcolo delle vecchie e nuove chiavi coprono anche cambi di attributo e rimozioni. Riconciliare al riavvio |
| [`Yat.Bookings.BookingWatcher.ensure_watching/1`][src-48] · [`handle_info/2`][src-49]<br>`lib/yat/bookings/booking_watcher.ex`<br>[`Yat.Bookings.get_for_scope/3`][src-50] · [`watch/0`][src-51] · [`fetch/1`][src-52] · [`transition/4`][src-53]<br>`lib/yat/bookings/bookings.ex`<br>[`Yat.Bookings.Repositories.Mongo.transition/4`][src-23] · [`watch_status_changes/1`][src-24] · [`normalize_change_event/1`][src-25] (priv.) · [`preload_booking/4`][src-26]<br>`lib/yat/bookings/repositories/mongo.ex` | Osservatore supervisionato, monitoraggio della connessione e ripartenza | Generare eventi espliciti da tutte le operazioni. Il filtro del portale richiede `updateDescription.updatedFields.status` anche per gli inserimenti. Una creazione diretta o uno spostamento a stato invariato può sfuggire |
| [`Yat.Notifier.new_event/1`][src-54] · [`deliver_event/1`][src-55] (priv.)<br>`lib/yat/notifier/notifier.ex` | Separare il lavoro di consegna dal processo che prenota | Oggi il ramo di accettazione tenta di aggiornare la disponibilità, preparare il checkout e avvisare il cliente. La coda è in memoria. Portare l'occupazione nella transazione e rendere persistente il lavoro di consegna |
| [`Yat.Bookings.CreateBookingService.create/1`][src-56] · [`create_booking/1`][src-57] (priv.)<br>`lib/yat/bookings/create_booking_service.ex`<br>[`Yat.Payments.complete_booking_fee_payment/2`][src-58] (priv.) · [`maybe_send_new_booking_notification/1`][src-59] (priv.)<br>`lib/yat/payments/payments.ex`<br>[`Yat.Emails.send_new_booking/1`][src-60] · [`send_booking_accepted/1`][src-61]<br>`lib/yat/emails/emails.ex` | Riferimenti a titolare e risorsa, messaggi distinti per richiesta e conferma, lingua e collegamento alla pratica | L'invio di `send_new_booking/1` al titolare è collegato al completamento della commissione iniziale e riguarda una richiesta. In YAT avvisare il titolare per ogni prenotazione confermata, anche senza checkout |
| [`YatWeb.MessagesLive.handle_selected_chat/2`][src-62] (priv.) · [`subscribe/2`][src-63] (priv.) · [`unsubscribe/1`][src-64] (priv.)<br>`lib/yat_web/live/messages/messages_live.ex`<br>[`YatWeb.RequestsLive.authorized_action/3`][src-65] (priv.) · [`handle_info/2`][src-66] · [`maybe_stream_insert_request/2`][src-67] (priv.)<br>`lib/yat_web/live/requests/requests_live.ex` | Autorizzazione prima della sottoscrizione alla chat, cambio di argomento, aggiornamento di una singola riga | La lista richieste usa stream e aggiorna le azioni locali. Il suo `handle_info/2` ignora gli altri messaggi. Aggiungere in YAT la ricezione dei cambiamenti degli altri operatori |
| [`Yat.Messages.authorize_conversation/2`][src-68]<br>`lib/yat/messages/messages.ex` | Controllare i partecipanti prima di aprire una conversazione | In YAT verificare appartenenza e diritti sulla singola pratica prima dell'iscrizione e di ogni rilettura |

**Incompatibilità riprodotta in isolamento.** Con un documento sintetico di accettazione, [`Yat.Bookings.Repositories.Mongo.normalize_change_event/1`][src-25] (priv.) e [`Yat.Mongo.Utils.keys_to_atoms/1`][src-69] producono `:date` e `:status`. La clausola di [`Yat.Notifier.deliver_event/1`][src-55] (priv.) richiede `"date"` e `"status"`. La mappa originale corrisponde alla clausola e quella normalizzata fallisce. In Reservo verificare il percorso completo di serializzazione, lettura e consumo di ogni evento, incluso un evento con una versione sconosciuta.

## Prenotazioni, calendario e prezzi

| Riferimento | Adattamento proposto | Prova |
|---|---|---|
| [`Yat.Bookings.StatusMachine.command/2`][src-70] · [`valid_transition?/2`][src-71]<br>`lib/yat/bookings/status_machine.ex`<br>[`Yat.Bookings.StatusService.transition/4`][src-72]<br>`lib/yat/bookings/status_service.ex` | Una funzione pura decide le transizioni. Un esecutore applica le modifiche con la versione attesa. Ruoli, richieste e incassi restano nell'host | Una prenotazione annullata rifiuta lo spostamento. L'archiviazione in una vista personale lascia invariata l'occupazione |
| [`Yat.Fleet.Availability.split_by_year/2`][src-73] · [`unavailable_dates/1`][src-74]<br>`lib/yat/fleet/availability/availability.ex`<br>[`Yat.Fleet.Availability.Bitmap.encode/2`][src-75] · [`available_between?/3`][src-76]<br>`lib/yat/fleet/availability/bitmap.ex` | Suddivisione per anno e intervalli compatti. Ricostruire i soli segmenti toccati a partire dalle occupazioni attive | Cancellare una mattina conserva ogni impegno del pomeriggio. Una maschera corrotta richiede verifica |
| [`Yat.Search.BoatCalendar.disabled_dates_json/2`][src-77]<br>`lib/yat/search/boat_calendar.ex`<br>[`Yat.Utils.Calendar.build/1`][src-78]<br>`lib/yat/utils/calendar.ex` | Restituire finestre e motivi strutturati per il periodo richiesto. JSON, colori, mesi e nomi dei giorni spettano alla vista | Un giorno parzialmente libero offre gli orari utili. Un prezzo mancante lascia visibile la disponibilità fisica |
| [`Yat.Fleet.Prices.add_price/2`][src-79] · [`calculate/4`][src-80]<br>`lib/yat/fleet/prices/prices.ex`<br>[`Yat.Fleet.Prices.Bitmap.price/4`][src-81] · [`day_and_week_price/3`][src-82]<br>`lib/yat/fleet/prices/bitmap.ex` | Riutilizzare i codici delle fasce equivalenti nello stesso dizionario. Confrontare le condizioni effettive fra anni diversi | Due periodi con la stessa tariffa riusano il codice. Lo stesso byte in dizionari diversi può rappresentare prezzi diversi |
| [`Yat.Pricing.QuoteService.local_listing_status/3`][src-83] · [`calculate_total/5`][src-84] · [`quote_boat/3`][src-85]<br>`lib/yat/pricing/quote_service.ex`<br>[`Yat.Pricing.Quote`][src-86]<br>`lib/yat/pricing/quote.ex` | Anteprima, totale per periodo e voci obbligatorie usano un solo calcolo. Rendere esplicite unità e copertura | L'anteprima giornaliera resta separata dal totale. Prezzo assente e risorsa occupata producono esiti distinti |
| [`Yat.Fleet.Availability.Convert.normalise/1`][src-87]<br>`lib/yat/fleet/availability/convert.ex`<br>[`Yat.Fleet.Prices.Convert.normalise/1`][src-88]<br>`lib/yat/fleet/prices/convert.ex` | Normalizzare i formati di calendario e listino all'ingresso | Input equivalenti producono lo stesso calendario. Campi corrotti restano distinguibili da giorni liberi |

## Ricerca, indice e lavoro in background

| Riferimento | Adattamento proposto | Prova |
|---|---|---|
| [`Yat.SearchProjection.Loader.ensure_loaded/1`][src-89] · [`reload/1`][src-90] · [`start_refresh/1`][src-91] (priv.) · [`refresh_projection/0`][src-92] (priv.) · [`finish_refresh/2`][src-93] (priv.)<br>`lib/yat/search_projection/loader.ex`<br>[`Yat.Fleet.Boats.Loader.load_stream/2`][src-94] · [`process_chunk/4`][src-95] (priv.)<br>`lib/yat/fleet/boats/loader.ex` | Ricariche simultanee accorpate, stato interrogabile, lotti e concorrenza limitata. Leggere nello snapshot e passare ai task solo dati già caricati. Il proprietario ETS applica i risultati | Dieci richieste di ricarica condividono un lavoro. Se il worker fallisce, la generazione precedente resta leggibile entro la soglia di freschezza |
| [`Yat.Fleet.Boats.ReadModel.shape/1`][src-96] · [`from_change_document/1`][src-97]<br>`lib/yat/fleet/boats/read_model.ex`<br>[`Yat.Mongo.Utils.keys_to_atoms/1`][src-69] · [`compact_binaries/1`][src-98] · [`watch/3`][src-99]<br>`lib/yat/utils/mongo_utils.ex` | Normalizzazione comune per caricamento e aggiornamento. Conservare solo i campi utili e misurare la memoria trattenuta dai piccoli segmenti binari | Lo stesso record caricato da zero o aggiornato produce la stessa proiezione. Foto, link e dati personali restano fuori |
| [`Yat.Indexing.ETS.create_table/3`][src-100] · [`exists?/2`][src-101]<br>`lib/yat/indexing/ets.ex`<br>[`Yat.Search.Projection.from_boat/1`][src-102]<br>`lib/yat/search/projection.ex`<br>[`Yat.Search.QueryEngine.paginate_many/3`][src-103] · [`select_chunked/2`][src-104] (priv.)<br>`lib/yat/search/query_engine.ex`<br>[`Yat.Search.FilterPipeline.apply/2`][src-105] · [`sort_results/2`][src-106] (priv.)<br>`lib/yat/search/filter_pipeline.ex` | Ricerca per chiave, filtri su proiezioni leggere e lettura a lotti. Aggiungere `any_available?` con arresto al primo risultato che supera tutti i controlli | Una chiave esistente con capienza insufficiente, data occupata o budget superato restituisce falso |
| [`Yat.Search.EmptyStateSuggestionsService.build/5`][src-107] · [`date_options/7`][src-108] (priv.)<br>`lib/yat/search/services/empty_state_suggestions_service.ex` | Cercare date alternative entro una tolleranza esplicita, mantenere durata, budget e capienza. Riutilizzare i dati di un solo periodo ampliato. Lasciare all'host la scelta dei porti vicini | Con date flessibili proporre al massimo il numero richiesto di finestre distinte. Con date rigide mantenere la ricerca originale |
| [`Yat.Fleet.Sync.Coordinator.trigger/2`][src-109] · [`last_results/0`][src-110]<br>`lib/yat/fleet/sync/coordinator.ex`<br>[`Yat.Fleet.SyncFailures.record_failure/4`][src-111] · [`due_scopes/2`][src-112]<br>`lib/yat/fleet/sync_failures.ex`<br>[`Yat.Fleet.Sync.Monitor.health_stats/0`][src-113] · [`handle_event/4`][src-114]<br>`lib/yat/fleet/sync/monitor.ex` | Un lavoro attivo per indice, ultimo esito e ripresa limitata alle risorse fallite. Riprendere le idee OTP senza importare la pipeline del fornitore | Un lotto fallito non fa avanzare la revisione pubblicata. Una disconnessione ripetuta attiva ritardi crescenti con variazione casuale |
| [`Yat.Fleet.Sync.Policy.sanitize_patch/2`][src-115] · [`sanitize_unset/2`][src-116]<br>`lib/yat/fleet/sync/policy.ex`<br>[`Yat.Fleet.Sync.BoatPatch`][src-117]<br>`lib/yat/fleet/sync/boat_patch.ex` | Consentire campi espliciti per operazione. Distinguere campo assente e cancellazione esplicita | Un aggiornamento tariffario conserva capienza, blocchi e prenotazioni. Un campo inatteso viene rifiutato |
| [`Yat.Telemetry.span/3`][src-118]<br>`lib/yat/telemetry.ex` | Misurare durata, esito ed eccezioni di ricerca, scrittura, aggiornamento e consegna. L'applicazione sceglie dove raccogliere le misure | Registrare numero di lotti, candidati, revisioni in ritardo, conflitti e tentativi. Evitare contenuti dei messaggi e dati personali |
| [`YatWeb.SearchListLive.update/2`][src-119] · [`handle_async/3`][src-120]<br>`lib/yat_web/live/search/search_list_live.ex` | Recuperare in YAT la cancellazione delle ricerche superate e il controllo dell'ID richiesta prima di mostrare i prezzi | Un risultato lento della ricerca precedente non ripopola la nuova pagina |
| [`Yat.Search.SearchService.has_results?/3`][src-121] · [`verify_selected_dates/4`][src-122] · [`attach_list_prices/3`][src-123] · [`paginate_many/3`][src-124]<br>`lib/yat/search/services/search_service.ex` | Distingue la presenza di alternative, il controllo del periodo e l'arricchimento dei risultati | Verificare che scheda, pagina di ricerca e conferma usino le stesse regole |
| [`Yat.SearchProjection.Cache.insert/3`][src-125] · [`delete/2`][src-126]<br>`lib/yat/search_projection/cache.ex`<br>[`Yat.Fleet.Sync.Supervisor.init/1`][src-127]<br>`lib/yat/fleet/sync/supervisor.ex` | Individuare le scritture ETS e il confine fra coordinatore, monitor e task supervisionati | Un errore del worker lascia l'indice leggibile. Nessuna dipendenza dal fornitore originario |

## Test da adattare prima di trasferire codice

| Percorsi | Cosa verificare |
|---|---|
| [`Yat.Bookings.StatusMachineTest · L12`][src-128] · [`L34`][src-129]<br>`test/yat/bookings/status_machine_test.exs`<br>[`Yat.Bookings.StatusServiceTest · L6`][src-130] · [`L35`][src-131]<br>`test/yat/bookings/status_service_test.exs` | Transizioni ammesse ed esecutore chiamato soltanto per operazioni valide |
| [`Yat.PricesTest · L60`][src-132] · [`L75`][src-133]<br>`test/price_test.exs`<br>[`Yat.Pricing.QuoteServiceTest · L22`][src-134] · [`L216`][src-135]<br>`test/yat/pricing/quote_service_test.exs`<br>[`Yat.Search.BoatCalendarTest · L8`][src-136]<br>`test/yat/search/boat_calendar_test.exs` | Codici riusati, cambio anno, durata, extra, giornate da quotare e intervalli occupati |
| [`Yat.ETSTest · L116`][src-137] · [`L142`][src-138]<br>`test/yat/indexing/ets_test.exs`<br>[`Yat.Search.FilterPipelineTest · L151`][src-139] · [`L209`][src-140]<br>`test/yat/search/filter_pipeline_test.exs`<br>[`Yat.Search.EmptyStateSuggestionsServiceTest · L86`][src-141]<br>`test/yat/search/services/empty_state_suggestions_service_test.exs` | Filtri composti, date alternative e coerenza con il calendario |
| [`Yat.SearchProjection.LoaderTest · L21`][src-142] · [`L43`][src-143]<br>`test/yat/search_projection/loader_test.exs`<br>[`Yat.Fleet.Boats.LoaderTest · L22`][src-144]<br>`test/yat/fleet/boats/loader_test.exs`<br>[`Yat.SyncFailuresTest · L39`][src-145] · [`L52`][src-146]<br>`test/yat/sync_failures_test.exs` | Ricarica concorrente, morte del worker, recupero e risorse in errore |
| [`Yat.TestSupport.CountingPricingProvider.quote/2`][src-147] · [`preview_price/2`][src-148]<br>`test/support/counting_pricing_provider.ex`<br>[`YatWeb.SearchListLoadingTest · L90`][src-149] · [`L118`][src-150]<br>`test/yat_web/live/search_list_loading_test.exs` | Costruire un adapter di prova che conti le letture e permetta di sospenderle. Verificare assenza di richieste duplicate e scarto dei risultati obsoleti |
| [`Yat.MessagesTest · L138`][src-151]<br>`test/yat/messages_test.exs`<br>[`YatWeb.BookingAuthorizationTest · L42`][src-152] · [`L69`][src-153]<br>`test/yat_web/live/booking_authorization_test.exs`<br>[`YatWeb.BookingStreamTest · L21`][src-154]<br>`test/yat_web/live/booking_stream_test.exs` | Accesso alla singola pratica, sottoscrizione negata a estranei e consumo dei risultati nel task corretto |
| [`Yat.AdapterResolverTest · L73`][src-155] · [`L121`][src-156]<br>`test/yat/adapter_resolver_test.exs`<br>[`Yat.BookingsTest · L75`][src-157] · [`L86`][src-158]<br>`test/yat/bookings/bookings_test.exs` | Selezione dell'adapter, normalizzazione degli esiti e aggiornamento condizionato |
| [`Yat.Fleet.Sync.PolicyTest · L24`][src-159]<br>`test/yat/fleet/sync/policy_test.exs`<br>[`Yat.Search.SearchServiceTest · L47`][src-160] · [`L72`][src-161]<br>`test/yat/search/services/search_service_test.exs` | Protezione dei campi, tariffa assente e coerenza fra lista e scheda |

Questi test vanno integrati con le [prove di consegna e recupero](EVENTI.md). In particolare, un aggiornamento della vista, una revisione ETS pubblicata e una notifica ricevuta dall'armatore sono tre esiti da verificare separatamente.

[src-1]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/application.ex#L19
[src-2]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat.ex#L33
[src-3]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat.ex#L38
[src-4]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/adapter_resolver.ex#L11
[src-5]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/adapter_resolver.ex#L15
[src-6]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/adapter_resolver.ex#L85
[src-7]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/inventory.ex#L16
[src-8]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/inventory/provider.ex#L6
[src-9]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat.ex#L240
[src-10]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat.ex#L295
[src-11]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat_extra.ex#L101
[src-12]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boat/boat_extra.ex#L37
[src-13]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/booking.ex#L61
[src-14]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/dates.ex#L15
[src-15]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/price.ex#L31
[src-16]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repository.ex#L8
[src-17]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repository.ex#L13
[src-18]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repositories/mongo.ex#L21
[src-19]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repositories/mongo.ex#L55
[src-20]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/boats/repositories/mongo.ex#L44
[src-21]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repository.ex#L20
[src-22]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repository.ex#L33
[src-23]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L109
[src-24]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L243
[src-25]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L280
[src-26]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L201
[src-27]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/repository.ex#L6
[src-28]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/repository.ex#L7
[src-29]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/repositories/ets.ex#L27
[src-30]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/repositories/ets.ex#L59
[src-31]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/store.ex#L15
[src-32]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/price_calendar/repository.ex#L6
[src-33]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/price_calendar/repository.ex#L9
[src-34]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/price_calendar/repositories/native.ex#L11
[src-35]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/price_calendar/repositories/native.ex#L16
[src-36]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing.ex#L18
[src-37]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing.ex#L39
[src-38]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/provider.ex#L10
[src-39]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/provider.ex#L13
[src-40]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/providers/native.ex#L11
[src-41]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/boat_watcher.ex#L38
[src-42]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/boat_watcher.ex#L54
[src-43]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats.ex#L216
[src-44]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats.ex#L227
[src-45]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats.ex#L115
[src-46]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/projector.ex#L16
[src-47]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/projector.ex#L33
[src-48]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/booking_watcher.ex#L20
[src-49]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/booking_watcher.ex#L38
[src-50]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/bookings.ex#L124
[src-51]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/bookings.ex#L454
[src-52]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/bookings.ex#L295
[src-53]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/bookings.ex#L384
[src-54]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/notifier/notifier.ex#L54
[src-55]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/notifier/notifier.ex#L137
[src-56]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/create_booking_service.ex#L38
[src-57]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/create_booking_service.ex#L120
[src-58]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/payments/payments.ex#L106
[src-59]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/payments/payments.ex#L260
[src-60]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/emails/emails.ex#L113
[src-61]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/emails/emails.ex#L58
[src-62]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/messages/messages_live.ex#L91
[src-63]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/messages/messages_live.ex#L186
[src-64]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/messages/messages_live.ex#L179
[src-65]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/requests/requests_live.ex#L60
[src-66]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/requests/requests_live.ex#L74
[src-67]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/requests/requests_live.ex#L103
[src-68]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/messages/messages.ex#L172
[src-69]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/utils/mongo_utils.ex#L30
[src-70]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/status_machine.ex#L30
[src-71]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/status_machine.ex#L45
[src-72]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/status_service.ex#L17
[src-73]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/availability/availability.ex#L27
[src-74]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/availability/availability.ex#L277
[src-75]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/availability/bitmap.ex#L24
[src-76]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/availability/bitmap.ex#L94
[src-77]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/boat_calendar.ex#L15
[src-78]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/utils/calendar.ex#L64
[src-79]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/prices/prices.ex#L149
[src-80]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/prices/prices.ex#L263
[src-81]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/prices/bitmap.ex#L54
[src-82]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/prices/bitmap.ex#L106
[src-83]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/quote_service.ex#L107
[src-84]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/quote_service.ex#L124
[src-85]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/quote_service.ex#L19
[src-86]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/pricing/quote.ex#L7
[src-87]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/availability/convert.ex#L31
[src-88]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/prices/convert.ex#L36
[src-89]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/loader.ex#L26
[src-90]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/loader.ex#L38
[src-91]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/loader.ex#L101
[src-92]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/loader.ex#L131
[src-93]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/loader.ex#L117
[src-94]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/loader.ex#L29
[src-95]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/loader.ex#L44
[src-96]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/read_model.ex#L12
[src-97]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/read_model.ex#L30
[src-98]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/utils/mongo_utils.ex#L47
[src-99]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/utils/mongo_utils.ex#L72
[src-100]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/indexing/ets.ex#L19
[src-101]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/indexing/ets.ex#L163
[src-102]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/projection.ex#L30
[src-103]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/query_engine.ex#L14
[src-104]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/query_engine.ex#L99
[src-105]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/filter_pipeline.ex#L15
[src-106]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/filter_pipeline.ex#L300
[src-107]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/services/empty_state_suggestions_service.ex#L25
[src-108]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/services/empty_state_suggestions_service.ex#L131
[src-109]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/coordinator.ex#L21
[src-110]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/coordinator.ex#L52
[src-111]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync_failures.ex#L49
[src-112]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync_failures.ex#L14
[src-113]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/monitor.ex#L20
[src-114]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/monitor.ex#L131
[src-115]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/policy.ex#L129
[src-116]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/policy.ex#L147
[src-117]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/boat_patch.ex#L13
[src-118]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/telemetry.ex#L7
[src-119]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/search/search_list_live.ex#L69
[src-120]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/search/search_list_live.ex#L192
[src-121]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/services/search_service.ex#L48
[src-122]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/services/search_service.ex#L466
[src-123]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/services/search_service.ex#L317
[src-124]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search/services/search_service.ex#L34
[src-125]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/cache.ex#L42
[src-126]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/cache.ex#L50
[src-127]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/sync/supervisor.ex#L11
[src-128]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/status_machine_test.exs#L12
[src-129]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/status_machine_test.exs#L34
[src-130]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/status_service_test.exs#L6
[src-131]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/status_service_test.exs#L35
[src-132]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/price_test.exs#L60
[src-133]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/price_test.exs#L75
[src-134]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/pricing/quote_service_test.exs#L22
[src-135]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/pricing/quote_service_test.exs#L216
[src-136]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search/boat_calendar_test.exs#L8
[src-137]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/indexing/ets_test.exs#L116
[src-138]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/indexing/ets_test.exs#L142
[src-139]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search/filter_pipeline_test.exs#L151
[src-140]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search/filter_pipeline_test.exs#L209
[src-141]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search/services/empty_state_suggestions_service_test.exs#L86
[src-142]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search_projection/loader_test.exs#L21
[src-143]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search_projection/loader_test.exs#L43
[src-144]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/fleet/boats/loader_test.exs#L22
[src-145]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/sync_failures_test.exs#L39
[src-146]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/sync_failures_test.exs#L52
[src-147]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/support/counting_pricing_provider.ex#L6
[src-148]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/support/counting_pricing_provider.ex#L12
[src-149]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/search_list_loading_test.exs#L90
[src-150]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/search_list_loading_test.exs#L118
[src-151]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/messages_test.exs#L138
[src-152]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/booking_authorization_test.exs#L42
[src-153]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/booking_authorization_test.exs#L69
[src-154]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/booking_stream_test.exs#L21
[src-155]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/adapter_resolver_test.exs#L73
[src-156]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/adapter_resolver_test.exs#L121
[src-157]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/bookings_test.exs#L75
[src-158]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/bookings/bookings_test.exs#L86
[src-159]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/fleet/sync/policy_test.exs#L24
[src-160]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search/services/search_service_test.exs#L47
[src-161]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search/services/search_service_test.exs#L72
