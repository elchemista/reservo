# Reservo · Benchmark su 20.000 risorse

Inventario sintetico di 20.000 risorse. Le prove generali usano un listino giornaliero a prezzo fisso per risorsa e calendari inizialmente vuoti. Le prove di orari e memoria usano i dati descritti nelle rispettive sezioni. Misure locali su PostgreSQL 18.7, Elixir 1.20.5, OTP 29 e 18 scheduler. Ogni esecuzione crea uno schema temporaneo e lo rimuove al termine. I tempi dipendono da macchina, selezione, tariffe e occupazioni.

## Riproduzione

Eseguire uno script per volta dalla radice di Reservo su un database PostgreSQL di collaudo con permesso di creare schemi.

```bash
export RESERVO_BENCH_DATABASE_URL=postgres://localhost/reservo_bench
mix run bench/projection.exs
mix run bench/schedules.exs 20000
mix run bench/retention.exs 20000
mix run bench/search.exs 20000
mix run bench/contention.exs
RESERVO_CONTENTION_WORKERS=32 RESERVO_CONTENTION_WAVES=8 mix run bench/contention.exs
RESERVO_CONTENTION_WORKERS=64 RESERVO_CONTENTION_WAVES=8 mix run bench/contention.exs
RESERVO_CONTENTION_WORKERS=32 RESERVO_CONTENTION_ENGINES=2 mix run bench/contention.exs
```

La ricerca esegue 20 misure per combinazione di scenario e sorgente. La contesa usa di default 16 connessioni e 20 ondate da 16 client. Si possono variare anche `RESERVO_BENCH_SAMPLES`, `RESERVO_CONTENTION_RESOURCES` e `RESERVO_CONTENTION_POOL_SIZE`.

## Finestra mobile e memoria

`mix run bench/retention.exs 20000` genera 5.000 risorse scadute da 30 giorni,
5.000 valide fra otto mesi e 10.000 senza vincoli di validità. Ciascuna
ha un listino settimanale con tre stagioni. La ricerca di sette notti fra
15 giorni ha restituito la stessa prima pagina da PostgreSQL e dai due indici.

| Configurazione | Schede in ETS | Solo ID, revisione e fuso | Byte ETS |
|---|---:|---:|---:|
| 180 giorni di storico e 18 mesi futuri | 20.000 | 0 | 36.044.832 |
| Da oggi per 6 mesi | 10.000 | 10.000 | 15.368.888 |

Il risparmio del 57,4% riguarda queste tabelle a regime. Dipende da quante
risorse e stagioni cadono interamente fuori dalla finestra. Durante il cambio
di generazione le due copie possono coesistere.

## Giorni e orari di imbarco

`mix run bench/schedules.exs 20000` usa il fuso Europe/Rome, sette gruppi
di giorni, 240 orari di imbarco, 121 orari di sbarco, minimo sette notti
e tariffa settimanale. Entrambe le configurazioni conservano tutte le
20.000 risorse, con sei mesi di copertura e indici su cabine e dotazioni.
La prova confronta la prima pagina, le opzioni da quotare e la presenza
di una pagina successiva con PostgreSQL. I candidati sono le schede lette
per la verifica finale. I tempi sono mediane su 11 ricerche a indice caldo.

| Ricerca | Candidati senza / con `schedule` | Tempo senza / con `schedule` |
|---|---:|---:|
| Sei notti | 20.000 / 0 | 119,059 / 0,013 ms |
| Sabato–sabato, sette notti | 20.000 / 2.857 | 131,480 / 27,061 ms |
| Anche imbarco alle 14:05 | 20.000 / 12 | 118,692 / 0,313 ms |
| Anche sbarco alle 08:05 | 20.000 / 1 | 119,651 / 0,075 ms |
| Sette notti, almeno tre cabine, GPS e Wi-Fi | 3.334 / 2.857 | 75,799 / 7,902 ms |

Le tabelle occupano 21.848.504 byte con `schedule: false` e 28.250.480
con `schedule: true`. Il motore controlla gli attributi direttamente sulle
schede se il filtro temporale lascia al massimo un quarto dell'inventario.
Per un inventario a orari liberi conviene misurare anche `schedule: false`.

## Ricerca con PostgreSQL ed ETS

I due percorsi restituiscono le stesse righe nello stesso ordine. Il conteggio SQL include le istruzioni della transazione di lettura. I valori riportano p50 / p95 su 20 misure per combinazione.

| Ricerca | PostgreSQL | ETS caldo | Query SQL da PostgreSQL / da ETS |
|---|---:|---:|---:|
| Ricerca con date e filtro per tipo, 10 risultati | 169,81 / 179,14 ms | 33,77 / 37,18 ms | 35 / 0 |
| Ricerca con date e filtro per tipo, 50 risultati | 158,11 / 176,41 ms | 33,35 / 35,93 ms | 35 / 0 |
| Partner con 100 opzioni autorizzate, 4 ospiti e budget | 7,04 / 10,38 ms | 0,615 / 0,771 ms | 7 / 0 |
| 9 ospiti con capacità massima 8 | 1,95 / 2,77 ms | 0,016 / 0,027 ms | 4 / 0 |

Il filtro SQL sulle finestre esatte verifica prima se l'orario è libero.
Sul catalogo di prova PostgreSQL ha così usato l'indice della chiave primaria
per il primo lotto. La precedente scansione sequenziale ripetuta a ogni
lotto portava la mediana della pagina da 10 risultati a 653 ms.

