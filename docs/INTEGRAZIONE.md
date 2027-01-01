# Usare Reservo in YAT

Reservo è una libreria chiamata dal contesto applicativo. Per un'installazione locale, aggiungere `{:reservo, path: "../reservo"}` alle dipendenze di YAT. L'adapter PostgreSQL usa il repository Ecto dell'applicazione e condivide la transazione con i dati commerciali.

## Preparare la persistenza

Aggiungere una migrazione Ecto all'applicazione che possiede il database. PostgreSQL deve avere disponibile l'estensione `btree_gist`.

```elixir
defmodule MyApp.Repo.Migrations.InstallReservo do
  use Ecto.Migration

  alias Reservo.Storage.Postgres.Migrations.V1

  def up do
    V1.up()
  end

  def down do
    V1.down()
  end
end
```

Reservo 0.1.0 usa una sola migrazione iniziale. Nei test con Ecto SQL Sandbox eseguire `Ecto.Adapters.SQL.Sandbox.checkout(MyApp.Repo, isolation: "REPEATABLE READ")` prima delle query.

Creare un engine con ID stabile per istanza. Con ETS abilitato aggiungere il figlio `{Reservo.Index, engine: engine}` al supervisore dopo il repository. Un prefisso PostgreSQL personalizzato deve coincidere con il prefisso delle migrazioni.

```elixir
engine = Reservo.new(
  repo: Yat.Repo,
  id: :yat_catalog,
  index: [
    time_zone: "Europe/Rome",
    history_days: 0,
    horizon_months: 6,
    active_only: true,
    fields: ["type", "equipment", "cabins", "berths", "with_skipper"],
    schedule: true,
    cache_prices: true
  ]
)
```

Su più Machine aggiungere `cluster: {Group, Yat.Groups}` al motore e avviare Group e `Reservo.Cluster` prima dell'indice. Mantenere `id: :yat_catalog` e lo stesso database e prefisso su tutti i nodi. La [guida al cluster](CLUSTER.md) descrive scoperta DNS, recupero e prove su Fly.io.

La tabella delle barche di YAT conserva l'ID della risorsa Reservo. Due offerte sulla stessa barca possono avere listini diversi e condividono il calendario. L'applicazione conserva mandati, visibilità, titolarità e accesso alle pratiche. Per ogni ricerca calcola dal contesto autenticato una selezione di coppie `{resource_id, rate_plan_id}`. Usare `:all` per una lettura interna autorizzata sull'intero inventario.

A mezzanotte a Roma l'indice fa avanzare la finestra. Le ricerche oltre i sei mesi passano a PostgreSQL. Per chiudere anche la vendita oltre quel limite, restituire `maximum_advance_months: 6` nelle regole delle sole barche interessate. Per una barca disponibile dal 1º giugno al 30 settembre compreso usare `available_from: ~D[2027-06-01]` e `available_until: ~D[2027-10-01]`. La risorsa fuori finestra mantiene in ETS solo ID, revisione e fuso. Lo storico resta disponibile nel database.

## Dalla scheda barca alle regole della risorsa

