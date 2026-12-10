# Pauza i blokada relacji — instrukcja operatorska

Wersja angielska: [PAUSE-AND-DISABLE.md](../en/PAUSE-AND-DISABLE.md).

Dwa różne narzędzia do dwóch różnych sytuacji. Projekt: `docs/adr/ADR-0012-pair-pause-architecture.md`
i `docs/design/pair-pause.md`. Tutaj jest tylko to, co się wpisuje i co się widzi.

## Którego użyć

| | **pauza miękka** (`pause-client`) | **blokada twarda** (`disable-client`) |
|---|---|---|
| Kto egzekwuje | kolektor (ten host) | **peer** (drugi serwer) |
| Zatrzymuje zadania z crona | tak | tak |
| Zatrzymuje ręczne polecenie **z** etykietą `-L` | tak | tak |
| Zatrzymuje ręczne polecenie **bez** `-L` | **nie** | **tak** |
| Wymaga kontaktu z peerem | nie | tak — peer musi być osiągalny (zapis, a potem osobny odczyt zwrotny) |
| Typowe użycie | okno serwisowe, wymiana dysku, głośny sąsiad na łączu | „ta relacja ma stać i nikt nie może jej przypadkiem ruszyć” |

Obie zostawiają crona, config, klucze i granty ZFS **nietknięte** — nic nie jest przepisywane,
usuwane ani nadawane na nowo. Pauza obejmuje też retencję: linie `delsnaps` relacji niosą `-L NAZWA`
i przy pauzie wychodzą, zanim cokolwiek wylistują lub skasują — po stronie źródła i celu. Powód:
przycinanie na źródle, które właśnie cofnięto z kopii, potrafi skasować jedyny wspólny snapshot.

**Granica, o której trzeba wiedzieć:** klucz samej relacji może zdjąć swoją blokadę
(`PAIR-CONTROL enable`). Blokada twarda zatrzymuje automat, pomyłkę i zwykłe ręczne polecenie —
nie zatrzyma kogoś, kto ma ten klucz i świadomie go użyje. Każde zdjęcie trafia do logu na peerze.

---

## Pauza miękka

```bash
zfs-backup.sh pause-client alpha --reason='wymiana dysku w szafie'
```

```text
>>> client 'alpha' paused (PAUSED_LOCAL). TRANSFER and MONITOR jobs, and labeled manual runs, now exit 'SKIPPED: relationship alpha is paused' before any snapshot/SSH work.
>>> Covered: retention too. This relationship's delsnaps lines carry '-L alpha' and exit before any listing, SSH or destroy while the pause stands -- on the source as well as the target.
>>> NOT covered: an engine invoked BY HAND without -L. The pause is a property of the relationship label, so a manual snapsend/snapget/delsnaps that does not name the label is outside it by construction, and deliberately so: the pause exists to stop the schedule, not to take the machine away from the administrator sitting at it.
>>> LIMITATION: this is logical pause -- a manual snapget.sh/snapsend.sh that OMITS '-L alpha'
    is not blocked. For enforcement at the peer, including unlabeled manual commands,
    use: zfs-backup.sh disable-client alpha
```

Zdjęcie:

```bash
zfs-backup.sh resume-client alpha
```

Co widać w logu crona, gdy zadanie trafi na pauzę:

```text
<data godzina> - SKIPPED: relationship alpha is paused (resume: zfs-backup.sh resume-client alpha)
```

Linia `delsnaps` przy pauzie mówi to samo, z dopiskiem, że nic nie skasowano:

```text
SKIPPED: relationship alpha is paused -- no snapshot was destroyed (resume: zfs-backup.sh resume-client alpha)
```

i w `zfs-snapshot-stats.log` — **własny status**, nigdy udawany sukces:

```json
{"time":"...","script":"snapget.sh","dataset":"...","status":"skipped_paused","duration_s":0}
```

Monitor w tym czasie nie budzi nikogo, ale też nie milczy:

```text
OK -- relationship alpha is paused (zfs-backup.sh pause-client); staleness is expected until resume-client
```

---

## Blokada twarda

```bash
zfs-backup.sh disable-client alpha --reason='postój do odwołania'
```

```text
>>> local pause established for 'alpha'
>>> asking the peer to disable this relationship...
>>> client 'alpha' is DISABLED: the peer refuses this relationship's data-plane commands,
    including manual ones that carry no -L.
>>> LIMIT: the relationship's own key can lift this itself (…enable-client alpha …)
```

