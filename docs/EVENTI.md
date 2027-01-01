# Reservo · Sottoscrizioni e avvisi all'armatore

[Configurazione](RULES.md) · [Contratto di persistenza](STORAGE.md) · [Analisi del portale](PORTALE.md)

**Caso di accettazione.** Enzo conferma Stella dalle 10 alle 14. Il calendario aperto dall'armatore si aggiorna. Se l'armatore è offline, al rientro trova l'avviso nella sua casella. L'ordine resta valido anche se il servizio email è irraggiungibile. Un secondo tentativo dello stesso comando restituisce la prenotazione originale e lascia un solo avviso.

| Esigenza | Meccanismo | Garanzia |
|---|---|---|
| Una ricerca o un calendario aperto deve aggiornarsi | Sottoscrizione per risorsa e revisione | Segnale rapido. Alla riconnessione si rilegge lo stato corrente |
| L'indice di un altro nodo deve allinearsi | Invalidazione mirata e confronto periodico delle revisioni | Un segnale perso si recupera dal database |
| L'armatore deve sapere che è arrivata una prenotazione | Evento salvato con l'ordine e avviso persistente dell'applicazione | L'avviso sopravvive alla disconnessione e al riavvio |
| L'armatore ha abilitato anche l'email | Lavoro persistente con tentativi e verifica del destinatario | Esito e tentativi tracciati separatamente dalla prenotazione |

## 1. Un evento per operazione riuscita