La struttura [Yat.Fleet.Boat](../../yat_portale/lib/yat/fleet/boat/boat.ex#L128)
usa 18:00–09:00 come orari predefiniti. Il [form disponibilità](../../yat_portale/lib/yat_web/live/listings/schemas/availability_form_schema.ex#L11)
propone 09:00–18:00. Configurare il servizio venduto e usare i valori
della scheda quando presenti. Per le uscite in giornata impostare
`minimum_nights: 0`, due orari ordinati nella stessa data e un listino
`:day` o `:booking`. Per una settimana intera usare `:week`. Se si vendono
singole notti con uno sconto su sette notti consecutive nella stessa
fascia, usare `:night` con `weekly_amount`.

| Dato del portale | Destinazione in Reservo |
|---|---|
| `max_people_on_board` | Calcolare `guest_capacity` per gli ospiti tenendo conto dell'equipaggio e, per la notte, dei posti letto |
| Fuso del porto | `time_zone/1` con nome IANA |
| `minimum_charter_days`, `maximum_charter_days` | `minimum_nights`, `maximum_nights` se la durata è la differenza tra le date locali |
| `check_in_days` | `allowed_start_days` con lunedì 1 e domenica 7. Configurare separatamente `allowed_end_days` quando serve |
| `check_in_time`, `check_out_time`, `minimum_notice_days` | Chiavi omonime in `rules/1` |
| `equipment`, `cabins`, `berths`, `with_skipper` | Attributi ricercabili. `{:contains_all, ["gps", "wifi"]}` richiede entrambe le dotazioni sulla stessa offerta |
| Intervalli di indisponibilità | Blocchi a orari definiti con `Reservo.block/4`. Conservare l'ID del blocco per lo sblocco |
| `maximum_payment_wait_days` | Flusso di pagamento e scadenza nell'applicazione ospite |

Implementare in YAT il [behaviour della risorsa](STORAGE.md#2-un-protocollo-per-le-risorse).
Il modulo riceve la scheda con capienza ospiti e fuso già calcolati da YAT.
Passare solo valori presenti e normalizzati. Ecco un esempio per noleggi a notti.

```elixir
defmodule Yat.BoatResource do
  @behaviour Reservo.Resource

  @impl true
  def capacity(boat), do: boat.guest_capacity
  @impl true
  def time_zone(boat), do: boat.port_time_zone
  @impl true
  def rules(boat) do
    %{
      check_in_time: boat.check_in_time,
      check_out_time: boat.check_out_time,
      allowed_start_days: boat.check_in_days,
      minimum_nights: boat.minimum_charter_days,
      maximum_nights: boat.maximum_charter_days,
      minimum_notice_days: boat.minimum_notice_days
    }
    |> Map.reject(fn {_, value} -> is_nil(value) end)
  end

  @impl true
  def attributes(boat), do: %{"cabins" => boat.cabins, "equipment" => boat.equipment}
end

{:ok, _} = Reservo.register_resource(engine, {Yat.BoatResource, boat}, id: boat_id)
{:ok, _} = Reservo.put_rate_plan(engine, boat_id, "standard", %{
  unit: :week, currency: "EUR", amount: 300_000
})
```

Quando cambia la scheda, inviare la proiezione completa con
`Reservo.update_resource(engine, boat_id, revision, {Yat.BoatResource, boat})`.
In ricerca si può specificare solo `check_in_time` nella mappa `window`
per filtrare le barche prima di controllarne prezzi e calendario.

La [proiezione del portale](../../yat_portale/lib/yat/search/projection.ex),
i [filtri](../../yat_portale/lib/yat/search/filter_pipeline.ex#L234) e il
[controllo date](../../yat_portale/lib/yat/search/services/search_service.ex#L467)
documentano i campi e il significato dei vincoli. Per gli extra settimanali
vedere [QuoteService](../../yat_portale/lib/yat/pricing/quote_service.ex#L376).
Gli [esempi di configurazione](RULES.md) mostrano due barche nello stesso motore,
stagioni, orari espliciti e indici.

## Riutilizzare i filtri di yat_portale

Dalla radice di Reservo eseguire `mix run examples/portal_filters.exs`.
L'[esempio](../examples/portal_filters.exs) usa una sola barca e due listini.
Il [repository del vecchio portale](../../yat_portale/lib/yat/repo.ex)
usa MongoDB. Per il progetto unificato usare il [repository PostgreSQL di YAT](../../yat/lib/yat/repo.ex)
e la migrazione iniziale. Il modulo di esempio illustra la conversione in memoria.

Conservare la decodifica degli URL in [Query](../../yat_portale/lib/yat/search/query.ex#L149).
Inserire la conversione nel contesto di ricerca, dove [SearchService](../../yat_portale/lib/yat/search/services/search_service.ex#L137)
prepara già le opzioni. Risolvere il porto in un ID e le coppie autorizzate
sul server. Per le ricerche con date sostituire la scansione di [QueryEngine](../../yat_portale/lib/yat/search/query_engine.ex#L14)
e i controlli di [FilterPipeline](../../yat_portale/lib/yat/search/filter_pipeline.ex#L15)
con una chiamata a `Reservo.search/3`.

```elixir
opts = Yat.Search.Query.filter_options(query_state, merged_filters, 16)

with {:ok, params} <- Demo.PortalFilters.query(opts, port_id, selected_extra_ids) do
  Reservo.search(engine, authorized_pairs, params)
end
```

- **Barca**. Copiare tipo, porto, cabine, posti letto e dotazioni in `attributes/1`. Omettere i valori mancanti. Una scheda con cabine sconosciute non supera un filtro che ne richiede almeno tre. Per le dotazioni usare gli stessi codici in scrittura e in ricerca.
- **Listino**. Assegnare un codice stabile a ogni [extra](../../yat_portale/lib/yat/fleet/boat/boat_extra.ex). Reservo genera `"offered_extras"` da `plan.extras` a ogni salvataggio. Il filtro `{:contains_all, ["skipper"]}` seleziona le offerte che lo prevedono. Solo `extras: ["skipper"]` lo aggiunge al calcolo se facoltativo. `required: true` include sempre il costo. `payable_in_base` rimane una condizione di incasso gestita da YAT.
- **Risultati**. Caricare foto e nomi in una sola lettura per gli ID della pagina, preservando ordine e coppia risorsa/listino. `entries` contiene i totali calcolati e `quote_required` le opzioni ancora da quotare. Passare `next_cursor` per la pagina successiva.
- **Catalogo e prezzi**. Senza date, extra selezionati o vincoli economici, l'esempio restituisce `{:catalog, params}` da passare a `Reservo.catalog/3`. Per una ricerca con date, `min_total` e `max_total` si applicano prima della paginazione. La fascia predefinita 0–5.000 € del portale disattiva il filtro. L'esempio richiede una mappatura esplicita per la patente.

### Collegamento nel nuovo YAT

La migrazione [InstallFleet](../../yat/priv/repo/migrations/20261231000100_install_fleet.exs) installa l'unico schema iniziale di Reservo e aggiunge `fleet_boats`. [Fleet](../../yat/lib/yat/fleet.ex) autorizza le modifiche, [BoatResource](../../yat/lib/yat/fleet/boat_resource.ex) proietta le regole e [BoatRatePlan](../../yat/lib/yat/fleet/boat_rate_plan.ex) assegna il destinatario. [Query](../../yat/lib/yat/search/query.ex) converte i parametri del portale e [BoatSearch](../../yat/lib/yat/search/boat_search.ex) risolve i permessi sulla base del membro attivo.

```elixir
Yat.Search.BoatSearch.search(scope, workspace_id, %{
  dates: %{start: first, end: last}, people: 8, kind: "catamaran",
  port: "sorrento", cabins: 3, equipment: ["gps", "wifi"],
  skipper: true, price: %{min: 1200, max: 2000},
  facets: ["kind", "offered_extras"]
})
```

`Reservo.Selection.where/1` protegge i filtri di spazio e destinatario impostati dal server. Con un indice geografico separato si può fornire `Reservo.Selection.new/4` con uno snapshot locale e la sua versione. Il controllo `member?/3` verifica le coppie candidate senza inviare una lista di ID. L'applicazione deve preservare le chiavi riservate negli attributi di risorse e listini e ricontrollare i permessi prima di ogni scrittura.

## Collegare le azioni Spectre

| Azione | Chiamata del contesto applicativo |
|---|---|
| `SEARCH CATALOG` | `Reservo.catalog/3` senza date oppure `Reservo.search/3` con selezione autorizzata, periodo, ospiti, filtri e budget |
| `CHECK AVAILABILITY` | `Reservo.availability/4` sulla singola barca o `Reservo.search/3` per più alternative |
| `GET BOOKING` | Verificare che l'identità possa leggere la pratica, poi `Reservo.get_booking/2` |
| `CONFIRM BOOKING` | Comporre autorizzazione, conferma e lavoro di notifica nella transazione di YAT dopo l'approvazione prevista |
| Modifica o cancellazione | Passare anche la versione letta alla rispettiva operazione di Reservo e aggiornare lo stato della pratica nell'host |

Il runtime di YAT costruisce lo scope e la chiave di idempotenza dal comando autorizzato. Passa a Reservo i valori strutturati. Workspace, limiti di accesso, prezzo approvato e destinatario della notifica provengono dal contesto applicativo. [Azioni Spectre](../../yat/lib/yat/ai/actions.ex)

### Conferma e avviso all'armatore

L'esempio eseguibile come modulo mostra la composizione con `Repo.transact/1` e la modalità di dispatch differita. All'inizio della transazione imposta `REPEATABLE READ`. Il chiamante può ripetere una transazione interrotta da `:transaction_retry` usando gli stessi identificativi del comando. [Esempio](../examples/host_transaction.exs)

Nel callback di autorizzazione verificare attore, mandato e versione del preventivo. Il callback di consegna scrive il riferimento all'attività titolare e accoda un job Oban nello stesso repository. La chiave persistente di consegna include ID dell'evento, risorsa, destinatario e canale. Affidare al worker la pubblicazione con `Reservo.dispatch/2` dopo il commit. In questa configurazione il chiamante evita una seconda pubblicazione. Saltare l'accodamento per le ricevute con `replayed?: true`. Prima di inviare su un canale esterno ricontrolla l'accesso e lo stato corrente della pratica. [Eventi e avvisi](EVENTI.md)

Il vecchio portale contiene il watcher, la risoluzione dell'armatore e gli esempi di sottoscrizione. [Mappa di yat_portale](PORTALE.md#dove-nasce-un-cambiamento)

## Eseguire il benchmark

Usare un database PostgreSQL di collaudo con permesso di creare uno schema temporaneo. Si può impostare il numero di campioni con `RESERVO_BENCH_SAMPLES`. Lo script crea uno schema con nome casuale e lo elimina al termine. Carica lo stesso inventario per entrambe le letture, confronta i risultati e misura latenza, query, memoria e ritardo di propagazione delle modifiche.

```bash
RESERVO_BENCH_DATABASE_URL=postgres://localhost/reservo_bench \
  mix run bench/search.exs 1000 10000 100000
```

La prova estesa copre ricerca, prenotazioni simultanee e aggiornamento della proiezione. [Benchmark su 20.000 risorse](BENCHMARK_20K.md)

### Misure locali di riferimento

Inventario sintetico su PostgreSQL 18.7 con Elixir 1.20.5, OTP 29 e 18 scheduler. Ricerca per attributo, una finestra di un giorno e ordinamento per prezzo. La tabella riporta la mediana per una pagina da 10 risultati.

| Risorse | PostgreSQL | ETS | Query PostgreSQL | Query con ETS caldo |
|---:|---:|---:|---:|---:|
| 1.000 | 15 ms | 4 ms | 7 | 0 |
| 10.000 | 219 ms | 31 ms | 19 | 0 |
| 100.000 | 2.567 ms | 335 ms | 163 | 0 |

Cinque campioni per pagina e sorgente a 1.000 e 10.000 risorse, tre a 100.000. Lo script ha verificato la parità dei risultati tra le due sorgenti anche con pagine da 50. A 100.000 risorse l'indice a regime occupava circa 94 MB. I valori servono come riferimento locale e variano con filtri, periodi, quantità di listini e hardware.