Kolejność jest stała i celowa: **najpierw pauza lokalna** (żeby żaden job nie wystartował w oknie
między decyzją a dotarciem informacji do peera), potem peer, na końcu **odczyt zwrotny** — bo
odpowiedź na zapis mówi tylko, co bramka sądziła, że zrobiła.

Zdjęcie — dokładnie odwrotnie: najpierw peer, weryfikacja, dopiero na końcu pauza lokalna.

```bash
zfs-backup.sh enable-client alpha
```

Gdy peer jest nieosiągalny, nic nie jest zmyślane:

```text
!!! the peer did NOT confirm the disable (ssh/gate said: …)
!!! STATE: PAUSED_LOCAL, peer NOT disabled -- scheduled jobs and labeled manual runs are stopped,
    but a manual command that omits -L would still reach the peer.
FATAL: retry the same command once the peer is reachable … it is a safe retry
```

Ponowienie jest bezpieczne: verby po stronie peera są idempotentne.

Co zobaczy ktoś, kto mimo blokady spróbuje ręcznie:

```text
PAIR_DISABLED: relationship alpha is disabled by administrator
```

Kody wyjścia bramki — rozróżnialne, bo przez ssh to jedyna informacja, jaka wraca:

| kod | znaczenie |
|---|---|
| 91 | `PAIR_GATE_MISUSE` — zła etykieta, brak etykiety, próba sesji interaktywnej |
| 92 | `PAIR_UNKNOWN` — na tym hoście nie ma takiej relacji |
| 93 | `PAIR_DISABLED` — relacja zablokowana |
| 255 | to ssh, nie my: brak połączenia lub uwierzytelnienia |

---

## W GUI

Te same polecenia są pod **F8** w oknie F3 Relacje (zaznacz relację, F8). Okno potwierdzenia opisuje skutek
i dopiero Enter wykonuje polecenie:

- relacja czynna: F8 = **Wstrzymaj** (`pause-client`, w powodzie „z TUI <data>"). Dla relacji sięgającej innego
  hosta okno ma też przycisk `w` „wyłącz na źródle": to `disable-client`;
- relacja wstrzymana: F8 = **Wznów** (`resume-client`);
- relacja wyłączona: F8 = **Włącz** (`enable-client`).

Stan widać w kolumnie stanu jako PAUZA albo WYŁĄCZONA. `run-relation` (F7 na F3, kopia teraz) wstrzymanej relacji odmawia.

## Pauza całego hosta i pauza przy odzysku

- **Okno serwisowe hosta:** `deploy.sh --pause` zakomentowuje treść zarządzanych bloków pakietu
  (`zfs-backup-host`, `zfs-backup-managed`) w crontabie roota i konta delegowanego; własne linie crona
  zostają i chodzą dalej. `deploy.sh --pause --fullcron` zapisuje cały crontab i zastępuje go jedną linią
  zastępczą. `deploy.sh --resume` cofa to, co znajdzie. To jest co innego niż `pause-client`: nie zależy od etykiety
  `-L`, a stan trzyma crontab, nie marker relacji.
- **Odzysk:** `deploy.sh --allow-restore=ETYKIETA` wstrzymuje relacje tego hosta, które piszą do zakresu odzysku
  (powód „restore grant ETYKIETA"), a `--deny-restore=ETYKIETA` wznawia tylko te, które sam wstrzymał. Pauza
  nałożona wcześniej ręcznie zostaje.

---

## Stan

```bash
zfs-backup.sh status              # lista
zfs-backup.sh status alpha         # szczegóły
```

```text
alpha                 state=active             endpoint=10.0.0.1:22  PAUSED_LOCAL
```

```text
Client:            alpha
State:             active
Peer lock:         DISABLED -- the peer refuses this relation's commands, MANUAL ones too without '-L alpha'.
                   This is a security boundary, not just a logical pause.
                   To lift: ./zfs-backup.sh enable-client alpha
Pause:             PAUSED_LOCAL since <data godzina> (reason: postój do odwołania)
                   jobs and manual runs WITH the label '-L alpha' are skipped;
                   Resume: ./zfs-backup.sh enable-client alpha (lifts both layers)
```

Wiersz `Peer lock:` pyta peera o stan: `DISABLED` (jak wyżej), a gdy peera nie da się zapytać,
`UNKNOWN -- could not ask the gate ...` (nie zakładaj wtedy, że relacja jest czynna). Przy samej
pauzie miękkiej wiersza `DISABLED` nie ma, a `Pause:` kończy się zdaniem, że ręczne polecenie
bez etykiety **nie** jest blokowane, i `Resume: ./zfs-backup.sh resume-client alpha`.

Stan po stronie peera, gdy chcesz spytać wprost:

```bash
ssh -i /root/.ssh/pairing/<peer>_ed25519 zfsbackup-<kolektor>@<peer> 'PAIR-CONTROL status'
```

```text
PAIR_STATE=DISABLED
PAIR_LABEL=kolektor
DISABLED_AT=<data godzina>
DISABLED_REASON=postój do odwołania
```

---

## Co się zmieniło w configu i cronie

### Config — jedno pole

`activate-client` dopisuje `pair_label` do każdej sekcji, którą generuje. Ręcznie pisane sekcje
bez tego pola zachowują się dokładnie tak jak wcześniej — brak etykiety to brak bramkowania.
Relacja zapisana przez narzędzie wygląda tak (skrót, pełny przykład w
[WDROZENIE-KOLEKTOR-DWA-ZRODLA-REPLIKA.md](WDROZENIE-KOLEKTOR-DWA-ZRODLA-REPLIKA.md), sekcja 6):

```ini
[relation:alpha]
	tiers = hourly
	…                                          # polityka: minuty, retencja, progi

[dataset:hdd/backups/10.0.0.1/tank/data]       # kopia u kolektora
	relation     = alpha
	side         = target
	src          = zfsbackup-arc@10.0.0.1:tank/data
	flags        = -i -K /root/.ssh/pairing/10.0.0.1_ed25519
	pair_label   = alpha

[prune:zfsbackup-arc@10.0.0.1:tank/data]       # porządki źródła, po SSH
	relation     = alpha
	side         = source
	pair_label   = alpha
```

W sekcji z `relation = …` `pair_label` musi być równe nazwie relacji. Pole jest **dziedziczone
znikąd** — ani z `[template:]`, ani z `[defaults]`. Etykieta, która rozlałaby się po nieswoich sekcjach,
oznaczałaby, że jedna pauza zatrzymuje cudzy backup.

Pole dociera do monitora sekcji **oraz** do linii `delsnaps`, więc pauza zatrzymuje także
kasowanie na magazynie.

### Cron — jedna flaga

Linia transferu (skrócona):

```text
59 * * * * … snapget.sh -m "automated_" -i -K …/10.0.0.1_ed25519 -A -L alpha "zfsbackup-arc@10.0.0.1:tank/data" "hdd/backups/10.0.0.1" …
```

Linia monitora:

```text
*/15 * * * * d=$(… check-snap-age.sh -L alpha "hdd/backups/10.0.0.1/tank/data" "automated_" 90m 3h 2>&1); …
```

Linia retencji — też z `-L`, więc pauza ją zatrzymuje:

```text
30 2 * * * … delsnaps.sh -L alpha "hdd/backups/10.0.0.1/tank/data,…" "automated_" -H24 …
```

Dwie relacje o identycznych progach nie scalą się w jedną linię monitora: `pair_label` wchodzi
do klucza grupowania. Inaczej pauza jednej wyciszałaby alarm drugiej.

### Ta sama linia po ludzku

Kto czyta te linie raz na pół roku, przy awarii, nie ma czasu odtwarzać znaczenia flag z pamięci.
Więc rozbiór tego samego przykładu, kawałek po kawałku:

```text
-i -K /root/.ssh/pairing/10.0.0.1_ed25519 -A -L alpha "zfsbackup-arc@10.0.0.1:tank/data" "hdd/backups/10.0.0.1"
```

| fragment | co znaczy | skąd się wziął |
|---|---|---|
| `-i` | przy nadrabianiu zaległości **przeskocz od razu do najnowszego stanu**, zamiast przechodzić przez wszystkie snapshoty po drodze. Szybciej i mniej danych, ale na kopii nie będzie stanów pośrednich | z Twojego `flags` w configu |
| `-K …/10.0.0.1_ed25519` | loguj się na drugi serwer **tym konkretnym kluczem**. Robi to, co `ssh -i`, ale litera `i` była już zajęta (patrz wyżej), więc klucz dostał `K` | z Twojego `flags` w configu |
| `-A` | **zmierz łącze i sam zdecyduj**, czy kompresja się opłaca. Wynik pamiętany tydzień: prędkość łącza per host, podatność danych per dataset | dokłada generator, domyślnie |
| `-L alpha` | ten transfer należy do **relacji `alpha`**. Jedyny powód: gdy relacja jest zapauzowana lub zablokowana, zadanie wycofa się, zanim cokolwiek zrobi | z `pair_label` |
| `"zfsbackup-arc@10.0.0.1:tank/data"` | **skąd bierzemy**: konto `zfsbackup-arc` na `10.0.0.1`, dataset `tank/data`. Adres dosłowny — dokładnie to, co pokazuje tam `zfs list` | z `src` |
| `"hdd/backups/10.0.0.1"` | **katalog bazowy, nie miejsce docelowe.** Skrypt dokleja pod spodem oryginalną ścieżkę ze źródła | z nagłówka sekcji `[dataset:]` |

Ostatni wiersz to najczęstsze nieporozumienie. Dane wylądują **nie** w `hdd/backups/10.0.0.1`,
tylko:

```text
hdd/backups/10.0.0.1/tank/data
```

**Całość jednym zdaniem:** *co godzinę zabierz z `tank/data` na `10.0.0.1` to, czego jeszcze nie
mam, zaloguj się kluczem z parowania, przy zaległościach skocz od razu do najnowszego stanu, sam
zdecyduj o kompresji, odłóż to pod `hdd/backups/10.0.0.1` — i odpuść całkiem, jeśli relacja
`alpha` jest zapauzowana.*

---

## Strona peera — co robi `deploy.sh`

Nic nie trzeba wpisywać ręcznie: `--join` instaluje bramkę przy zakładaniu relacji.

```text
>>> pair gate installed at /usr/local/sbin/zfs-pair-gate; relationship state at /var/lib/zfs-snapshot-all/relationships/kolektor
>>> installed the gated key line in /home/zfsbackup-kolektor/.ssh/authorized_keys
    (forced command: /usr/local/sbin/zfs-pair-gate kolektor); every other line preserved
```

Linia klucza po tej operacji:

```text
command="/usr/local/sbin/zfs-pair-gate kolektor",restrict ssh-ed25519 AAAAC3Nza… 
```

Etykieta w tej linii to **nazwa kolektora**, nie nazwa klienta z kolektora — bramka rozpoznaje
relację po kluczu, więc to, jak Ty ją nazywasz u siebie, nie ma dla niej znaczenia.

Trzy rzeczy warte zapamiętania:

- bramka leży **poza** katalogiem repozytorium (`/usr/local/sbin`), żeby cofnięcie kodu nie mogło
  jej usunąć;
- pozostałe linie w `authorized_keys` — Twoje własne klucze, inne narzędzia — zostają bajt w bajt;
  podmiana jest atomowa i odmawia, jeśli nie potrafi zachować właściciela pliku;
- stary „goły" klucz tej samej relacji **nie zostaje obok** bramkowanego. Zostawiony
  uwierzytelniałby się z pominięciem bramki i każda blokada byłaby fikcją.

Zdjęcie blokady bezpośrednio na peerze, gdy kolektor nie ma jak dojść:

```bash
rm -f /var/lib/zfs-snapshot-all/relationships/<etykieta>/disabled
```

---

## Pułapki

- **`verify-endpoint` przy zablokowanej relacji.** Jego sonda to komenda data-plane, więc peer ją
  odrzuca. Narzędzie mówi to wprost („relationship is DISABLED at the peer … This is not an
  address problem") — nie szukaj awarii sieci, tylko najpierw zdejmij blokadę.
- **`remove-client` nie sprząta peera.** Wypisuje polecenia do wykonania tam (`deploy.sh --leave=<etykieta>`)
  i to trzeba zrobić ręcznie. Pominięcie zostawia manifest, który przy następnym `--join` pod tą
  samą etykietą słusznie zablokuje enrolment jako kolizję. Całe usunięcie jednym poleceniem
  (kolektor, źródło i zwolnienie nazwy) robi `delete-relation NAZWA` (w GUI: Del na F3).
- **Jedna relacja na parę hostów.** Drugi klient na ten sam adres peera splata stan po obu
  stronach.