**Percorso in `yat_portale`** — [`Yat.Bookings.BookingWatcher.ensure_watching/1`][src-1] avvia [`Yat.Bookings.watch/0`][src-2], che consuma [`Yat.Bookings.Repositories.Mongo.watch_status_changes/1`][src-3] e passa il documento a [`Yat.Notifier.new_event/1`][src-4]. Confrontare [`Yat.Bookings.Repositories.Mongo.normalize_change_event/1`][src-5] (priv.) e [`Yat.Notifier.deliver_event/1`][src-6] (priv.) per il problema delle chiavi. I [percorsi locali](PORTALE.md#dove-nasce-un-cambiamento) partono da `../yat_portale/` rispetto alla radice di Reservo.

Il motore prepara gli eventi nel `ChangeSet`. La stessa chiamata a `Storage.commit/2` salva modifiche e ricevuta con eventi e revisioni definitive. L'adapter conserva gli identificativi in caso di ripetizione. Gli eventi sono descrizioni di ciò che è già accaduto. Soltanto i comandi possono modificare il calendario.

```elixir
%Reservo.Event{
  id: "ev_81",
  schema_version: 1,
  type: :booking_confirmed,
  occurred_at: ~U[2027-07-12 09:00:00Z],
  booking_id: "b_204",
  booking_version: 1,
  changes: [%{resource_id: "r_42", revision: 13, effect: :allocated}]
}
```

Il motore assegna un ID univoco a ogni evento. La chiave del comando rimane distinta. Le date dell'uscita e le condizioni operative si recuperano dalla versione dell'ordine. Omettere nominativi, recapiti, importi, indirizzi di consegna e dati della sessione dall'evento. Salvare tipi e campi con uno schema esplicito, decodificare solo valori ammessi e rifiutare versioni sconosciute.

| Evento | Risorse da aggiornare | Azione dell'applicazione YAT |
|---|---|---|
| `:booking_held` | Risorsa in opzione | Conservare la scadenza per eventuali promemoria. Lo scadere del termine libera lo spazio senza generare un evento |
| `:booking_confirmed` | Ogni risorsa occupata | Avvisare il titolare di ciascuna risorsa, anche per ordini telefonici e vendite dirette del gestore |
| `:booking_rescheduled` | Origine e destinazione, una volta per ID | Stessa barca, un avviso di modifica. Cambio barca, avviso di rilascio al primo titolare e di occupazione al secondo |
| `:booking_cancelled` | Risorse rilasciate | Avvisare i rispettivi titolari della cancellazione |
| `:block_created`, `:block_released` | Calendario interessato | Aggiornare la disponibilità. Un blocco manuale resta distinto da una vendita |
| `:resource_registered`, `:resource_updated`, `:resource_deactivated`, `:resource_activated`, `:rate_plan_changed` | Proiezioni e filtri interessati | Aggiornare ricerca e schede, rimuovendo anche le vecchie chiavi |

Una correzione senza cambio di barca o orari genera `:updated`. Uno spostamento sulla stessa risorsa usa `:moved`. Fra risorse diverse indicare `:released` e `:allocated`. Una richiesta in attesa di approvazione genera un avviso separato in YAT, senza occupazione. Una stima, una ricerca, un conflitto, una transazione annullata o la ricarica di ETS non generano avvisi di prenotazione.

## 2. Sottoscrizione ai cambiamenti

Nella chat del portale, [`YatWeb.MessagesLive.handle_selected_chat/2`][src-7] (priv.) chiama [`Yat.Messages.authorize_conversation/2`][src-8] prima di [`YatWeb.MessagesLive.subscribe/2`][src-9] (priv.). Al cambio di conversazione vedere [`YatWeb.MessagesLive.unsubscribe/1`][src-10] (priv.). Trasferire il ciclo di iscrizione. L'autorizzazione dell'utente resta nell'applicazione.

API per processi Elixir autorizzati dall'applicazione. Le sottoscrizioni restano utilizzabili con ETS disattivato.

```elixir
topic = {:resource, "r_42"}
:ok = Reservo.subscribe(engine, topic)
# Il processo riceve {:reservo, instance_id, {:resource, "r_42"}, 13}
:ok = Reservo.unsubscribe(engine, topic)
```

- Supportare `{:resource, id}` per calendario, regole e tariffe e `{:booking, id}` per la versione dell'ordine. Il messaggio contiene istanza, argomento e revisione. Un osservatore del calendario riceve il solo riferimento della risorsa.
- Usare un [Registry locale di Elixir](https://hexdocs.pm/elixir/Registry.html#module-using-as-a-pubsub) supervisionato e isolare le chiavi per istanza. Rendere idempotente la registrazione dello stesso processo sullo stesso argomento. Rimuovere la sottoscrizione al cambio di risorsa e ripristinarla al riavvio.
- Iscriversi **prima** della lettura iniziale. Scartare revisioni già viste e accorpare quelle ravvicinate tenendo la più alta. Se l'indice è indietro, leggere dal database o attendere la revisione richiesta entro un limite. Ripetere la verifica dei diritti per ogni lettura.
- Il processo che possiede la transazione pubblica solo dopo il commit definitivo. Se Reservo gestisce la transazione può pubblicare direttamente. Quando l'applicazione possiede la transazione usare la modalità differita e consegnare a `Reservo.dispatch(engine, event)` solo eventi confermati. Un esito intermedio resta privato anche se la chiamata interna ha restituito successo.
- La LiveView passa dai contesti autorizzati. Niente sottoscrizioni costruite direttamente da parametri del browser.

### Propagazione tra nodi Elixir

Per impostazione predefinita i segnali restano locali. Per attivare il cluster, aggiungere `{:group, "~> 0.3.2"}` all'applicazione e seguire [la configurazione di avvio e la verifica su due nodi](CLUSTER.md). L'host connette i nodi Erlang. [Group](https://github.com/phoenixframework/group) mantiene l'elenco dei processi iscritti. Ogni nodo avvia un [Reservo.Cluster](../lib/reservo/cluster.ex) per istanza, anche se non usa ETS. L'identità deve essere stabile e diversa per inventari distinti. Nei casi in cui le opzioni dello storage contengano PID o configurazioni locali assegnare esplicitamente `id:`.

Il nodo che ha scritto distribuisce subito l'evento in locale e lo invia ai processi remoti della stessa istanza. Ogni destinatario aggiorna il proprio indice e i propri iscritti senza ritrasmetterlo. Non aggiungere un secondo inoltro via PubSub agli stessi eventi. Se il processo che conserva le iscrizioni di Group si riavvia, Reservo si iscrive di nuovo.

L'elenco dei membri può essere incompleto durante un avvio o una partizione. Una connessione occupata o interrotta può far perdere il segnale. Gli errori di invio rilevati generano `[:reservo, :cluster, :dropped]` con misura `count` e metadato `reason`. Un commit riuscito resta valido. L'indice controlla le revisioni nello storage ogni 30 secondi per impostazione predefinita. Il controllo finale sulle prenotazioni resta in `Storage.commit/2`.

### Collegamento a ETS

Per una modifica puntuale seguire [`Yat.Fleet.Boats.watch/0`][src-11] → [`Yat.Mongo.Utils.watch/3`][src-12] → [`Yat.SearchProjection.BoatWatcher.handle_cast/2`][src-13] → [`Yat.Fleet.Boats.insert/1`][src-14] → [`Yat.Fleet.Boats.Projector.project_change_document/1`][src-15]. Per ripartire dopo un errore leggere [`Yat.SearchProjection.Loader.finish_refresh/2`][src-16] (priv.).

A ogni notifica locale il mittente incrementa un contatore prima di accodare il messaggio. Finché restano notifiche da elaborare o revisioni da applicare, la ricerca passa allo storage e `Index.status/1` riporta `ready?: false`. Lo stesso vale se è superata l'età massima della generazione. Le ricerche dentro una transazione usano la vista del database della transazione. Un processo esterno vede solo lo stato confermato.

L'indice raccoglie gli ID cambiati e usa `snapshot` e `load` a lotti. Rimuove le chiavi precedenti, aggiorna calendari e prezzi e pubblica una generazione coerente. Se un cambiamento arriva durante il caricamento, conservare la revisione richiesta finché la generazione pubblicata la raggiunge. Applicare insieme le risorse di uno spostamento. Confrontare periodicamente le revisioni mediante `scan` per recuperare gli avvisi persi.

Quando è disponibile un flusso di cambiamenti del database, usarlo per anticipare questa verifica. Gestire segnali accorpati o ripetuti, anche con [NOTIFY PostgreSQL](https://www.postgresql.org/docs/current/sql-notify.html) o un change stream. Dopo un'interruzione riaprire l'ascolto e riconciliare le revisioni. Tutte le scritture, compresi gli import, devono rispettare il contratto di `commit/2`. Una modifica diretta che aggira le revisioni può sfuggire all'indice. Un avviso di nuova prenotazione nasce esclusivamente dall'evento salvato. Ricostruire la cache non deve rispedire messaggi.

## 3. Consegna persistente in YAT

**Riferimenti del vecchio portale.** Il ramo dell'armatore passa da [`Yat.Payments.complete_booking_fee_payment/2`][src-17] (priv.) a [`Yat.Payments.maybe_send_new_booking_notification/1`][src-18] (priv.) e [`Yat.Emails.send_new_booking/1`][src-19]. Per il cliente confrontare [`Yat.Emails.send_booking_accepted/1`][src-20]. Per la pagina dell'armatore vedere [`YatWeb.RequestsLive.authorized_action/3`][src-21] (priv.) e [`YatWeb.RequestsLive.maybe_stream_insert_request/2`][src-22] (priv.). La casella persistente descritta sotto appartiene al nuovo gestionale.

La libreria fornisce l'evento. L'applicazione conosce il legame fra risorsa, attività titolare, persone autorizzate e canali. Non occorre passare un indirizzo email a `Reservo.confirm/2`.

### Nella transazione di YAT

1. Verificare chi sta prenotando e il mandato corrente. Proteggere da modifiche concorrenti la relazione fra ogni risorsa e il titolare.
2. Eseguire il comando Reservo sullo stesso `Yat.Repo`. Il risultato espone la ricevuta e indica se si tratta di una ripetizione. Per un replay restituire il riferimento originale evitando di ricalcolare i destinatari, anche se la barca nel frattempo è stata ceduta.
3. Per ogni nuova conferma, modifica o cancellazione risolvere la titolarità della singola barca e salvare l'avviso nella casella dei membri autorizzati dell'attività titolare. Accodare il lavoro di distribuzione tramite [Oban nella transazione Ecto](https://hexdocs.pm/oban/Oban.html#insert/3). Usare una chiave univoca persistente per evento, destinatario, risorsa e canale. L'ID del lavoro da solo non identifica l'avviso.
4. Se manca un destinatario raggiungibile, conservare l'avviso per l'attività titolare in stato `:unresolved` con segnalazione operativa e possibilità di ripresa. Evitare destinatari di ripiego. Se fallisce la scrittura dell'avviso o del lavoro, annullare la transazione. Un errore del fornitore esterno avviene invece dopo il commit.

### Dopo il commit

- Il lavoro di distribuzione pubblica le invalidazioni del calendario e `:inbox_changed` agli utenti autorizzati. L'apertura della casella deve funzionare anche con il lavoro in ritardo. Un canale esterno lento ha un lavoro separato.
- La casella è il canale di base proposto. Per un'email abilitata verificare di nuovo destinatario, titolo di accesso e preferenze. Mostrare solo dati operativi della sua barca e un collegamento autenticato. Per una prenotazione spostata tra due titolari, ciascuno vede solo la propria parte.
- Gestire i tentativi con ritardo crescente e limite configurabile. Distinguere accodato, accettato dal fornitore, consegnato se verificabile, letto in casella e fallito. Se il fornitore offre idempotenza, passare la chiave di consegna. Per un esito esterno incerto senza idempotenza, verificare prima di ripetere l'invio.
- Se un evento di conferma arriva dopo la cancellazione, aggiornare la vista allo stato corrente e sopprimere l'invio esterno superato. Lo storico conserva entrambe le transizioni. Una revoca impedisce nuove letture e consegne al destinatario che ha perso accesso.

### Punti di integrazione già presenti in YAT

| File in `yat` | Adattamento proposto |
|---|---|
| `lib/yat/access/roles.ex` e `lib/yat/notifications.ex` | Risolvere la titolarità della singola barca. `for_owners/2` seleziona il proprietario tecnico dello spazio. Anche il solo `yat_role: :owner` è insufficiente per identificare la barca |
| `lib/yat/notifications.ex` e `priv/repo/migrations/20261219001600_create_platform.exs` | Con una nuova migrazione estendere i tipi, i riferimenti e la visibilità della casella. Le righe attuali richiedono un membro e la visibilità senza assegnazione è limitata. Conservare le consegne irrisolte separatamente |
| `lib/yat/knowledge.ex`, `config/config.exs` | Riprendere la registrazione del lavoro Oban insieme ai dati. Prevedere una coda commerciale indipendente dalle funzioni AI |
| `lib/yat_web/workspace.ex` | Riusare il segnale `:inbox_changed` e il ricaricamento mirato. Separare scrittura dell'avviso e broadcast, oggi riuniti in `Notifications.deliver/3` |

**Altri database.** Le cinque callback di storage restano sufficienti per salvare gli eventi nelle ricevute e fornire sottoscrizioni locali. Per la consegna persistente l'host deve condividere la transazione con l'adapter oppure usare un'outbox che l'adapter popola atomicamente in `commit/2`. In quest'ultimo caso un consumatore recupera gli eventi in attesa, registra gli esiti e riprende dopo un arresto. Dichiarare questa capacità prima di attivare avvisi garantiti. La sola ricevuta letta per chiave non permette di scoprire lavori persi.

## 4. Prove prima di collegare un canale reale

Partire dai casi del portale sul [rifiuto delle sottoscrizioni non autorizzate](PORTALE.md#test-da-adattare-prima-di-trasferire-codice) in [`Yat.MessagesTest · L138`][src-23], sull'isolamento tra armatori in [`YatWeb.BookingAuthorizationTest · L42`][src-24] e sul riavvio del caricamento in [`Yat.SearchProjection.LoaderTest · L43`][src-25]. Le prove sulla ricevuta e sulla consegna offline vanno aggiunte.

- [ ] Enzo e armatore tentano la stessa fascia. Una conferma, un evento e un avviso al titolare corretto. Il proprietario tecnico di un altro spazio non riceve nulla.
- [ ] Ripetizione del comando, risposta persa, due worker e due schede aperte. Una sola riga di casella per destinatario e risorsa. I segnali duplicati non provocano riletture ripetute.
- [ ] Rollback della transazione esterna dopo il successo interno. Zero occupazioni, ricevute, avvisi, lavori e broadcast.
- [ ] Arresto subito dopo commit, armatore offline e servizio email indisponibile. Alla ripartenza la casella contiene l'avviso e il lavoro è recuperabile.
- [ ] Spostamento fra risorse di titolari diversi, poi annullamento. Verificare i calendari, l'isolamento dei dettagli e l'ordine delle versioni.
- [ ] Cambio di titolarità o rimozione del membro prima dell'invio. Nessuna consegna all'ex titolare privo di accesso e nessun inoltro automatico dello storico al nuovo.
- [ ] Segnale perso mentre si ricarica ETS, nodo isolato e registrazione ripetuta dello stesso processo. La riconciliazione riallinea l'indice senza generare avvisi commerciali.

[src-1]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/booking_watcher.ex#L20
[src-2]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/bookings.ex#L454
[src-3]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L243
[src-4]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/notifier/notifier.ex#L54
[src-5]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/bookings/repositories/mongo.ex#L280
[src-6]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/notifier/notifier.ex#L137
[src-7]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/messages/messages_live.ex#L91
[src-8]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/messages/messages.ex#L172
[src-9]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/messages/messages_live.ex#L186
[src-10]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/messages/messages_live.ex#L179
[src-11]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats.ex#L216
[src-12]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/utils/mongo_utils.ex#L72
[src-13]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/boat_watcher.ex#L38
[src-14]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats.ex#L227
[src-15]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/fleet/boats/projector.ex#L16
[src-16]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/search_projection/loader.ex#L117
[src-17]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/payments/payments.ex#L106
[src-18]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/payments/payments.ex#L260
[src-19]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/emails/emails.ex#L113
[src-20]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat/emails/emails.ex#L58
[src-21]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/requests/requests_live.ex#L60
[src-22]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/lib/yat_web/live/requests/requests_live.ex#L103
[src-23]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/messages_test.exs#L138
[src-24]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat_web/live/booking_authorization_test.exs#L42
[src-25]: https://github.com/CAMPANIA-NAUTICA-E-TURISMO-SOC/yat/blob/dedc865a2c2339ea15a88802d82b6ac4ce013307/test/yat/search_projection/loader_test.exs#L43