I calendari vuoti e le tariffe senza stagioni ora evitano la costruzione delle bitmap annuali in ETS. Il calcolo a tariffa costante usa direttamente il numero di giorni. Per le ricerche ordinate per prezzo il motore evita di inserire nell'albero dei risultati le opzioni che superano il limite della pagina già raccolta. La ricerca da 9 ospiti beneficia del precedente controllo sulla capacità massima, che aveva ridotto la mediana ETS da 11,4 ms a 0,015 ms.

## Prenotazioni simultanee

Ogni ondata parte da una barriera comune. Lo script confronta gli esiti con ricevute, versioni, prenotazioni e occupazioni persistite. La prova su fasce adiacenti fallisce se anche un solo client esaurisce i tentativi.

| 16 client, 320 richieste per scenario | Esito | p50 | p95 |
|---|---|---:|---:|
| Risorse indipendenti | 320 conferme | 7,9 ms | 11,6 ms |
| Stessa risorsa, fasce sovrapposte | 20 conferme, 300 `:slot_taken` | 14,9 ms | 19,4 ms |
| Stessa risorsa e stesso comando | 20 conferme, 300 replay della ricevuta originale | 8,7 ms | 11,8 ms |
| Stessa risorsa, fasce adiacenti | 320 conferme | 84,8 ms | 160,8 ms |

Il primo limite di quattro tentativi aveva prodotto 80 conferme su 320 fasce adiacenti. Con 12 tentativi e ritardi casuali, una prima prova era riuscita anche con 32 client. Ripetendo la prova prima di questa revisione, 2 richieste su 256 hanno restituito `:stale_revision` con 32 client. Ora, dopo due conflitti di revisione, i tentativi sulla stessa combinazione di risorse della stessa istanza vengono eseguiti uno alla volta sul nodo. PostgreSQL verifica sempre le revisioni e il vincolo di esclusione. Il p95 per le fasce adiacenti è salito da 48,5 ms nella precedente prova a 160,8 ms in questa esecuzione. Le misure seguenti con 32 e 64 client si riferiscono alla serie precedente.

| Client / istanze / ondate | Fasce adiacenti confermate | p95 adiacenti | Stessa fascia, conferme / conflitti | Stesso comando, conferme / replay |
|---|---:|---:|---:|---:|
| 32 / 1 / 8 | 256 su 256 | 100,7 ms | 8 / 248 | 8 / 248 |
| 64 / 1 / 8 | 512 su 512 | 228,3 ms | 8 / 504 | 8 / 504 |
| 32 / 2 / 20 | 640 su 640 | 99,5 ms | 20 / 620 | 20 / 620 |

Le due istanze hanno ID e code di retry distinti. Condividono lo stesso nodo BEAM, lo schema PostgreSQL e il pool di 16 connessioni. La prova su nodi fisicamente separati resta da eseguire. Il limite di 12 tentativi rimane in vigore.

## Sincronizzazione PostgreSQL → ETS

La proiezione iniziale ha richiesto 877 ms e 19.448.832 byte nelle tabelle ETS con `schedule` attivo. La misura di memoria copre le tabelle indicate da `Index.status/1`. I tempi di caricamento e riconciliazione sono osservazioni singole. Il benchmark aspetta la nuova generazione prima di interrogare l'indice, con controlli ogni 5 ms, e confronta la prima risposta aggiornata con una lettura diretta da PostgreSQL.

| Modifica confermata nel database | Modalità di aggiornamento | Tempo dal commit alla prima risposta ETS |
|---|---|---:|
| Attributo della risorsa | Evento locale. Il nuovo filtro trova la risorsa e il vecchio la esclude | 61 ms |
| Tariffa | Evento locale. La pagina espone importo e versione nuovi | 60 ms |
| Conferma prenotazione | Evento locale. La risorsa sparisce dai risultati per la fascia | 66 ms |
| Cancellazione | Evento locale. La fascia torna disponibile | 60 ms |
| Tariffa modificata da un'altra istanza senza evento | Riconciliazione richiesta con `Index.reload/1` | 68 ms |
| Tariffa modificata da un'altra istanza senza evento | Riconciliazione automatica con intervallo di prova di 3 s | 3.007 ms |

Misurando dalla richiesta di ricarica alla disponibilità dell'indice, sono trascorsi 57 ms. A copertura invariata, la riconciliazione di massimo 128 aggiunte o modifiche riutilizza le tabelle attive. Una rimozione, il cambio di orizzonte o un lotto più grande comportano la costruzione di una generazione separata.

Una modifica senza evento resta visibile solo nel database fino alla riconciliazione. L'intervallo predefinito è 30 secondi. Per una lettura immediata, passare `source: :storage`. La verifica riguarda scritture che avanzano la revisione della risorsa secondo il contratto di persistenza.

La prova di rollback controlla che la transazione legga la propria modifica e che un processo indipendente veda ancora il prezzo confermato da ETS. Dopo il rollback, PostgreSQL ed ETS restituiscono il prezzo precedente. La riconciliazione lascia invariata la generazione.

## Riferimento storico prima dell'indice degli orari

In una seconda esecuzione la proiezione ha richiesto 462 ms e 12.644.728 byte. La ricarica manuale ha richiesto 47 ms e gli eventi locali sono diventati visibili in 54–60 ms. Con 64 client su 16 connessioni sono riuscite di nuovo 512 conferme adiacenti su 512, con p95 di 231,5 ms. Le otto ondate sulla stessa fascia hanno prodotto 8 conferme e 504 conflitti. Le otto ondate sullo stesso comando hanno prodotto 8 conferme e 504 replay.
