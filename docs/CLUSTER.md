# Reservo su più nodi BEAM e Fly.io

Due richieste per la stessa barca possono arrivare a due Machine diverse. Entrambe possono vedere la fascia libera. **La prenotazione è confermata solo quando lo storage condiviso accetta il comando e la transazione è conclusa.** Il gruppo di processi serve ad aggiornare rapidamente le viste sugli altri nodi.

| Componente | Responsabilità |
| --- | --- |
| [`Reservo.Storage.commit/2`](STORAGE.md#garanzie-di-commit) | Confronta le revisioni e salva insieme occupazioni, prenotazione, ricevuta ed eventi. Deve funzionare anche quando i nodi non si vedono. |
| [Group](https://hexdocs.pm/group/Group.html) e [`Reservo.Cluster`](../lib/reservo/cluster.ex) | Identificano i destinatari sull'inventario corretto e inoltrano gli eventi dopo il commit. La scrittura non aspetta risposte dai nodi. |
| [`Reservo.Index`](../lib/reservo/index.ex) | Mantiene una copia ETS locale per la ricerca. Rilegge le risorse modificate e controlla periodicamente le revisioni nello storage. |
| [Applicazione](EVENTI.md) | Autorizza le operazioni, conserva le chiavi dei comandi e gestisce gli avvisi che devono sopravvivere a un arresto. |

## Configurazione

Il valore predefinito è `cluster: :local`. Per inoltrare eventi tra VM connesse, aggiungere `{:group, "~> 0.3.2"}` alle dipendenze dell'applicazione. Non serve Phoenix. Dopo aver avviato il client del database, inserire questi figli nel supervisore su ogni nodo.

```elixir
engine = Reservo.new(
  storage: {MyApp.Storage, store},
  id: "fleet-production",
  cluster: {Group, MyApp.Groups},
  index: [interval: 30_000, max_age: 120_000]
)

children = [
  {Group, name: MyApp.Groups, shards: 8},
  {Reservo.Cluster, engine: engine},
  {Reservo.Index, engine: engine}
]
```

- Sostituire `{MyApp.Storage, store}` con l'adapter e le opzioni dell'applicazione. Con l'adapter incluso per PostgreSQL si può sostituire l'intera opzione `storage:` con `repo: MyApp.Repo`.
- Tutti gli scrittori di un inventario devono usare lo stesso archivio autorevole. Due processi `Memory` indipendenti possono accettare entrambi la stessa fascia. Per un altro database eseguire le [prove di conformità](STORAGE.md#5-prova-di-conformità-per-ogni-adapter).
- Usare un `id` stabile per inventario, condiviso anche dai worker. Separare gli ID di inventari e ambienti diversi. Il valore predefinito può dipendere da opzioni locali come un PID. L'ID identifica le notifiche e non isola i dati nel database.
- Avviare Group una volta per nodo, con lo stesso nome e numero di shard. Avviare un ricevitore per istanza. Per fare a meno di ETS omettere il figlio `Reservo.Index` e l'opzione `index`.
- Usare lo stesso engine per i comandi e le sottoscrizioni. Se Group viene riavviato il ricevitore si iscrive di nuovo. Un ricevitore avviato prima di Group restituisce `{:group_join_failed, nome, :not_running}` come motivo dell'errore.

## Collegare le Machine su Fly.io

Se l'applicazione collega già le VM Erlang, riutilizzare quel meccanismo. Altrimenti si può usare [DNSCluster](https://hexdocs.pm/dns_cluster/DNSCluster.html) sulla rete privata IPv6 come nella [guida di Fly.io](https://fly.io/docs/elixir/the-basics/clustering/). Aggiungere `:dns_cluster` alle dipendenze dell'host e adattare `rel/env.sh.eex`. In questo esempio ogni nodo ha lo stesso nome prima di `@` anche durante un aggiornamento e un indirizzo distinto dopo `@`.

```sh
if [ -n "${FLY_PRIVATE_IP:-}" ] && [ -n "${FLY_APP_NAME:-}" ]; then
  export ERL_AFLAGS="${ERL_AFLAGS:-} -proto_dist inet6_tcp"
  export RELEASE_DISTRIBUTION=name
  export RELEASE_NODE="${FLY_APP_NAME}@${FLY_PRIVATE_IP}"
  export DNS_CLUSTER_QUERY="${FLY_APP_NAME}.internal"
fi
```

Configurare lo stesso `RELEASE_COOKIE` come segreto di release sulle Machine autorizzate. Tenere EPMD e la distribuzione Erlang sulla rete privata. Inserire il figlio di discovery prima di Group nell'elenco dei figli dell'applicazione.

```elixir
{DNSCluster, query: System.get_env("DNS_CLUSTER_QUERY") || :ignore}
```

Dalla console della release controllare `Node.self()` e `Node.list()` su ciascuna Machine. La scoperta è asincrona. Verificare anche la consegna di un evento prima di considerare funzionante la propagazione.

## Scritture, retry ed eventi

Per ogni operazione logica generare un `command_id` e conservarlo insieme a `caller_id` e agli argomenti. In caso di timeout riutilizzare gli stessi dati anche se il bilanciatore sceglie un altro nodo. Se si omette `command_id`, ogni chiamata genera una nuova chiave.

| Esito | Azione dell'host |
| --- | --- |
| `{:ok, %{replayed?: true}}` | Restituire il risultato originale. Gli ID di prenotazione ed evento restano gli stessi. Evitare un secondo avviso. |
| `{:error, :idempotency_conflict}` | Controllare il payload. La chiave è già associata a un comando diverso. |
| `{:error, :slot_taken}` | Mostrare la fascia occupata e aggiornare le alternative. |
| `{:error, :transaction_retry}` | Ripetere l'intera transazione dell'host con gli stessi identificativi e una nuova lettura. |
| `{:error, :commit_unknown}` | L'esito resta incerto dopo il tentativo di recupero. Consultare `Reservo.get_receipt(engine, caller_id, command_id)`. Se serve riprovare, mantenere la stessa chiave. |

I comandi autonomi pubblicano automaticamente gli eventi nuovi. Con `dispatch: :deferred` o in una transazione rilevata tramite `in_transaction?/1`, l'host sceglie un solo punto di pubblicazione. Ad esempio, dopo il successo della transazione esterna, se non è già previsto un worker dedicato, usare la ricevuta restituita.

```elixir
unless receipt.replayed? do
  Enum.each(receipt.events, &Reservo.dispatch(engine, &1))
end
```

Per una consegna durevole, registrare il lavoro nella stessa transazione e deduplicarlo per ID evento e destinatario. L'[esempio Ecto](../examples/host_transaction.exs) salta l'accodamento per i replay. Un comando recuperato dopo una risposta persa può avere una ricevuta valida anche se nessun processo ha pubblicato il segnale.

## Verifica su due nodi

1. Su A iscriversi con `Reservo.subscribe(engine, {:resource, "luna"})` prima della lettura iniziale. Su B confermare una fascia libera per la stessa risorsa in un inventario di prova.
2. Su A verificare l'arrivo di `{:reservo, "fleet-production", {:resource, "luna"}, revision}`. Rileggere i dati autorizzati. Ignorare revisioni già viste e usare `source: :storage` nella ricerca se serve una vista aggiornata.
3. Ripetere su A il comando di B con la stessa chiave e verificare `replayed?: true`. Con una chiave diversa per la stessa fascia attendersi `:slot_taken`.
4. Controllare `Reservo.Index.status(engine.index)` su ciascun nodo con ETS. Durante il caricamento o un aggiornamento noto, `ready?: false` indica che la ricerca passa allo storage. Per forzare un controllo usare `Reservo.Index.reload(engine.index)`.

Una partizione può lasciare visibile una disponibilità superata fino al prossimo controllo riuscito. L'intervallo predefinito è 30 secondi. L'età massima predefinita è `max(120_000, 2 * interval)` in millisecondi. Oltre quella soglia la ricerca interroga lo storage. Se lo storage è irraggiungibile, mantenere la richiesta in attesa di verifica senza confermarla da ETS.

La telemetria `[:reservo, :cluster, :dropped]` espone `%{count: 1}` e `%{reason: reason}` per gli errori di inoltro rilevati. Un nodo assente dall'elenco dei membri può perdere un evento senza generare questa misura. La riconciliazione ripara l'indice, mentre una LiveView deve rileggere i dati quando si riconnette.

I [test con Group](../test/reservo/cluster_test.exs) usano due VM con un unico processo Memory di prova. Il [test PostgreSQL](../test/reservo/postgres_test.exs) usa due VM scollegate con pool indipendenti sullo stesso schema. Mantiene aperta una lettura precedente al commit concorrente e verifica che al retry resti una sola prenotazione. Per eseguire entrambe le prove seguire i [comandi di verifica](../README.md#checks).
