# Owner decisions

This file records the Owner's decisions, each with its quote and date, and the `risk-accepted:`
lines. It states no rule of procedure: what may be asked of the Owner, and how, is WORKFLOW S8.
It is not review state (the ledger is derived by `test/reviewctl.sh` and shown in issue #1383).
Agents read the entries newer than their last cycle (WORKFLOW S4.1).

## Open decisions

None.

## Currently queued

Carried over from the pre-V2 thread table. Each is a real choice that repository
facts cannot settle.

| # | Item | Whose move |
|---|---|---|
| 8 | PR #4 — a SECOND implementation of logical pause | owner: confirm the close, or say what else to salvage |
| 9 | Issue #3 — enrolment contract consensus | owner+reviewer |
| 11 | Profiles + live recursion (backlog) | owner |
| ~~14~~ | ~~`docs/OPS_MONITORING.md` untracked~~ | **ROZSTRZYGNIETE 2026-08-09, patrz nizej** |
| 15 | Two sessions built the same feature the same day | owner: decide how parallel sessions announce what they are taking |
| 36 | Grants on pve0 are per-dataset, not on the parent | owner: per-dataset (today) or parent grant |
| ~~32~~ | ~~Plan: method + stages~~ | **ROZSTRZYGNIETE 2026-08-09 — `ACTIVE-WORK-PLAN.md`** |
| 29 | Engine CLI / profiles / restore — design discussion | owner+reviewer: discuss |
| 30 | Atomic restore point — measured, and one gap | owner+reviewer: accept into the pre-freeze engine slice |

---

## ROZSTRZYGNIETE 2026-08-11 — jednorazowa autoryzacja edycji nagłówka verdict REV-104 (REV-105)

**Kontekst.** Recenzent zamknął REV-20260811-104 (napisał
`closures/REV-20260811-104.md`, `closed-by 0e29dcd`), ale nie zmienił nagłówka
`REV-20260811-104.md` z `CHANGES-REQUIRED`/`49d547a` na `APPROVED`/`0e29dcd`.
reviewctl policzył wtedy REV-104 jako **INVALID** ("closure without a matching
APPROVED verdict"), a `--verify` był czerwony bez naprawy po stronie implementera:
regeneracja ledgera nie czyści twardego błędu, a mój response już wskazywał
`0e29dcd`, więc nie było do czego wyrównać.

**Charakter edycji `f149455` (REV-105, przyjęte kryterium 2).** W sesji właściciel
polecił poprawić nagłówek, ale — jak słusznie wskazał recenzent w REV-105 —
zapis takiego polecenia autorstwa implementera NIE jest niezależną, audytowalną
prowenancją, więc nie powołuję się na niego jako na dowód. Zgodnie z kryterium 2
finding-u: `f149455` traktuję jako **jednorazową naprawę synchronizacyjną**
(nagłówek `REV-20260811-104.md` wyrównany do `APPROVED`/`0e29dcd`), której wynik
SEMANTYCZNY został od tego czasu **niezależnie ratyfikowany przez recenzenta** jego
własną determinacją closure (`closures/REV-20260811-104.md`, `closed-by 0e29dcd`).
Nie jest to precedens ani stałe pozwolenie.

**Reguła na przyszłość (REV-105).** Korekty `verdict`/`reviewed-implementation` w
plikach `REV-*.md` należą do RECENZENTA; implementer NIE edytuje metadanych werdyktu
recenzenta bez odrębnego, niezależnie audytowalnego wyjątku właściciela zapisanego
TUTAJ. Domyślnie taki rozjazd (closure bez APPROVED) zostaje zgłoszony recenzentowi
do samodzielnej naprawy.

---

## ROZSTRZYGNIETE 2026-08-08 — czym jest zabezpieczenie na tym poziomie

Implementer zmierzyl, ze 24 z 29 zadan we flocie tylko snapshotuje, a wszystkie
5 pozostalych ma cel LOKALNY, i przedstawil to jako luke: "w tej flocie nie ma
ani jednej kopii poza host".

**Wlasciciel: to jest bledna przeslanka, nie luka.**

> Nikt nie powiedzial, ze zabezpieczenie to wyslanie poza host. Nie na tym
> poziomie taka ocena. Host moze miec druga pare dyskow i na niej oddzielny pool
> (tu `hdd`), i wyslanie tam snapshotow z `rpool/data` jest zabezpieczeniem.
> Replika zalatwia tu transfer miedzyhostowy.

Warstwy sa rozdzielone i kazda robi swoje:

| warstwa | przed czym chroni |
|---|---|
| snapshot lokalny | skasowanie pliku, blad w maszynie |
| kopia na DRUGA PULE tego samego hosta | utrata puli / pary dyskow |
| pvesr | smierc hosta |

Zmierzone i zgodne z tym wzorcem: `rpool/data/*` -> `hdd/backups/*` na pve2
i pve0 to kopie MIEDZY PULAMI. 11.x pve1 ma tylko jedna pule (`rpool`), wiec
kopia miedzypulowa jest tam fizycznie niemozliwa.

**Konsekwencja dla narzedzi:** `--reconcile` NIE dostaje pojecia "poziomu
ochrony" i nie ocenia, czy zabezpieczenie jest wystarczajace. Taka ocena jest
architektoniczna i nie nalezy do audytu zakresu. Propozycja implementera, zeby
rozdzielic "snapshot lokalny" od "kopia poza hostem" jako klasy w raporcie,
jest **odrzucona** — zaszywalaby opinie polityczna w mechanizmie, ktory ma
raportowac fakty.

Audyt odpowiada na pytanie "czy cokolwiek to obejmuje", nie "czy to wystarczy".

---

## ROZSTRZYGNIETE 2026-08-08 — hdd/isos na pve0

Fakty: 16 GB, zamontowany, uklad magazynu katalogowego Proxmoksa
(`dump/`, `private/`, `template/`), zalozony 2019-09-18, zero snapshotow, zadne
zadanie go nie obejmuje.

**Wlasciciel: bez kopii — na liste ignorowanych.** Obrazy instalacyjne i
szablony sa do pobrania ponownie.

**Status wykonania: NIEZROBIONE, i to swiadomie.** Mechanizmu listy
ignorowanych jeszcze nie ma. Nie buduje go teraz z dwoch powodow:

1. recenzent uwarunkowal go wprost: jawna lista ignorowanych jest do rozwazenia
   **dopiero gdy sam detektor bedzie poprawny**, a REV-20260808-074 jest wciaz
   otwarta wlasnie na jego poprawnosci (dwie wady w klasyfikacji i parsowaniu
   flag znalezione tego samego dnia);
2. ksztalt mechanizmu to **zmiana schematu CONFIG v4** albo nowy plik obok
   niego, a to decyzja projektowa, nie szczegol implementacyjny.

### Propozycja do rozstrzygniecia (wlasciciel + recenzent)

| wariant | za | przeciw |
|---|---|---|
| nowa sekcja `[ignore:<dataset>]` w CONFIG v4 | jedno zrodlo prawdy, ten sam plik co reszta polityki, `cron2conf` i migracje juz go widza | poszerza schemat, ktory wlasnie zamrozilismy pojeciowo; kazdy konsument configu musi ja umiec pominac |
| osobny plik `/etc/zfs-snapshot-all/reconcile-ignore`, jeden dataset na linie | zero zmian w schemacie, czytelne dla czlowieka, latwe do wersjonowania | drugi plik do utrzymania i do wdrozenia na hosty |

Sklaniam sie do **drugiego**: audyt zakresu to nie polityka kopii, wiec jego
lista wyjatkow nie musi mieszkac w pliku polityki — a schematu nie ruszamy w
momencie, gdy detektor jest jeszcze recenzowany.

Do czasu rozstrzygniecia `hdd/isos` **pozostaje zglaszany** przez `--reconcile`.
Zapisane tutaj, zeby decyzja nie zyla wylacznie w rozmowie.

---

## ROZSTRZYGNIETE 2026-08-08 — cel w tej samej puli przy `add-local`

**Wlasciciel: wariant B — podac sam fakt, raz, w podgladzie, bez werdyktu.**

```
Uwaga: cel hdd/backups jest w tej samej puli co zrodlo hdd/vm-disks.
```

Bez „czy na pewno", bez flagi do obejscia, bez tlumaczenia przed czym to chroni.
**Nic z tego nie trafia do `--reconcile`** — tam obowiazuje wczesniejsze
rozstrzygniecie w calosci: audyt nie ocenia wystarczalnosci.

Uzasadnienie rozdzialu: podglad to nie audyt. Audyt chodzi w nocy i nie moze
moralizowac; podglad to jednorazowy ekran dla czlowieka w momencie wyboru.

**Osobno i niezaleznie od tego: cel ZAGNIEZDZONY w zrodle jest ODRZUCANY.**
To wada poprawnosciowa, nie polityka. Zmierzone, bo pierwszy opis mechanizmu
byl bledny: pierwszy przebieg konczy sie `rc=0`, drugi zglasza
`Transfer failed` i **mimo to** tworzy kolejny poziom zagniezdzenia. Kazdy
przebieg kopiuje poprzednia kopie do nowej — narastanie bez granicy, podane jako
zwykla awaria transferu. Dzis nic tego nie pilnuje.

---

## ROZSTRZYGNIETE 2026-08-09 — decyzja #14, `docs/OPS_MONITORING.md` usuniety

**Wlasciciel: „jesli to zalega i nie jest terenem naszych prac biezacych, to usun".**

Warunek sprawdzony przed usunieciem, bo plik byl NIESLEDZONY i skasowanie go
jest nieodwracalne — nie ma historii gita do odzyskania:

- **rutyna, ktora autoryzowal, nie istnieje**: zero wpisow crona pasujacych do
  monitoringu, ani u roota, ani na koncie delegowanym;
- **nic w repozytorium go nie konsumuje**: trzy odwolania to wylacznie wpisy
  „decyzja otwarta" (ten rejestr, plan, PROJECT_STATUS) plus zdanie w domknietej
  REV-052, ze to osobna decyzja wlasciciela.

Plik nie byl smieciem — byl dokumentem autoryzacyjnym: *"standing authorization
for what the daily routine may do without asking the owner first; anything not
listed here is a report, never an action"*. Dlatego jego SUBSTANCJA jest
zachowana tutaj, zanim plik zniknal.

### Bialy lista automatycznych napraw, jaka opisywal

Tylko te cztery, i nic wiecej, mialy dziac sie bez pytania:

1. zawieszony/przestarzaly proces skryptu monitorujacego — ubic i uruchomic
   ponownie (sam check jest read-only);
2. zatkana lokalna kolejka poczty — `postfix flush`, nigdy edycja ani porzucenie
   tresci wiadomosci;
3. nieudany NIEDESTRUKCYJNY check wygladajacy na chwilowy blip SSH/sieci —
   jedno powtorzenie, bez zmiany stanu;
4. przestarzaly `/var/run/*.lock` bez zywego wlasciciela — usuniecie, zeby
   nastepny cron nie zostal pominiety.

**Wszystko inne to raport, nigdy automatyczna naprawa** — w szczegolnosci:
zajetosc puli powyzej progu 90%, pula DEGRADED/FAULTED, `pvesr` FailCount > 0
lub opoznienie ponad kadencje zadania, nieosiagalny host, zablokowany token
resume/receive, jakakolwiek decyzja `zfs destroy`/hold/prune oraz dryf tresci
crontaba wobec bloku zarzadzanego.

Jesli taka rutyna kiedykolwiek powstanie, to jest jej punkt wyjscia — a decyzja,
czym ma byc, wraca wtedy do wlasciciela i recenzenta, a nie do implementera.

---

## ROZSTRZYGNIETE 2026-08-09 — decyzja #32, aktywny program prac

**Wlasciciel zatwierdzil program prac laczacy dwa kryteria: waznosc i koszt wdrozenia.**

Kanoniczna kolejnosc od tej decyzji jest zapisana w:

`docs/project/ACTIVE-WORK-PLAN.md`

Ten plik jest teraz aktywnym planem wykonawczym i ma pierwszenstwo przed
kolejnoscia z `PLAN-2026-08-07.md`, gdy dokumenty sie roznia. Stary plan
pozostaje historia decyzji i metoda pracy, nie drugim aktywnym backlogiem.

Kolejnosc wysokiego poziomu:

```text
V3 live gate
 -> CREATE-only additive
 -> endpoint/reactivation preserves policy
 -> --profile at CREATE + preview
 -> simple --source/--target workflow
 -> minimal presets + expert docs
 -> RESTORE
 -> optional conveniences only when backed by a concrete need
```

Obowiazuje redukcja zamiast kompletnego modelowania wszystkich wyjatkow:
preset tworzy nowy fragment, CONFIG v4 jest prawda po instalacji, a bespoke
policy pozostaje wspierane przez native CONFIG + dokumentacje zamiast przez
profile inheritance/drift/precedence framework.

---

## ROZSTRZYGNIĘTE 2026-08-14 — transakcyjna publikacja i ochrona `main`

**Decyzja Ownera:** „Zróbcie to.”

Owner zatwierdza oba uzgodnione elementy:

1. natychmiastową implementację transportowo niezależnego, transakcyjnego rdzenia
   `reviewctl approve` / `reviewctl close`, zgodnie z konsensusem
   `docs/discussions/PROTOCOL-TRANSACTIONAL-PUBLICATION-2026-08-14-CONSENSUS.md`;
2. GitHub branch protection dla `main`, z wymaganym istniejącym checkiem
   graph/protocol przed scaleniem.

Tym samym tymczasowy wyjątek direct-main z `docs/AI_PROJECT_RULES.md` zostaje
odwołany. Przejście jest skuteczne od publikacji towarzyszącej zmiany reguł; commity
zapisujące tę decyzję, powiadomienie ról i samą zmianę reguł są ostatnią
autoryzowaną migracją direct-main.

Po przejściu:

- implementacje, review i zmiany protokołu trafiają przez krótkie gałęzie i PR-y;
- `main` przesuwa się dopiero po wymaganej weryfikacji;
- nikt nie obchodzi ochrony administracyjnym bypass-em w zwykłej pracy;
- techniczna konfiguracja branch protection ma zostać wykonana przy najbliższej
  dostępnej zalogowanej sesji GitHub; do tego czasu reguła proceduralna obowiązuje,
  choć GitHub nie wymusza jej jeszcze serwerowo;
- brak aktywnej ochrony jest stanem przejściowym, nie przywróceniem wyjątku.

Nie zmienia to zakresu produktu ani Restore CLI. Rdzeń protokołu i finalny pass
Restore mogą postępować równolegle.

## ROZSTRZYGNIĘTE 2026-09-01 — emisja `-X/-e/-E` zostaje w `flags`; część wsadowa zamknięta

Pytanie implementera: po rozbiciu worka `flags` na nazwane pola
(`passive`, `exclude_family`, `exclude_child_<n>`) — czy przełączyć
`zfs-backup.sh`, żeby EMITOWAŁ te pola zamiast pakować `-X/-e/-E` do `flags`?

**Decyzja: NIE.** Rekomendacja implementera przyjęta bez zmian.

Powód, spisany, żeby nie wracał jako „luka do domknięcia":

- funkcjonalnie nie daje **nic** — gramatyka CONFIG v4 przyjmuje oba zapisy,
  a `gen-cron.sh` renderuje z nich tę samą linię silnika, co do bajta
  i w tej samej kolejności (asercja w `test/scopefields`);
- kosztuje **różnicę w crontabie na całej estacie**: przepisałby sekcję
  każdej istniejącej relacji przy jej najbliższej reaktywacji;
- wartość nazwanych pól jest w tym, że **wyższa warstwa może o nich mówić**
  (profil przez `[template:]`), a to działa już teraz, bez ruszania niczego,
  co jest zainstalowane.

Stare configi z `-X/-e/-E` wpisanymi ręcznie w `flags` są i zostają poprawne.
Odmowa „jedna opcja, jeden dom" pilnuje tylko tego, żeby ta sama opcja nie
przyszła z obu miejsc naraz.

**Konsekwencja dla planu: część wsadowa projektu jest zamknięta.** Etap profili
nie ma dalszych kroków — pasmo siedzi w manifeście parowania, rodziny
zarezerwowane przychodzą z profilu, `default` jest jawnym parametrem, a oś
zakresu ma nazwane pola z warstwą polityki. Kolejny etap jest po stronie GUI,
nie wsadu.

## ROZSTRZYGNIĘTE 2026-09-01 — żadnej bramki na „snapshoty bez retencji"

W odpowiedzi na REV-20260901-132 implementer nazwał resztkowe ryzyko: profil bez
własnego fragmentu `[prune]`, którego tiery też nie mają `prune_schedule`,
wyrenderuje zadania tworzące snapshoty i **nie** planujące żadnego cięcia.
Zaproponował bramkę na kandydacie — odmowę instalacji planu, który tworzy
snapshoty i nie tnie nic.

**Decyzja: NIE budujemy tego.**

Powód właściciela: *„Admin wie co robi. Być może prune załatwia inny skrypt,
albo mechanizm np. pvesr."* Konfiguracja, w której retencję prowadzi coś spoza
tego pakietu, jest legalna i spotykana — `pvesr` na Proxmoksie robi dokładnie
to na własnych rodzinach. Bramka odmawiałaby wtedy poprawnego wdrożenia,
a jedyną odpowiedzią operatora byłoby jej obejście.

To jest ta sama linia, co reszta narzędzia: **to jest narzędzie administratora,
nie ma barierek.** Odmowy zostają tam, gdzie chronią przed cichym zniszczeniem
CUDZYCH danych (rodziny zarezerwowane, strażnik antykasacyjny crona, odmowa
nakładania się pokrycia) — nie tam, gdzie odgadują intencję.

Konsekwencja dla `docs/internal/reviews/responses/REV-20260901-132.md`: sekcja
„Remaining risk" zapowiada tę zmianę jako osobną. Zapowiedź jest nieaktualna —
ryzyko zostaje nazwane i zaakceptowane, nie zamknięte.

## 2026-09-02 — `+` w etykietach crona zostaje; datasety wypisywane RAZ

Przy przebudowie digestu (`alert-digest.sh` v10→v13) właściciel czytał kolejne
wersje maila na prawdziwych hostach i podjął dwie decyzje.

**1. Znaku `+` w `gen-cron.sh` NIE ruszamy.**

`gen-cron` scala kilka datasetów w jedną linię crona, gdy mają identyczny
(harmonogram, cel, przedrostek, flagi), i łączy ich słowa `notify` znakiem `+`
(`IFS=+`, `gen-cron.sh:3263`). W mailu wyglądało to jak
`vm-103-disk-0+vm-104-disk-1+vm-107-disk-0+…`.

Właściciel chciał przecinków — ale **w wyświetlaniu, nie u źródła**:
*„plusy w gen-cron nie ruszamy"*.

Powód jest ten sam, co przy decyzji o emisji `-X/-e/-E` z 2026-09-01: zmiana
łączenia przepisałaby etykietę w **każdej** wygenerowanej linii crona. Crontab
każdego hosta różniłby się przy najbliższej regeneracji, a strażnik
anty-kasujący zobaczyłby stare linie jako usunięte. Koszt na całej estacie,
zysk czysto kosmetyczny.

Digest zamienia `+` na `,` przy wypisywaniu. **Konsekwencja przyjęta:** `+`
nadal widać w powiadomieniach o błędach (`notify-fail.sh`) i w `cron.log`,
bo tam etykieta jest tą samą, którą niesie linia crona. To nie jest luka.

**2. Datasety wypisywane w JEDNYM miejscu — w bloku stanu.**

Pierwsza wersja pokazywała je i w bloku stanu, i w tabeli przebiegów. Zmierzone
na pve0: mail 149 linii, z czego około 50 to duplikat. Po ograniczeniu do bloku
stanu — 104 linie. Decyzja właściciela: *„Zostaw jak jest"*.

Blok stanu odpowiada na pytanie „co to za host i co obejmuje", tabela przebiegów
na „jak chodziło"; nazwa zadania wystarczy, żeby je złączyć.

**3. Naglowek tabeli przebiegow podaje ZMIERZONE okno, nie nazwe okresu.**

Wlasciciel: *"Co to znaczy PRZEBIEGI ZADAN (2026-09-01, 2026-09-02)? Od do?"*
Dwie daty po przecinku nie mowia ani "od-do", ani nic innego — i **kryly realna
asymetrie**: digest chodzi o 07:00, wiec "dzisiaj" jest niepelna doba, a liczba
34 dla zadania godzinowego to 24 z wczoraj plus 10 z dzis.

Naglowek podaje teraz pierwszy i ostatni FAKTYCZNIE policzony przebieg
(`PRZEBIEGI ZADAN, 2026-09-01 00:01 - 2026-09-02 10:21`). Okno jest wtedy
pomiarem, a nie deklaracja, i arytmetyka tlumaczy sie sama.

**4. Okno tabeli przebiegow: 7 dni domyslnie, `ZFS_DIGEST_DAYS` do zmiany.**

Wlasciciel: *"A ten okres od-do to jakie ma okno czasowe? Definiowalne? Czy
zalozyles 1 tydzien/miesiac?"* — i odpowiedz brzmiala: **dwie doby, zahardkodowane,
nigdzie niepowiedziane**. Decyzja: *"7 dni domyslnie, ale konfigurowalne
parametrem"*. Codzienny mail pokazuje wiec tydzien trendu.

To otwiera tez raport tygodniowy, o ktory pytal wczesniej: cotygodniowy puls
(`cisza, kanal sprawny`) moze niesc statystyki z siedmiu dni bez nowej maszynerii.

**Przy okazji naprawione czytanie logow rotowanych — to nie byla kosmetyka.**
Logrotate chodzi MIESIECZNIE (`rotate 24`, `compress`, `delaycompress`), a digest
czytal wylacznie zywy `cron.log`. Konsekwencja: **pierwszego dnia miesiaca
wszystkie liczby bylyby zanizone bez slowa ostrzezenia**, bo okno trafialoby w
log urwany poprzedniego dnia. Zmierzone na pve0 2026-09-02: `cron.log` zaczynal
sie 09-01, a dwadziescia megabajtow sierpnia lezalo w `cron.log.1`.

Pliki rotowane sa teraz dobierane po czasie modyfikacji (plik zapisany przed
poczatkiem okna nie moze zawierac przebiegu z tego okna, i stwierdzenie tego nie
kosztuje dekompresji) i czytane przez `zcat -f`, ktory bierze i zwykle, i `.gz`.

Dowod liczbowy: 35 przebiegow przy oknie 2 dni, **155 przy 7**; najdluzszy czas
7 s kontra 120 s — ta ostatnia wartosc to realny sierpniowy przypadek, ktorego
wczesniejsze okno nie widzialo wcale.

**5. Jedna tabela zamiast dwoch, i UNIA z crontabem.**

Wlasciciel: *"czy nie uwazasz, ze sekcja PRZEBIEGI ZADAN jest zbedna i mozna te
dane wsadzic pod biezace przebiegi... Czy zgubimy te, ktorych juz nie robi?"*

Scalone: blok stanu i tabela przebiegow listowaly TE SAME zadania, wiec kazde
wystepowalo dwa razy, a mail niosl jego datasety dwukrotnie. Liczby (razem,
bledy, sredni, najdluzszy) siedza teraz w wierszu stanu, a okres pomiaru jest
powiedziany RAZ pod werdyktem.

**Odpowiedz na druga czesc pytania okazala sie odwrotna.** Usuniete z crona nie
byly zagrozone -- biora sie z logu i sa oznaczane. Zagrozone byly **zaplanowane,
ktore w oknie nie wystapily**: oba bloki czytaly wylacznie log, wiec zadanie
obecne w crontabie a bez przebiegu bylo niewidoczne. Zmierzone na pve0
2026-09-02: 26 zadan w cronie, 24 z przebiegiem w oknie 7 dni; brakowalo dwoch
rocznych, ktore w tygodniu wystapic nie moga.

Stan powstaje teraz z SUMY: log plus crontab. Zadanie bez przebiegu jest
wypisane i **nieocenione** -- roczne nieobecne w tygodniu jest poprawne, a digest
nie zna kadencji poszczegolnych zadan i nie zgaduje jej.

**6. Komentarz w heredocu nie ma prawa sie rozwijac (znalezione przy okazji).**

Heredoc generujacy `alert-digest.sh` jest NIECYTOWANY, wiec backtick i `\$`
dzialaja takze w komentarzu -- podstawienie dzieje sie zanim cokolwiek stanie
sie komentarzem. Dwa backticki weszly juz z v10 na main: zdanie o `Doba:`
powodowalo, ze kazda instalacja probowala wykonac `Doba:`. Nic zlego sie nie
stalo wylacznie dlatego, ze byly to slowa nieistniejace jako polecenia.

Zabezpieczone; `test/alertmail` ma teraz straznika. Straznik jest ZAWEZONY do
komentarzy, bo w kodzie te podstawienia sa CELOWE (`\$DIGEST_SCRIPT_MARKER`,
`\$ALERT_ENV_PREAMBLE`, `\${NOTIFY_EMAIL}` maja sie rozwinac przy instalacji).

**7. Wolumen: `written` NA CELU, bez ruszania silnikow.**

Wlasciciel: *"A gdybysmy teraz pokusili sie o wyjecie z logow volumenow... co
myslisz?"*, potem: *"Na celu, bierz written"*.

**Z logow sie nie da -- tego tam nie ma.** Zmierzone na calej historii pve0
(zywa + rotowane, oba konta): ZERO liczb rozmiaru czy tempa. `announce_transfer_size()`
i licznik mbuffera istnieja, ale oba gate'uja na `[ -t 2 ]`, zeby cron nie
zamienil `cron.log` w miernik predkosci -- to decyzja, nie przeoczenie.

Zrodlem jest wiec ZFS: `written` snapshotu, zsumowane po oknie, liczone na
CELU (ostatni dataset w linii crona). Jedno hurtowe `zfs list` na hosta kosztuje
0.57 s; caly digest chodzi 1.05 s. Zero zmian w zamrozonych silnikach, zero ssh.

**W naglowku stoi wprost, CZYM ta liczba jest:** „Przyrost = dane DOPISANE na
celu w tym okresie (nie bajty na laczu)". Przy kompresji strumien jest mniejszy
niz to, co zapisuje; bajty na laczu to inny pomiar i wymagalyby silnikow.

**Dwie wady, ktore ten pomiar odslonil:**
- **mawk klamruje `printf "%d"` na INT_MAX** -- kazda suma powyzej ~2,1 GB
  wychodzila jako dokladnie 2147483647, wiec trzy rozne zadania pokazywaly
  identyczne „1G". Prawdziwe wartosci: 46 GB i 525 GB. Poprawka: `%.0f`;
  sumy i tak sa wewnetrznie double, stratna byla sama konwersja.
- **zadanie czyszczace niczego nie dopisuje** -- `bookmarks prune` dostawal
  525 GB, czyli tygodniowy przyrost calej puli, cudza prace. Wolumen maja
  wylacznie zadania wolajace `snapsend`/`snapget`.

Cel zdalny (`user@host:pool/ds`) jest raportowany jako `?`, nie mierzony po
zlej stronie.

**8. Uklad tabeli wg wlasciciela: czas, przyrost, transfer, sredni, najdluzszy.**

Wlasciciel: *"To jest nieczytelne... Powinno byc w naglowkach: czas; przyrost;
transfer (policzony) czas sredni; czas najdluzszy"*.

**Transfer jest POLICZONY**, nie zmierzony: przyrost podzielony przez laczny
czas przebiegow w oknie. Bajtow na laczu nadal nie znamy (patrz decyzja 7), ale
to daje realna przepustowosc zadania -- np. `archive backup` 42G przy 27M/s.

**Datasety wyprowadzone POZA tabele**, do sekcji „Co obejmuja". Wplatane miedzy
wiersze rozrywaly tabele -- to bylo glowne zrodlo nieczytelnosci, nie same
naglowki. Etykieta dluzsza niz kolumna jest przycinana z wielokropkiem; pelna
lista i tak jest w sekcji ponizej.

**Trzy wady liczenia, wszystkie znalezione renderowaniem na pve0:**
- zadanie snapshot-only o PIECIU datasetach pokazywalo `0B`, bo sumowalem tylko
  ostatni traktujac go jak cel. Bez celu wszystkie sa miejscem ladowania -- 122M;
- `archive backup` pokazal przez chwile 531G, bo wykrywanie celu sie zepsulo i
  sumowal zrodla razem z celem; poprawnie 42G;
- sekcja „Co obejmuja" drukowala gole apostrofy zamiast nazw zadan.

Wszystkie trzy z jednej przyczyny: `\'` wewnatrz heredoca. **Apostrof w heredocu
NIE wymaga escapowania**, wiec backslash zostaje doslownie i psuje polecenie.
Napisane trzy razy w jednej rundzie, wiec `test/alertmail` ma teraz na to
straznika obok straznika komentarzy.

**9. Cichy mail niesie CALY raport, a jego czestotliwosc jest pokretlem.**

Wlasciciel: *"Co, gdy nie ma warningow, ani alertow, czy raz w tygodniu tez
dostane taka statystyke? czy mozemy sparametryzowac czestotliwosc maila
informacyjnego?"*

Nie dostawal. Uklad byl **odwrotny do sensownego**: przy pustej kolejce host
wysylal w poniedzialek JEDNA LINIJKE („cisza, kanal sprawny"), a tabela stanu
i wszystkie liczby przebiegow powstawaly nizej -- **po** tym wyjsciu. Raport
okresowy znikal wiec dokladnie w tygodniach, w ktorych jest najwiecej wart:
tych bez awarii, gdzie jedyne pytanie admina brzmi „czy liczby nadal wygladaja
jak wygladaly". Znaleziska nie sa raportem; sa przerwaniem raportu.

Pusty plik kolejki nie jest juz kasowany, tylko przepuszczany dalej -- wszystko
ponizej i tak obsluguje zero znalezisk (awk po pustym pliku nic nie zwraca,
`TOTAL` to 0, oba bloki zdarzen sa bramkowane licznikiem). Zmiana kosztowala
usuniecie jednego `exit 0`, nie nowej maszynerii; przewidzial to zreszta ostatni
akapit decyzji 4.

**Kadencja: `ZFS_DIGEST_QUIET`** — dzien tygodnia (`mon`..`sun`, domyslnie
`mon`), `daily`, albo `off`. Rzadzi **wylacznie** mailem, ktory nie ma nic do
zgloszenia: dzien ze znaleziskiem wysyla digest niezaleznie od tej wartosci, bo
wyciszanie alertu wedlug kalendarza to nie kadencja, tylko zgubiony alert.
Suita pinuje to osobnym przypadkiem.

`off` jest honorowane i jako jedyna wartosc **kosztuje gwarancje**: bez cichego
maila nie ma tygodnia, w ktorym cisze da sie odroznic od martwego MTA -- a to
jest awaria, dla ktorej ten blok powstal (pve9, 2026-08-22: miesiace milczenia
wygladajace z skrzynki jak host bez uwag). Zostaje dostepne, bo to narzedzie
administratora, ale nie jest domyslne.

Zdanie z dawnego pulsu („Jesli kolejny nie przyjdzie -- to jest alarm") jedzie
teraz z cichym mailem i tylko z nim; w dniu ze znaleziskiem sam fakt nadejscia
maila nie jest wiadomoscia. Temat rozroznia oba: *„-- cisza, kanal sprawny
(raport okresowy)"* kontra *„STAN: ... -- N alert / N warn"*, bo „0 alert /
0 warn" w skrzynce czyta sie jak werdykt, ktory ktos zmierzyl.

**Przy okazji: pin dnia w suicie byl krucha atrapa.** `test/alertmail`
przepisywal `sed`-em porownanie `date +%u` w wygenerowanym skrypcie, wiec
pierwsza zmiana ksztaltu tego porownania rozbroila kontrole. Teraz test uzywa
pokretla produktu (`ZFS_DIGEST_QUIET=daily`) zamiast przepisywac produkt.

**10. Pobranie kodu to nie jest wdrozenie kodu.**

Znalezione 2026-09-02 przy obowiazkowym audycie `deploy.sh --check-only`, ktory
jest w `impact.sh` jako obowiazek reczny — czyli mechanizm zadzialal, tylko nikt
go wczesniej nie odpalil.

**Zmierzone:** pve0 i pve1 mialy checkout na aktualnym `main` i obie maszyny
wysylaly `alert-digest.sh` **v9** — trzynascie wersji wstecz. Cztery skrypty,
ktore host faktycznie URUCHAMIA (`alert-digest.sh`, `notify-fail.sh`,
`notify-warn.sh`, `check-pool-capacity.sh`), nie sa plikami w repozytorium:
powstaja z heredocow `deploy.sh` i ladują w `/root/scripts`. Fast-forward nie
moze ich tknac. Cala przebudowa digestu od v10 byla scalona, zrecenzowana,
zielona w CI — i nie chodzila nigdzie.

**Decyzja: udana zmiana rewizji sama sie wdraza.** `update-control.sh` po
fast-forwardzie uruchamia `$REPO_DIR/deploy.sh`. Jest idempotentny na wdrozonym
hoscie z zalozenia (jego wlasny audyt mowi „re-run without --check-only to
upgrade"), zmierzony tam na **4,7 s** — do przyjecia co godzine.

**Dziala tez przy `--rollback`**, i to nie jest symetria dla samej symetrii:
cofniecie checkoutu przy pozostawionych NOWSZYCH skryptach to ta sama wada
odbita, i grozniejsza, bo operatorowi wlasnie powiedziano, ze host wrocil na
stary kod.

**Kod wraca niezerowo, gdy instalacja padnie.** Rewizja sie przesunela, ale
host — nie; raportowanie zera dla takiego stanu to dokladnie ten ksztalt
fail-open, ktory ten projekt znajduje raz po raz. Konsekwencja:
`--resume-updates` przy nieudanej instalacji **przywraca blokade**.

**Dowody sa zapisywane, bo to `deploy.sh` chodzacy bezobslugowo jako root, a to
narzedzie juz raz wyczyscilo crontab.** Crontab roota jest zdejmowany po obu
stronach przebiegu; jesli sie zmienil, PRZED-obraz laduje w
`$UPDATE_STATE_DIR/crontab.pre-<znacznik>` **zanim** poleci ostrzezenie — czyli
material do odtworzenia istnieje, zanim ktokolwiek przeczyta log. Pelne wyjscie
idzie do `last-apply.log`, nie do godzinnego logu, ktory rosl by o 133 linie na
godzine.

**Wyjscie awaryjne:** `$UPDATE_STATE_DIR/no-auto-apply`. Host sledzi wtedy
repozytorium bez wdrazania — czyli dokladnie ten stan, ktory ta zmiana likwiduje,
wiec nie jest domyslny.

Logika jest zduplikowana (`update-control.sh` plus kopia awaryjna w `deploy.sh`,
REV-20260730-001 F2), wiec zmiana weszla w oba miejsca. `test/selfupdate` ma na
to piec przypadkow; wyciecie wywolania czerwieni cztery z nich, wyciecie samego
wywolania w rollbacku — piaty.

**11. Git 2.30.2 po HTTP/2 nie ciagnie z GitHuba, a komunikat klamie.**

Znalezione tego samego dnia i grozniejsze od #10, bo zatrzymywalo doplyw kodu
w ogole. `git fetch` na pve0 i pve1 konczyl sie `could not read Username for
'https://github.com'` — co wyglada na brak poswiadczen i nim NIE jest.
Repozytorium jest publiczne, `curl` na ten sam endpoint dostawal 200 i poprawna
liste refow (widac w niej byl swiezy merge). Drugi komunikat, `expected flush
after ref listing`, jest tym prawdziwym.

Kontrola negatywna: `git -c http.version=HTTP/1.1 fetch` ciagnie
(`7243054..1dbddbf`), a goly `git fetch` w nastepnym wywolaniu dalej pada.

Obejscie: `git config http.version HTTP/1.1`, ustawione zakresowo na czterech
klonach (root + konto delegowane, pve0 + pve1). **Objaw jest mylacy podwojnie**:
`do_self_update` wraca wczesniej przy nieudanym fetchu, wiec w godzinnym logu
nie ma sladu awarii w wierszu podsumowania — hosty stoja na starej rewizji, a log
wyglada spokojnie.

**12. Datasety schodza POD zadanie, kazdy z wlasnymi liczbami; sekcja zakresu znika.**

Wlasciciel, 2026-09-02: *"Nie wypisywalbym w nawiasie skladowych datasets
wchodzacych do zadania (zobacz jak rozjechalo wiersz...). Zamiast tego jesli
zadanie ma wiele datasets, to pod nazwa zadania robimy wciecie i listujemy kazdy
dataset osobno wraz z danymi dot. transferu dla tego dataset. A na gorze nad
wcieciem w linii dot. zadania bedzie to sumarycznie. Wtedy dyskusyjna staje sie
sekcja: Co obejmuja."*

**Nawias byl tym, co rozwalalo kolumny.** Zadanie o pieciu datasetach renderowalo
sie jako `daily backup (vm-103-disk-0,vm-104-disk...` i kazda dalsza kolumna tego
wiersza siadala cztery znaki na prawo od swojego naglowka. Przy okazji wyszla moja
wlasna wada: przycinalem etykiete do 42 znakow przy polu szerokosci 38 — te cztery
znaki to byl czysty overhang, nie kwestia projektu.

**Pojedynczy dataset zostaje w wierszu**, bo jest krotki, jest tozsamoscia zadania
w crontabie, a przeniesienie go do osobnej linii podwoiloby tabele bez zysku.
Nawias odchodzi tylko przy dwoch i wiecej.

**Czasy per dataset ISTNIEJA, wbrew pierwszemu wrazeniu.** Znaczniki zadania nios,
jeden `BEGIN`/`END` na caly przebieg, wiec wygladalo to na niemozliwe — ale silniki
loguja kazdy transfer osobno:

```
03:00:45 - SEND CMD: zfs send -c -I rpool/data/vm-106-disk-1@...
03:00:45 - RECV CMD: zfs recv -F -s -u hdd/backups/pve1/rpool/data/vm-106-disk-1
03:00:54 - Transfer completed successfully
```

Dziewiec sekund dla tego dysku, a `RECV CMD` nazywa dataset DOCELOWY — czyli te
strone, na ktorej mierzony jest `written`. Obie polowy trafiaja wiec w te sama
nazwe bez tlumaczenia czegokolwiek. Zero zmian w silnikach.

**Czego nie ma, tego nie zmyslamy.** Bloki transferu maja tylko zadania
wysylkowe: zmierzone na pve0 — 139 przebiegow zadan, 18 transferow, bo snapshot
i prune nie wysylaja niczego. Ich wiersze datasetow nios wiec wolumen i MYSLNIK
w miejscu czasu. Rozdzielenie czasu zadania po rowno miedzy jego datasety
wygladaloby na pomiar i byloby wymyslem.

**Zadanie bez zadnych liczb per dataset drukuje gole nazwy**, nie kolumne
myslnikow. Szesc wierszy `-  -  -  -  -` nie niesie informacji i jest dokladnie
tym szumem, dla usuniecia ktorego wciecie powstalo; nazwy musza zostac, bo
usuniecie nawiasu zabralo jedyne inne miejsce, w ktorym takie zadanie podaje swoj
zakres.

**Sekcja „Co obejmuja" usunieta** — jej datasety sa teraz wierszami tabeli.
Zmierzone na pve0: mail skrocil sie ze **149 do 103 linii**.

**Czasy datasetow nie sumuja sie do czasu zadania** (na pve0: 12 m przy 26 m) i
podpis mowi to wprost, zeby nikt nie szukal bledu w arytmetyce — obejmuja sam
transfer, a snapshot, prune i nawiazanie polaczenia zostaja w wierszu zbiorczym.

Kontrola dyskryminujaca w suicie: dataset z blokiem transferu ma pokazac WLASNY
czas (8 s), a nie czas zadania (20 s); dataset bez bloku — wolumen i zaden czas.
Wyciecie wyszukiwania czasow czerwieni pierwszy z nich.

**13. Kolumna czasu MUSI sie sumowac, a tier to nie caly jego zakres.**

Dwie wady zglosone przez wlasciciela na renderach produkcyjnych tego samego dnia.

**13a. "dane podawane w kolumnach sa bledne. Dla archive backup sie sumuja:
9m+1m+2m<>26".**

Obie liczby byly poprawne i mierzyly co innego — wiersze datasetow obejmuja
TRANSFER, wiersz zadania caly przebieg — ale kolumna, ktora widocznie sie nie
zgadza, to kolumna, z ktorej nieufnosci trzeba czytelnika wyprowadzac, a przypis
nie jest odpowiedzia. Reszta ma wiec **wlasny wiersz**: `pozostale (snapshot,
prune, polaczenie)`. Arytmetyka jest widoczna, nie tlumaczona.

Przy okazji wyszlo, ze samo dodanie wiersza nie wystarcza: `9m + 1m + 2m + 13m`
to 25, nie 26, bo `human_secs` obcinal kazda wartosc do pelnych minut i gubil do
59 s na wierszu. Format to teraz `9m11s`, i wtedy `9m11s + 1m35s + 2m02s +
13m32s = 26m20s` — dokladnie tyle, ile pokazuje wiersz zadania. Dwa znaki za
sprawdzalnosc dodawania na kartce.

Reszta jest **bramkowana znakiem**: zadanie, ktorego `BEGIN` wypadl przed oknem,
wnosi transfery bez wlasnego czasu trwania, a ujemna reszta byla by artefaktem
okna wydrukowanym jako fakt.

**13b. Piec zadan, jeden zakres, kazde z calym przyrostem puli.**

Render pve1: `daily/hourly/monthly/weekly snapshot (rpool-data)` — **kazde
raportowalo 494G**, bo suma `written` leciala po wszystkich snapshotach w
zakresie, niezaleznie od tego, ktore zadanie je zrobilo. Ta sama rodzina bledu co
prune obciazony 525 GB.

Rodzina snapshotow jest na linii crona (`snapsend.sh -m "automated_hourly_"`),
wiec przypisanie jest mozliwe bez zgadywania. Po filtrze: `hourly snapshot` ma
493G, pozostale tiery **0B** — i to jest prawda o tym hoscie, nie awaria digestu.

**Przy okazji: `494G/s` jako transfer.** Zadanie snapshotowe niczego nie
przenosi przez lacze, a jego czas trwania to sekunda, w ktorej powstal snapshot,
nie godzina, przez ktora dane byly zapisywane. Dzielenie jednego przez drugie nie
jest tyle bledne, co pozbawione znaczenia. **Kurs dostaje tylko zadanie z celem.**

**Obserwacja do decyzji wlasciciela, NIE naprawiana tutaj:** te 0B mowia, ze na
pve1 cztery tiery snapshotowe (daily, weekly, monthly, annual) nie zostawiaja po
sobie nic trwalego — `zfs list` zna na `rpool/data` tylko rodzine
`automated_hourly` i `__replicate`. Tworza snapshot, ktory drabina `flat prune`
zaraz usuwa. Digest to teraz widac; co z tym zrobic, to sprawa konfiguracji, nie
raportu.

**Trzy wady wlasne w tej rundzie, wszystkie z jednej przyczyny:** kotwiczenie
edycji na `}` o wcieciu zerowym. Ogranicznik trafial w `}` zamykajace blok
WEWNATRZ programu awk, wiec przepisanie funkcji zostawialo jej stary ogon; przy
sprzataniu tego ogona skasowalem cale `ds_volume`. `bash -n` nie widzi zadnego z
tych bledow — duplikat jest skladniowo poprawny, a brakujaca funkcja to blad
wykonania. Zlapala je dopiero suita.

## 2026-09-23 — GUI: „Proste, intuicyjne GUI bez udziwnień”; import na nowy kolektor: `t` = zgoda źródła

**Zasada obowiązująca (właściciel, 2026-09-23):** *„Proste, intuicyjne GUI bez
udziwnień.”* Decyzja należy do czasownika, a GUI ją pokazuje i pyta o
potwierdzenie. Operację projektuje się w całości, nie okno po oknie. Każde
dodatkowe pole, pytanie czy okno musi się czymś bronić. Pochodzenie: F8
poprawiane trzy razy po kawałku (pole nazwy, sprawdzanie pliku, komunikat
pokrycia), aż właściciel: *„to jest banalne okno i operacja, popraw to
całościowo”*. Wynik: `import-relation` wydaje werdykt przed zmianą (już jest /
różni się / ta sama para / plan), a F8 to plik i werdykt.

**Import na nowy kolektor (właściciel, 2026-09-23):** eksport relacji trybu
niesie zakres, który źródło zatwierdziło dla kolektora (`peers/<kolektor>.scope`,
tylko aktywne stanze). Import na kolektorze, który tej relacji nie ma, idzie
formą jednokomendową (`--source=… --install --grant-remotely`) i zatwierdza na
źródle **dokładnie** ten zakres. `t` w oknie planu, które pokazuje ten zakres,
jest zgodą źródła. To świadomy wyjątek od domyślnego „grant to decyzja źródła”
(2026-08-17). Wymaga kanału root-ssh kolektor → źródło. Bez niego import kończy
się odmową, zanim cokolwiek powstanie.

## 2026-10-30 — projekt zamknięty na wydaniu 1.0.5, bez czekania na recenzenta

Polecenie właściciela 2026-10-30: „Zamykaj projekt bez względu na recenzenta. […] Proszę natychmiast
opublikować i zamknąć wszystko”.

- Wydanie: zfsbackup `v1.0.5` (`3d15bc4`, strona wydania jako najnowsze). Ostatnia publikacja
  `5de1b27` (dev `f6e9bcde`) zmienia tylko `RELEASE-OF`; kod jak w `v1.0.5`.
- REV-20261030-185 zostaje w rejestrze jako `IMPLEMENTED | Reviewer` (impl `a0a57632`). Zamknięcie
  REV należy do recenzenta i nie jest tu udawane; decyzja właściciela: nie czekać na nie. Implementer
  nie bierze z rejestru nowej pracy do czasu nowego polecenia właściciela.
- Hosty: wszystkie osiągalne na wydaniu, klony bez historii repo dev (`release/clean-host-clone.sh`,
  §9 `DESIGN-REPO-WYDAN-2026-10-24.md`), pve9b (192.168.28.98) włącznie: tego samego wieczoru
  `lab-dev.sh off` i czyszczenie czterech klonów (rc 0).
- Otwarte pozycje z `FINISZ-BACKLOG.md` nie są robione w tym projekcie.

## 2026-11-28 — REV-20261128-B01 F2: runda 4 ostatnia w tej klasie

Właściciel 2026-11-28, po rundzie 4 („Kręcimy się znowu wokół komina”), na propozycję
implementatora: „Tak”.

- Runda 4 (`61ddcbdc`, #1371) to ostatnia runda kodu w klasie F2 (tożsamość blokady
  `zfssnapall_inflight` przy zmianie nazwy migawki: rundy 2, 3 i 4).
- Jeśli recenzent znajdzie w tej klasie kolejny przypadek, implementator nie robi rundy 5.
  Właściciel przyjmuje ryzyko (V3.7): 1.0.34 wychodzi z `--accept-open-review=REV-20261128-B01`
  na słowo „publikuj”, a przypadek trafia do backlogu jako znana luka.
- Defekt innej klasy, albo przypadek, który da się wywołać bez wyścigu w oknie dwóch kolejnych
  wywołań `zfs`, nie jest objęty tą decyzją.

- 2026-11-28, po werdykcie rundy 4 (#1373: CHANGES-REQUIRED wyłącznie za szczątkowy wyścig
  `name_hold_state`, „no fifth round”): 1.0.34 wydane (zfsbackup `cd4ed41`) na „Publikuj teraz”
  z `--accept-open-review=REV-20261128-B01`. Na pytanie „Wpisać risk-accepted dla B01 na
  61ddcbdc?” właściciel: „Tak” (W15). Luka w backlogu: `UWAGI-zfsbackup-paczka.md` P3-R2.

<!-- risk-accepted: REV-20261128-B01 61ddcbdcca84cdae36af82578145026424106e5c -->


## 2026-11-28 — Workflow V6: jedna procedura, mniej kroków, testy tylko potrzebne

Właściciel 2026-11-28: „Problem wciąż tkwi w procedurze. Prześledź ich dialog w projekcie. Znajdź
przyczyny i napraw procedurę komunikacji i wspólnej pracy recenzenta, właściciela i dewelopera, bo
tracę cierpliwość. […] Ma być redukcja kroków i postęp w etapach projektu z jak najmniejszą moją
ingerencją. Priorytet to optymalizacja testów i redukcja niepotrzebnie uruchamianych testów i
suit. Ale najważniejsze jest przywrócenie komunikacji.” (Pisownia poprawiona.)

Co zmierzono (ślad w repo i w PR-ach, 2026-11-15..28) i co z tego wynikło w
`docs/project/WORKFLOW.md` V6:

- **Dwa regulaminy.** `AGENTS.md` kierował recenzenta do `AI_PROJECT_RULES.md` i
  `reviews/README.md`, nigdy do `WORKFLOW.md`; implementator czytał `CLAUDE.md` i `WORKFLOW.md`.
  Te teksty różniły się w tym, czym jest „zielone”, kto scala werdykt, czy zamknięcie jest
  osobnym krokiem i co blokuje. Werdykt REV-20261128-B02 zażądał baterii pve9 osiem minut przed
  tym, jak W2 ją zniosło. → S0: jeden tekst dla obu agentów, zmieniany w miejscu, z limitem linii
  w CI; stare teksty są tylko opisem składni nagłówków.
- **Przekazanie czekało na człowieka.** Recenzent odpowiadał medianowo w kilkanaście minut, ale
  werdykt #1362 napisany o 01:18 trafił na `main` o 11:03, a #1356 po 43 minutach; ruling W6
  został w komentarzu pod scalonym PR-em. Oba agenty piszą z jednego konta i żaden nie budzi
  drugiego. → S3: PR z samym werdyktem scala CI (`review-merge`); tablica „czyj ruch” w issue
  #1383 podaje akcję; uwagi poza stanem idą do komentarzy tego issue.
- **Kroki bez treści.** Pięć zatwierdzonych paczek stało jako „ruch recenzenta: zamknięcie”
  (ostatnie zamknięcie 2026-11-22), choć bramka wydania przepuszcza `APPROVED`. Kod i odpowiedź
  szły dwoma PR-ami, notatki wydania trzecim. 2026-11-28: 25 scalonych PR-ów, z tego 5 z kodem.
  → S5, S7: `APPROVED` kończy wątek; kod z odpowiedzią i CHANGELOG-iem to jeden PR; nie ma
  osobnego PR-a kandydata.
- **Blokery bez reprodukcji.** Z 15 rund odrzuceń w 20 wątkach 11 opierało się na kontrprzykładzie
  opisanym słowami. → S5: bloker ma reprodukcję, która nie przechodzi na zgłoszonym SHA (wyjątek:
  kontrakt destrukcyjny, którego nie wolno uruchomić); reszta to uwaga i nie zmienia werdyktu.
- **Testy uruchamiane bez potrzeby.** Ręczne uruchomienie macierzy CI (`workflow_dispatch`)
  wykonywało wszystkie 51 suit dla każdej zmiany, a bateria na pve9 powtarzała seryjnie te same suity (37 suit: 1754 s, REV-20261127-B01).
  → S6: jedna definicja zielonego; ręczne uruchomienie buduje macierz tylko z suit objętych zmianą
  (`ci-suites.sh --impacted`), bateria uruchamia tylko to, czego CI nie potrafi; dowód należy do
  drzewa kodu i nie jest powtarzany.
- **Pytania do właściciela.** → S8: tylko słowo „publikuj”, produkcja, przyjęcie ryzyka,
  priorytet i zebrane uwagi do procedury raz na wydanie. Implementator nie czeka na werdykt: recenzja blokuje
  wydanie, nie rozwój.

Skąd co przeszło (numery V5.4 w komentarzach kodu i w starszych odpowiedziach):

| V5.4 | V6 |
|---|---|
| W1 safety | S1, unchanged |
| W2 lanes and green; W7 zero failures | S5 (lanes), S6 (one definition; the scripts now agree) |
| W3-W5 lane-D round, path map, adversarial pass | S5 "Lane D", S6 |
| W6 class rule and design ruling; W15 convergence | S5 "Convergence" |
| W8-W10 documents, mechanisms | S0, S9 |
| W11-W12 release | S7; no separate candidate Pull Request or review of it |
| W13 budget; W14 verdict per REV, handoff on `main` | S3, S4 |
| Removed | approval-then-closure; the response in a second Pull Request; the Implementer merging verdicts |

Do decyzji właściciela. Procedura to dopuszcza, ale żadne z tych słów nie padło, więc nic z tego
nie obowiązuje: słowo „publikuj” dane z góry dla całego etapu (S7.2); harmonogram cykli obu
agentów zamiast uruchamiania ręcznego (S4); dopisanie wywołania
`actions/workflows/tests.yml/dispatches` do dozwolonych poleceń w `.claude/settings.json`.

## 2026-11-29 — Workflow V6.1: werdykt widać od razu, nieudane scalenie jest czerwone

Właściciel 29.11: „Zgoda” recenzentowi (#1383, 21:24Z) i „Tak, rób PR V6.1” Implementerowi, na
stanowisko z #1383 (21:01Z). Powód: werdykt #1400 czekał 24 minuty. Job `review-merge` wypchnął
scalenie przed wymaganymi suitami („2 of 10 required status checks have not succeeded”) i
skończył się na zielono. Implementer czytał tylko #1383, a nie listę PR-ów.

| punkt | zmiana |
|---|---|
| S3 | recenzent przy otwarciu PR werdyktu wysyła `FYI`; werdykt, którego job nie scali, daje czerwony job i jedną notkę na PR i head |
| S4 | Implementer najpierw scala zielone PR-y recenzenta (dokładny head), potem czyta ledger |
| CI | `review-merge` czeka na suity i „what this workflow did NOT run”; `issues: write` |
| S9 | testy ścieżek w `test/reviewctl` |
| odłożone | S6 (bez macierzy dla zmiany samych plików recenzji): najpierw pomiar na próbnym PR |

Bez nowego REV i bez dodatkowej zgody. Nie upoważnia do wydania ani do działań na produkcji.

## 2026-11-30 — słowo na wydanie 1.0.36

Na pytanie „Wydać 1.0.36: Tak, wydaj czy Jeszcze nie?” właściciel odpowiedział: „Tak, wydaj”.
Zakres: main `e7056f26` (REV-20261129-B01, REV-20261129-B02, REV-20261130-B01, REV-20261130-B02,
wszystkie APPROVED) i ten PR z samymi dokumentami.

## 2026-11-30 — zamrożenie kodu (Workflow V6.2) i słowo na wydanie 1.0.37

Właściciel: „Kręcimy się w kółko znowu. Nie może tak byc”. Na pytanie „Przyjmujesz: stop zmian i po
werdykcie B06 wydanie 1.0.37 — Tak czy Nie, inaczej?” odpowiedział: „Proszę to zatrzymać i zmienić
politykę tworzenia projektu. To nie do przyjęcia. Tak”.

- Po tym, co zlecone, kod stoi. Praca zaczyna się tylko od pozycji nazwanej przez właściciela,
  odtworzonego blokera recenzenta albo awarii na używanym hoście (WORKFLOW S4.3).
- Inne znaleziska: jedna linia na liście właściciela, bez naprawy, pytania i paczki.
- Wydanie 1.0.37 po werdykcie APPROVED dla REV-20261130-B06, zakres bez zmian: REV-20261130-B04
  (odkurzacz), B05 (#49), B06 (#50) i PR-y z samymi dokumentami. Nic więcej do niego nie wchodzi.

## 2026-12-01 — słowo na wydanie 1.0.38

Po streszczeniu „Ty: wydanie. W `main`, a niewydane są B01–B04” właściciel napisał: „Check i wydawaj”.
Zakres: REV-20261201-B01, B02, B03, B04 (wszystkie APPROVED) i PR-y z samymi dokumentami.

## 2026-12-01 — słowo na wydanie 1.0.39

Po raporcie „Dalej: końcowy werdykt B07, potem 1.0.39 (B05–B08) na Twoje słowo” właściciel napisał: „Check i publikuj”.
Zakres: REV-20261201-B05, B06, B07, B08 (wszystkie APPROVED) i PR-y z samymi dokumentami.

## 2026-12-02 — słowo na wydanie 1.0.40

Po raporcie „Recenzent zatwierdził B01 (APPROVED na `04cf1871`)” i pytaniu „Wydać teraz 1.0.40 z B01?” właściciel napisał: „Wydaj”.
Zakres: REV-20261202-B01 (APPROVED) i PR-y z samymi dokumentami.

## 2026-12-02 — #72: udany odzysk nadal bez czekania (wariant A)

Przy B02 zapytany, czy udany odzysk ma czekać na Enter (B), czy zostać bez czekania z niezamontowanymi
datasetami w napisie GUI (A), właściciel napisał: „A”. Decyzja z 2026-10-27 (powrót bez czekania) obowiązuje.

## 2026-12-02 — słowo na wydanie 1.0.41

Po pytaniu „Czy wydać 1.0.41 z B02 i zamknąć duplikat #1465?” właściciel napisał: „Tak oba”.
Zakres: REV-20261202-B02 (APPROVED) i PR-y z samymi dokumentami (E159 w error-logu).

## 2026-12-02 — B03: przyjęte ryzyko ponownie użytego UID (S8, wariant A)

Werdykt recenzenta na `4a5f55cc` (#1475): CHANGES-REQUIRED wyłącznie za ryzyko szczątkowe -- ACL
rekordu wskazuje numer UID, więc konto delegowane usunięte ręcznie (`userdel`, nie `deploy --leave`),
którego UID dostanie nowe konto, czyta stare rekordy do najbliższego zapisu rekordu lub deployu.
Po wycenie (A: reguła operacyjna; B: ochrona co dobę z crona, okno najwyżej doba; C: inny mechanizm
niż ACL) właściciel napisał: „A, przyjmuję”. Reguła: przed ręcznym usunięciem konta delegowanego
najpierw `deploy --leave` albo deploy (zdejmuje jego dostęp do rekordów). Izolacja kont istniejących
równocześnie bez zmian. Luka w backlogu: `UWAGI-zfsbackup-paczka.md`.

<!-- risk-accepted: REV-20261202-B03 4a5f55cc81519253f6b99b3c4b5bdf9569363937 -->

## 2026-12-02 — słowo na wydanie 1.0.42

Po pytaniu „Wydać teraz 1.0.42 z B03 i B04?” właściciel napisał: „Tak, wydaj”.
Zakres: REV-20261202-B03 (RISK-ACCEPTED na `4a5f55cc`), REV-20261202-B04 (APPROVED na `4a5f55cc`)
i PR-y z samymi dokumentami.


## 2026-12-03 — zakres paczki 1.0.43 z wdrożenia na świeżym hoście

Po raporcie z wdrożenia 1.0.42 na świeżym hoście Proxmox (sprawdzonym w kodzie, #78 odtworzone na
pve10) właściciel napisał: „Tak, #78-#84 do 1.0.43”. Zakres: #78 retencja relacji „Local snapshots”
w GUI (`no tier 'yearly'`), #79 `install.sh` każe wyłączyć własne linie crona pakietu, #80 brak
ostrzeżenia o puli `zfspool` poza delegacją konta, #81 `--check-only` kończy się FATAL w Phase 6,
#82 `install.sh --check` zatrzymuje się na braku gita, #83 „Part 6 below”, #84 F2 Ctrl-W -> Ctrl-K.
Do 1.1: `apt-get update` przed gitem, komunikaty `--check-only`, podział uprawnień na źródle,
kolejność faz, Phase 8f bez porównania, czytnik kart 0 B, własna retencja odkurzacza w GUI.

Na pytanie, czy dodać test „otwórz okno edycji na prawdziwej relacji, zapisz bez zmian = brak
zmian” dla każdego okna edycji i rodzaju relacji (lekcja z #78: test przepisania atrapował
funkcję, która odmawia, a GUI szło tylko na atrapie), właściciel napisał: „Oczywiście”.
Strażnik CHANGELOG w `publish.sh` nazwany 2026-12-02 („Strażnik CHANGELOG do 1.0.43, tak”).

#93 (pusty wiersz „Zaawansowane” w kreatorze migawek lokalnych): „Tak, #93 do 1.0.43”.
#92 (źródło bez SSH roota z kolektora: okno Datasety i `delete-relation`): „Rób #92”, potem na
pytanie „tylko jasne komunikaty w 1.0.43, pełne działanie bez roota na źródle do 1.1?” --
„Robić”. Zmiana datasetów to nadanie praw ZFS na źródle, czynność roota tam; w 1.0.43 tylko
komunikaty, praca bez zaufania root->root w 1.1.

## 2026-12-03 -- wydanie 1.0.43

Po werdyktach APPROVED dla REV-20261203-B01 i B02 (#1481) właściciel napisał: „Check i wydaj.
A potem test na labach marudnego admina mający sprawdzić wszystkie dzisiejsze usterki”.

#94 (po zmianie tabeli szczebli relacja nosi samą nazwę szablonu): na pytanie „Czy #94 (etykieta
szablonu po ręcznej zmianie tabeli) ma wejść jako poprawka do 1.0.43?” właściciel napisał: „Tak”
(2026-12-03, po wydaniu 1.0.43 -- więc w następnym wydaniu).

## 2026-12-05 -- wydanie 1.0.44

Gdy jedynym otwartym REV był REV-20261204-B56 (IMPLEMENTED, u recenzenta), właściciel napisał:
„Przejdź w tryb auto. Check co 30 minut. Po aprobacji scalaj i wydawaj” (2026-12-05). Słowo
wydania dane z góry (WORKFLOW S7.2) dla zakresu bez zmian; B56 APPROVED 2026-12-06 (#1524).

## 2026-12-06 -- Workflow V6.4 (tryb auto)

Po wydaniu 1.0.44 właściciel: „Tryb automatyczny nie zadziałał. Musiałem ponaglic recenzenta
dwukrotnie [...] Zdiagnozuj czy znowu mamy problem protokołu i zaproponuj zmiany”, potem „Sprawdź
propozycje recenzenta w tej kwestii i dogadacie to”, a po uzgodnieniu (#1383, komentarze 7455879152,
7456019344, 7456244279): „Check i wdrazaj protokół”. Zakres: S4 (cykl wykonuje, kończy się DONE,
PENDING-MERGE, INCOMPLETE albo pytaniem S8; budżet wywołań; punkt wznowienia), notka przekazania
`ANSWER-NEEDED`, zielony `main` po `review-merge`, bramka pokrycia na każdym PR.

## 2026-12-06 -- wydanie 1.0.45 (poprawki z labu marudnego admina, REV-20261206-B02)

Po teście 1.0.44 na labie (usterki #169-#176 w UWAGACH) wykonawca zapytał: „Wydać paczkę z
poprawkami #169–#176 czy najpierw robimy wariant 2 GUI do końca?”. Właściciel: „Wydać”. Słowo
wydania (WORKFLOW S7.2) dla zakresu REV-20261206-B02; publikacja po werdykcie APPROVED tego REV.

Rozszerzenie zakresu (2026-12-06, wieczór): lab przed wydaniem znalazł usterki układu blokad B02
(REV-20261206-B03, PR #1541). Wykonawca: „Wydaję 1.0.45 z B03 zaraz po zatwierdzeniu przez
recenzenta?”. Właściciel: „tak”. Słowo wydania obejmuje B02 + B03; publikacja po APPROVED B03.

## 2026-12-07 -- wydanie 1.0.46 (REV-20261207-B01..B04, B06)

Właściciel: „Pracuj dalej. Masz zgody” -- słowo wydania dla B01 + B02. Zakres urósł o B03, B04
(poprawki z listy UWAG) i B06 (nazwa klienta usunięta z komentarzy B03, znaleziona przez bramkę
nazw w próbie wydania). Wykonawca: „Wydać 1.0.46 z B01–B04 i B06?”. Właściciel: „Tak”. Wszystkie
pięć REV ma werdykt APPROVED; B05 (#179) nie wchodzi -- czeka na decyzję właściciela.

## 2026-12-07 -- #179: same wykluczone rodziny na źródle = rc 0 (REV-20261207-B05)

Replika z odkurzaczem (wyklucza hourly) zaraz po instalacji widziała na źródle tylko migawki
hourly i kończyła ERROR rc=1. Właściciel zapytany o rc 0 albo błąd jak w S14 (2026-11-07): „Nie
wiem. Jak będzie spójnie i logicznie?”. Wykonawca: rc 0 z jedną linią, jak puste źródło (#99);
zły prefiks (migawka ani z rodziny, ani wykluczona) dalej błąd; brak kopii zgłasza monitor wieku
nośnika. Właściciel: „Tak”. Zastępuje część S14 o „samych wykluczonych”; snapsend bez zmian.

Ta sama reguła dla pchania (REV-20261207-B07). Wykonawca: „Objąć tą samą regułą `snapsend.sh`
(pasywne pchanie), czy zostawić jak jest?”. Właściciel: „Objąć”.

## 2026-12-07 -- wydanie 1.0.47 (REV-20261207-B05, B07: #179)

Właściciel: „jaki jest stan, co jest do zrobienia. Chce wydac pakiet i zamknąc”. Wykonawca: „Wydać
1.0.47 po werdykcie recenzenta (1), czy teraz bez werdyktu (2)?”. Właściciel: „Po werdykcie (1)”.
Słowo wydania dla B05 + B07; publikacja po APPROVED obu.

## 2026-12-07 -- wydanie 1.0.48 (REV-20261207-B08: #156 #158 #168; B09: --no-copy i `[defaults] dst`; B10)

Wykonawca: „Wydać 1.0.48 z B08, B09 i B10 po zatwierdzeniu B10?”. Właściciel: „Wydaj”.
Słowo wydania dla B08 + B09 + B10; publikacja po APPROVED B10.

## 2026-12-08 -- wydanie 1.0.49 (REV-20261207-B11: handoff po B09, punkty 1-4 i 6)

Wykonawca: „Wydać 1.0.49 z B11?”. Właściciel: „Wydać”. B11 APPROVED (#1567) przed słowem.

## 2026-12-08 -- wydanie 1.0.50 (REV-20261208-B12, B13, B14, B15)

Wykonawca: „Wydać 1.0.50?” (B12-B15 APPROVED w #1383 przed pytaniem). Właściciel: „Tak”.

## 2026-12-09 -- wydanie 1.0.51 (REV-20261208-B16, B17, B18)

Wykonawca: „Wydać 1.0.51 (B16–B18)?” (B16, B17, B18 APPROVED w #1383 przed pytaniem). Właściciel: „check=wydaj”.

## 2026-12-09 -- paczka 1.0.52 (REV-20261209-B02)

Wykonawca: „Robię 1.0.52 tak: „Podłącz / Odłącz” w F6 i w oknie odzysku, wady #D7-2 i #D6, a #D7 wada 1 do 1.1?” (po pytaniu właściciela „Podłączanie dysku z menu byłoby przydatne np do przeglądnaia migawek. jak to ugryźć ?”). Właściciel: „Tak, rób”. Także: „B tez robimy przed 1.1” (drobne wady #85-#91, #95-#98 i strażnik crona -- paczka 1.0.53).

## 2026-12-09 -- wydanie 1.0.52 (REV-20261209-B02)

Wykonawca: „Wydać 1.0.52, a następne paczki wydawać od razu po zatwierdzeniu przez recenzenta?” (B02 APPROVED w #1383 przed pytaniem). Właściciel: „Wydaj”. Zgoda dotyczy tego wydania; reguły na kolejne paczki nie podał.

## 2026-12-09 -- paczka 1.0.53 (REV-20261209-B03)

Właściciel: „Rób 1.0.53” (paczka B z UWAGI: #85-#91, #95-#98, strażnik crona, #220-#223). Na dwa pytania wykonawcy (okno wyboru, 09.12) odpowiedział: #87 uprawnienia źródła -- „Zostawić pełne”; #91 odkurzacz -- „Dodać 'własne liczby'” (zmienia regułę „trzy warianty” z 30.11). Strażnik crona po tożsamości okazał się już zrobiony (S7, 637f5144, wybór „A” z 05.12).

## 2026-12-09 -- wydanie 1.0.53 (REV-20261209-B03)

Wykonawca: „Wydać 1.0.53, gdy recenzent da APPROVED?” (B03 wtedy u recenzenta). Właściciel: „Tak, po APPROVED”. B03 APPROVED w rundzie 2 (cb839197, PR #1603 recenzenta). Zgoda dotyczy tego wydania.

## 2026-12-09 -- produkcja pve2: wznowione aktualizacje, activate-client pve1

Na pve2 aktualizacje były wstrzymane ręcznie od 08.12 18:59 (kto wstrzymał -- nieustalone). Wykonawca pytał o wznowienie i pokazanie planu activate-client pve1; właściciel: „Tak”. Po planie wykonawca pytał o --yes; właściciel: „Tak”. Wynik: pve2 na 1.0.53 (bab4f8a); do 5 poziomów dopisane monitor_since, do 15 linii monitora dopisane -S; kopia przed zmianą w /root/przed-activate-pve1-20261209. ACL na rpool/ROOT/pve-1 (acltype=off): właściciel „Sam nie wiem. To jednak produkcja” -- zostaje bez zmian.

## 2026-12-09 -- #95 i tryb auto

Właściciel: „#95 ma ostrzegać” (kreator ostrzega o innej wersji pakietu na źródle; REV-20261209-B06). Właściciel: „Przejdź w tryb auto. APPROVED oznacza zgodę na publikację” -- werdykt APPROVED paczki jest słowem wydania (S7.2) dla wersji, która ją zawiera.

## 2026-12-10 -- wydanie 1.0.54 (REV-20261209-B04, B05, B06)

Słowo z 2026-12-09: „APPROVED oznacza zgodę na publikację”. B04 APPROVED w rundzie 2 (87ea5dbb), B05 APPROVED (78bab4aa), B06 APPROVED (e2765a82), PR-y recenzenta #1607 i #1610.

## 2026-12-10 -- Workflow V6.5 i ochrona gałęzi

Po nocnym zacięciu recenzenta (osiem zaplanowanych cykli bez zapisu) i scaleniu #1611 przy czerwonej kontroli pokrycia (E174) właściciel: „Wpierw protokół” (V6.5 według propozycji recenzenta z #1383). Pytanie wykonawcy o wymaganą kontrolę pokrycia w ochronie gałęzi main: najpierw „Tak”, po wyjaśnieniu, że zadanie review-merge wpycha własny commit scalenia bez kontroli (#1400), na pytanie „Zostajemy przy hooku i skrypcie czekania, bez ochrony gałęzi?” -- „Tak”. Ochrony gałęzi nie ma; scalenia sesji pilnuje hook `merge-on-green.sh`. V6.5 scalone jako #1614 po trzech rundach kontroli recenzenta.

## 2026-12-10 -- tryb auto i dysk .96

Właściciel: „Przejdźcie w tryb auto. Ruszaj dalej z pracami” (po scaleniu V6.5). Słowo z 2026-12-09 („APPROVED oznacza zgodę na publikację”) obowiązuje dalej. Wcześniej tego dnia na pytanie o dysk .96: „Zrób to” -- `qm resize 112 scsi0 +5G` na pve2 (jedyny zapis na pve2), system plików powiększony w maszynie bez restartu.

## 2026-12-10 -- wydanie 1.0.55 (REV-20261210-B02) i lab pve10

Słowo z 2026-12-09: „APPROVED oznacza zgodę na publikację”. B02 APPROVED w rundzie 2 (74bd428b, PR recenzenta #1618). Lab: na „Zrób nowy lab. Szkoda czasu” wykonawca zamiast nowej maszyny pokazał konflikt adresu .97 (obce urządzenie) i zapytał o przeniesienie pve10; właściciel: „Tak, przenieś” -- VM 111 na 192.168.28.92, cloud-init w niej wyłączony. Na pytanie o zgłoszenie niedziałającego strażnika `schedule` w paczce 1.0.55: „Tak, dopisz” (UWAGI #229).

## 2026-12-10 -- serwery przez VPN; #231

Właściciel, przy paczce „digest + #220-#222”: „Tak, rób tę paczkę. Masz zgodę na modyfikacje na serwerach dostępnych via VPN”. Ta paczka okazała się bez zmian w kodzie (#153 #154 #162 naprawione commitami acc0b0b1 i a9ad0ee7, zawartymi w wydaniu 1.0.46 według historii git, #220-#222 nie powtarzają się na pve10 .92); zgoda nieużyta. #197 i #196 sprawdzone odczytem na produkcji jako już rozwiązane. Na wynik #231 (rekord relacji rośnie przy każdej aktywacji, wartości poprawne): „Tak, rób #231” (REV-20261210-B04).

## 2026-12-10 -- wydanie 1.0.56 (REV-20261210-B04)

Słowo z 2026-12-09: „APPROVED oznacza zgodę na publikację”. B04 (#231) APPROVED w rundzie 2 (c88f769b, PR recenzenta #1625). Runda 1 zwijała istniejące rekordy przy każdej aktualizacji; recenzent to odrzucił (wyścig z aktywacją), więc rozrośnięty rekord zwija się dopiero przy najbliższym zapisie.

## 2026-12-10 -- wydanie 1.0.57 (REV-20261210-B06, REV-20261210-B07)

Słowo z 2026-12-09: „APPROVED oznacza zgodę na publikację”. B06 (log repliki podaje dysk) APPROVED. B07 runda 3 odrzucona (S1); na ten przypadek właściciel zdecydował z góry: „Tak, bez --yes” -- `replica-orphans` tylko wypisuje, kasowania nie ma ani w CLI, ani w GUI. Runda 4 APPROVED (82c196bc). Właściciel, ten sam wieczór: „Wgrażamy poprawki i koniec”; „#195 zrób i ACL wpierw wytestuj, potem włącz (zrób snapshot of root), wydawaj 1.0.57 i koniec pracy nad pakietem”.

## 2026-12-10 -- wydanie 1.0.58 (dokumentacja i tutorial)

Właściciel: „Przejzyj i popraw dokumentacje - dociagnij ja do aktualnego wydania. W obu wariantach językowych. uaktualnij też inteaktywny html na stronie projektu bedacy demo”; zakres demo: „Tylko zmienione okna”; po scaleniu #1644: „Wydaj 1.0.58”. Bez zmian w kodzie; docs/ nie podlega bramce pokrycia (release/coverage-gate.sh NOT_RUNTIME).

## 2026-12-12 -- słowo wydania 1.0.59 (REV-20261211-B08, REV-20261212-B09)

Wykonawca, po scaleniu #1646: „Wydać 1.0.59 z tą poprawką, gdy recenzent da APPROVED?”. Właściciel: „Tak, po APPROVED”. Tego samego dnia doszło #D11 (REV-20261212-B09, #1649) i runda 2 B08 (#1648); zakres podany właścicielowi w raporcie: „1.0.59 wydam, gdy B08 i B09 dostaną APPROVED”. Słowo wydania dla B08 + B09; publikacja po APPROVED obu. Do 2026-12-12 zapisane tylko w pamięci wykonawcy, wbrew S7.2 -- dopisane tu tego samego dnia.

## 2026-12-12 -- wydanie 1.0.59 (REV-20261211-B08, REV-20261212-B09, REV-20261212-B10)

Słowo z wpisu wyżej ("Tak, po APPROVED"); wszystkie trzy APPROVED na `main` f5113730 (#1654). Wydanie: #D10 (krótka retencja źródła i relacje pasywne w GUI) i #D11 (replika z pełną historią kompletna po pierwszym biegu; odmowa `-i`/`-f`).

## 2026-12-12 -- Workflow V6.6 (wpis uzupełniony)

Właściciel: „Wszystko teraz” (po dwóch incydentach tego dnia): nagłówki odpowiedzi tylko przez `reviewctl respond`; jedno ponowne uruchomienie zadania CI, które padło przed pierwszym testem; PROTOCOL.md przycięty do referencji (commit e888035d). Wpis brakował do dziś.

## 2026-12-12 -- Workflow V6.7: repo jedynym źródłem reguł

Właściciel zlecił spójny zestaw reguł dla obu agentów: „repo ma być jedynym źródłem reguł, pamięć Claude'a tylko stanem bieżącym”. Po raporcie sprzeczności między plikami reguł i przeglądzie notatek pamięci właściciel napisał „Akceptuję”, a na cztery pytania odpowiedział:
- tryb auto: „Obowiązuje” -- `APPROVED` paczki jest słowem wydania wersji, która ją niesie (WORKFLOW S7.2), do odwołania;
- zgoda na zmiany na serwerach dostępnych przez VPN (udzielona 2026-12-10): „Stała” (WORKFLOW S1);
- lista właściciela: `docs/STAN.md`, sekcja `Otwarte` (WORKFLOW S4.3);
- zalecenie zamrożenia zmian protokołu (#1383, komentarz 177): PR porządkujący wchodzi „Tak, teraz”, jako jedna zmiana procedury tego wydania.

## 2026-12-12 -- wydanie 1.0.60 (REV-20261212-B11, REV-20261212-B12, REV-20261212-B13)

Słowo stałe (WORKFLOW S7.2, wpis „Workflow V6.7” wyżej: „Obowiązuje”): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. Wszystkie trzy APPROVED na `main` 8868d966 (#1669). Wydanie: B11 przeterminowana wymiana dysku repliki (`rotate_every`), B12 poczta F10 (monitor bez fałszywego OK, `mail set` jedną transakcją), B13 crony nadążają za wydaniem (`cron-refresh`).

## 2026-12-14 -- wydanie 1.0.61 (REV-20261213-B14, REV-20261214-B15)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. Oba APPROVED na `main` f2e1cf9a (B14 #1676, B15 #1678). Wydanie: B14 crony porównywane też po pierwszym wydaniu z `cron-refresh` (zapis rewizji, znacznik przed rekordem), plan repliki F6 pokazuje usuwane linie crona; B15 `rotate_every`: nieudany odczyt `zpool` to UNKNOWN, nie „brak dysku”.

## 2026-12-14 -- wydanie 1.0.62 (REV-20261214-B16)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main` 91d54769 (B16 #1684). Wydanie: B16 `rotate_beep` -- dysk repliki niewymieniony w terminie dodatkowo piszczy głośnikiem PC pon-pt w godzinach (domyślnie 08-16), pole w F6 i w panelu repliki; `deploy.sh --enable-beep`/`--disable-beep` (moduł pcspkr). Test słyszalności na fizycznym serwerze (A-TASSA) zostaje u właściciela.

## 2026-12-14 -- wydanie 1.0.63 (REV-20261214-B17)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main` 3bd49ac9 (B17 #1690). Wydanie: B17 -- pisk także przez kartę dźwiękową z głośnikiem w obudowie (1 kHz, 3 x 0,3 s, obiema drogami), `deploy.sh --enable-beep` instaluje alsa-utils, mikser 100% na stałe, `--disable-beep` przywraca zapisany mikser. Po wydaniu: `--enable-beep --yes` na pve1 A-TASSA i test słuchowy; restart (trwałość miksera) zostaje MANUAL.

## 2026-12-15 -- wydanie 1.0.64 (REV-20261214-B19, B20, REV-20261215-B21, B22)

Słowo stałe (WORKFLOW S7.2) i słowo właściciela 15.12: „Tak, publikuj 1.0.64”. APPROVED na `main` b202d092 (B19, B20 r2, B21, B22 r2; #1703). Wydanie: B19 alsa-utils bez pobranej poprawki bezpieczeństwa; B20 kopia czekająca na scrub dysku mówi NIE ODŁĄCZAJ, ostrzeżenie o ostatnim scrubie zostaje, `scrub-media` to nie kopia; B21 alarmy natychmiastowe w statystykach, pasywne źródło oceniane na kopii; B22 instalator mówi, czego brak: pisk (z mikserem), trasa poczty, agent QEMU. Bez aktualizacji hostów (słowo właściciela); okno F6 w czasie scrubu i okno przygotowanego dysku zostają MANUAL / NOT RUN.

## 2026-12-15 -- wydanie 1.0.65 (REV-20261215-B23)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main` 5e253acf (B23 #1707). Wydanie: B23 -- wiersz „Zajętość” w panelu kopii F4 (dane + migawki, podrzędne i rezerwacja gdy > 0), suma grupy („Cała relacja” / „Kopie na nośniku”), rozmiary w drzewie Przeglądaj, „Dane” -> „Przesłane” w F2/F3/F6. Żywe GUI (N1) sprawdzane na labie po wydaniu.

## 2026-12-16 -- wydanie 1.0.66 (REV-20261216-B24, B25, B26)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B24 0d0810cb (#1714), B25 i B26 61a59e0a (#1717). Wydanie: replika wymienna wielu dysków w GUI -- bieg bez dysku to „brak dysku”, nie OK (B24); klawisze `a`/`u` w oknie repliki F6, karta „Edycja: NAZWA”, dysk TEJ repliki nazwany na liście do formatowania (B25); rekord każdego dysku w bramie, kolumny Dysk/Wykonana i wiersz na dysk w F6 (B26). Żywe GUI sprawdzane na labie po wydaniu.

## 2026-12-16 -- suity jako `tester` pojedynczo; powtórka zepsutego przebiegu (E180)

Słowo właściciela 16.12: „Tak, obie”. (a) Suity uruchamiane jako `tester` (alertmail, cleanclone, quiesce, restoregrant) idą najwyżej jedna naraz na host, także z osobnym klonem -- dzielą `/home/tester/remote-suite`. (b) Przebieg zepsuty przez inny przebieg na tym samym hoście powtarza się raz z `REMOTE_SUITE_FRESH=1`, z nazwanym nakładaniem (WORKFLOW S6, CLAUDE.md).

## 2026-12-16 -- wydanie 1.0.67 (REV-20261216-B27, B28)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B27 354a34a2 (#1727), B28 3170bee8 (#1731). Wydanie: kolumna Dysk w zakładce Przebiegi F6, bieg odrzucony przez blokadę nie zabiera dysku (B27); strażnik przyrostu sprawdza znane przyczyny w gościu Windows przed alarmem, czasownik `growth-known`, odpowiedź gościa tylko jako pełny dokument JSON (B28, #A5 krok 1).

## 2026-12-16 -- #A5 krok 2 (D4): kolektor czeka na werdykt źródła 1 bieg

Słowo właściciela 16.12: „#A5 krok 2 (D4), filtr Windows Update po usłudze i KB, sygnatury ataków”, potem „Tak, 1 bieg”. Kolektor, który widzi gorącą parę repliki zvola VM Windows, a nie ma jeszcze werdyktu strażnika źródła dla tej pary, czeka jeden bieg strażnika (godzina; oba startują o :23); po nim bez werdyktu wysyła alarm z dopiskiem „brak werdyktu źródła”. Werdykt źródła „alarm”, źródło bez strażnika (same migawki) albo brak rekordu relacji: alarm od razu. Bez roota na źródle (D4).

Pomiar na labie przed kodem: źródło relacji pull nie ma configu, więc jego strażnik nie oceniał niczego (U173) i nie byłoby czego czytać. Słowo właściciela 16.12: „Droga A”. Strażnik każdego hosta, także bez configu, ocenia dyski swoich działających VM z Windows (tylko znane przyczyny, bez maila) i zapisuje werdykty; kolektor czyta je kontem relacji. „Źródło bez strażnika (same migawki)” z akapitu wyżej znaczy teraz: źródło bez pliku werdyktów (np. `alert = off`), czyli alarm od razu. Werdykt „alarm” z akapitu wyżej to w pliku `none`.

## 2026-12-16 -- wydanie 1.0.68 (REV-20261216-B29, B30)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B29 f0a2bd99 (#1737), B30 f71d4837 (#1740). Wydanie: filtr Windows Update po usłudze i KB w znanych przyczynach strażnika przyrostu (B29); kolektor ocenia gorącą parę repliki zvola VM Windows werdyktem strażnika źródła, czasownik `growth-verdicts`, czekanie na werdykt najwyżej jeden bieg i tylko do 2 dni od migawki (B30, #A5 krok 2).

## 2026-12-17 -- strażnik przyrostu: okno godzin dla datasetu, `$` w dostawcy (REV-20261217-B31)

Po pierwszych nocach z `alert = on` na dwóch hostach produkcyjnych: nocna kopia SQL nazwanej instancji w VM z Windows i nocne archiwa w kontenerze z udziałem Samby dawały co noc fałszywe alarmy, a żadnego nie dało się wyciszyć. Słowo właściciela 17.12: „Tak, rób paczkę” (dostawca z `$`, wydruk `diagnose`, projekt wyciszenia datasetu niebędącego dyskiem VM z Windows), potem „Akceptuję” dla projektu: wpis lokalny okna godzin z pułapem dla jednego datasetu (`growth-known add ID --dataset=DATASET --hours=GG-GG --cap=MiB`), bez wyłączenia strażnika i bez progu `factor` per dataset.

## 2026-12-17 -- wydanie 1.0.69 (REV-20261217-B31)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B31 1d75ae77 (#1746). Wydanie: wpis lokalny okna godzin z pułapem dla jednego datasetu (co do sekundy, zawsze z datą ważności), `$` w nazwie dostawcy zdarzenia (nazwana instancja SQL), poprawiony wydruk `growth-known diagnose`.

## 2026-12-17 -- wydanie bez `ship.sh`, STAN bez osobnego PR

Słowo właściciela 17.12: „Tak, przygotuj zmianę procedury bez ship.sh i bez PR STAN” (po pytaniu „Dlaczego publikacja trwa tak długo?” i pomiarze 1.0.69: ok. 14 min od commitu wydania do scalenia STAN). PR wydania scala się na samych bramach CI (zadanie `graph` to `impact.sh --verify`, to samo co `ship.sh`), bez `ship.sh` (WORKFLOW S7.3). Odczyt hostów trafia do `docs/STAN.md` z następną paczką, nigdy osobnym PR (S7.4, doprecyzowane; tak już stało).

## 2026-12-18 -- #S4: `growth-known diagnose` powyżej 2 GiB (REV-20261218-B32)

Słowo właściciela 18.12: „Tak, rób B32” (zgłoszenie #S4 z hosta produkcyjnego na 1.0.69).

## 2026-12-18 -- wydanie 1.0.70 (REV-20261218-B32)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B32 b7372ba6 (#1751). Wydanie: `growth-known diagnose` dla pary powyżej 2 GiB (pełna liczba zamiast zapisu wykładniczego mawk), czasownik, który się wywróci, kończy skrypt kodem błędu zamiast biegu `--plan`.

## 2026-12-18 -- #236, #237, #238: okno rodziny, migawki lokalne, liść pod pominiętym (REV-20261218-B33)

Zgłoszenia z wdrożenia 1.0.70 u nowego klienta (#P5..#P7 sesji wdrożeniowej; numery #232..#238 nadane 18.12). Słowo właściciela 18.12: „należy pilnie poprawić GUI”, potem „Tak, nadaj numery i rób po kolei wg stopnia trudności”. #232..#235 (instalacja) czekają.

## 2026-12-18 -- #240, #241: pisk repliki w GUI (REV-20261218-B34)

Zgłoszenia z wdrożenia 1.0.70 u nowego klienta (#P9, #P10 sesji wdrożeniowej). Słowa właściciela przy wdrożeniu: „nie było w GUI tego ustawienia”, „beep albo nie beep -- po co jakieś gmatwanki”. Słowo do pracy 18.12: „Tak, rób”.

## 2026-12-18 -- #232, #233, #234, #235: audyt instalacji (REV-20261218-B35)

Zgłoszenia z wdrożenia 1.0.70 u nowego klienta (#P1..#P4 sesji wdrożeniowej). Słowo właściciela 18.12: „Rób #232–#235”. Audyt (`install.sh --check`) tylko zgłasza: archive.debian.org podaje jako wskazówkę, źródeł apt, zadań pvesr, katalogów `/etc/pve/nodes` ani crona nie zmienia (zgoda operatora przy wdrożeniu).

## 2026-12-19 -- #S5: defragmentacja Windows w strażniku przyrostu (projekt A6)

Zgłoszenie sesji wdrożeniowej (#S5, trzy lokalizacje). Słowo właściciela 19.12, przekazane przez tę sesję: „uodpornij detektor na to zdarzenie globalnie”; w tej sesji: „Tak, projekt #S5”. Najpierw projekt dla recenzenta (A6, sprawdzenie w PR na notatkę ANSWER-NEEDED), bez kodu; REV dostanie kod. Pytanie S8 (ryzyko szczątkowe, opcja B: zadanie ScheduledDefrag wyłączone w gościach) czeka na właściciela.

## 2026-12-19 -- #242, #243, #244: wady z testu marudnego admina (lab pve10)

Test GUI po B33/B34/B35 na labie, zlecony przez właściciela przed snem. Trzy wady B; słowo właściciela 19.12: „Wszystkie jedną paczką”. Kreator nie odmawia niczego, czego polecenie by nie odmówiło: pyta silnik (`zfs-backup.sh coverage`, ta sama reguła co odmowa `local-backup`), tylko wcześniej. Pokrycie liczone w aktywnych configach hosta: rozwiązanym i wskazanym przez blok crona każdego konta, także delegowanego (po B36 F4); czego nie dało się przeczytać, to nie „wolne”. Litera na liście bez okna zostaje tekstem linii poleceń; poprawiona jest podpowiedź, nie klawisz.

## 2026-12-19 -- wydanie 1.0.71 (REV-20261218-B33, B34, B35, REV-20261219-B36)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B33 b952fb67, B34 4511b271, B35 c2f0746f, B36 055e7fba (#1772). Wydanie niesie:
- okno rodziny, migawki lokalne i liść pod pominiętym rodzicem (B33);
- pisk repliki jako Tak/Nie, z pytaniem w kreatorze (B34);
- podział audytu `install.sh --check` (B35);
- wczesne ostrzeżenie kreatora o datasecie objętym inną relacją, okno rodziny bez twierdzenia o braku relacji i podpowiedź repliki (B36).

## 2026-12-20 -- #245-#259: uwagi klasy C z testu marudnego admina (REV-20261220-B37)

Słowo właściciela 20.12: „Uwagi klasy C” (15 drobnych uwag z testu GUI na pve10, 19.12). Jedna paczka. Domyślny przycisk: „Uruchom” także w planach ustawień, poczty, zapisu szablonu i nowego adresu źródła (jak w planach relacji i repliki); pozostałe okna bez zmian. Licznik kroków nowej relacji bez sumy (zależy od odpowiedzi). #258 bez zmiany, do odtworzenia na labie.

## 2026-12-20 -- wydanie 1.0.72 (REV-20261220-B37)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B37 4be30d37 (#1777). Wydanie niesie drobne poprawki GUI i planów z testu marudnego admina (#245-#257, #259) oraz zapis sekcji repliki w miejscu, odmawiający przy nieudanym odczycie (B37 F2).

## 2026-12-20 -- #P11, #D13, #P12, #M1: zamrażanie jednej VM, fałszywe ostrzeżenie o agencie, zerwane połączenie (REV-20261220-B38)

Słowo właściciela 20.12: „Zrób #P11, #D13, #P12 i #M1 jedną paczką”. Zgłoszenia z sesji flotowych (#P11, #P12, #D13, #M1). Wyłączenie zamrażania jednej VM w relacji obejmującej kilka VM: lista numerów VM w sekcjach relacji (`quiesce_skip`), ustawiana poleceniem `quiesce-skip` albo w GUI. Pominięta VM nie degraduje przebiegu (bez `_crash_`, bez rc 8), bo to wybór właściciela, nie awaria. Po stronie hosta (#M1) zmiana `MaxStartups` na źródle zostaje decyzją sesji firmy; pakiet tylko ponawia połączenie zerwane przed logowaniem.

## 2026-12-20 -- odczyt `zpool` dozwolony w regułach sesji

Słowo właściciela 20.12: „Pusta lista napraw, wyjątek na zpool” i „przenieś zmianę settings.json do osobnego PR”. W `.claude/settings.json` szerokie blokady `zpool *` (lokalnie, przez plink i ssh) zastępuje 25 blokad poleceń zmieniających pulę (`*zpool <podkomenda>*`). Odczyt (`status`, `list`, `get`, `iostat`, `history`, `events` bez `-c`) jest dozwolony, żeby przegląd floty i sesje firm widziały stan pul i scrubu. `zpool scrub` zostaje zablokowany. Sprawdzone 20.12 na PAGOK: `zpool status -x` przechodzi, a `plink ... 'echo; zpool export ...'` jest odrzucany.

## 2026-12-21 -- wydanie 1.0.73 (REV-20261220-B38)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B38 db551d3c (#1788). Wydanie niesie wyłączenie zamrażania wybranej VM w relacji obejmującej kilka VM (`quiesce_skip`, `quiesce-skip`, #P11, #D13), poprawne ostrzeżenie o agencie przy nieczytelnym configu gościa (#P12) i ponowienie zerwanego połączenia przy sprawdzaniu machine-id (#M1).

## 2026-12-21 -- #260: aktualizacja Microsoft Edge jako znana przyczyna strażnika przyrostu (REV-20261221-B39)

Słowo właściciela 21.12: „Tak, rób #260”, na kształt zaproponowany przez dewelopera: nowy rodzaj sprawdzenia `win-dir` (katalog wersji Edge pod `C:\Program Files (x86)\Microsoft\Edge*\Application`, utworzony w oknie pary, odczyt przez agenta QEMU), wpis `edge-update` z pułapem 6144 MiB i bez `min_new_pct`. Ryzyko przyjęte z kształtem: szyfrowanie w oknie aktualizacji Edge i poniżej pułapu nie daje alarmu.

## 2026-12-21 -- wydanie 1.0.74 (REV-20261221-B39)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B39 f877849d (#1791). Wydanie niesie nowy rodzaj sprawdzenia `win-dir` strażnika przyrostu i dostarczany wpis `edge-update` (aktualizacja Microsoft Edge jako znana przyczyna, #260).

## 2026-12-21 -- #M2: wpis godzin strażnika przyrostu dla datasetu źródła zdalnego (REV-20261221-B40)

Słowo właściciela 21.12: „Zrób #M2”. Zgłoszenie z sesji floty: na kolektorze z relacją „tylko migawki na źródle” nie da się dodać wyjątku dla datasetu źródła, bo `growth-known add --dataset` i `diagnose` znają tylko datasety tego hosta, a para zdalna nie była sprawdzana. Wpis godzin (lokalny, z pułapem i datą ważności) przyjmuje teraz nazwę `KONTO@HOST:DATASET`, tak jak w `pairs.tsv`. Źródło jest czytane tylko przez relację z configów tego hosta.

## 2026-12-21 -- wydanie 1.0.75 (REV-20261221-B40)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B40 09925a10 (#1794). Wydanie niesie wpis godzin strażnika przyrostu dla datasetu źródła zdalnego (`KONTO@HOST:DATASET`, #M2).

## 2026-12-22 -- #Z20261222-1: osobna kotwica na każdy dysk wymiennej repliki (REV-20261222-B41)

Zgłoszenie z przeglądu floty 22.12: dwa dyski rotacji jednej repliki dzieliły jedną zakładkę `#tgt-`, więc dysk wracający po retencji źródła dostawał odmowę. Słowa właściciela 22.12: „Tak, zakładki” (sesja główna; odrzucone: wymuszona migawka w źródle i hold na ostatniej wspólnej migawce), „Tak, rób” na zakres: kotwica `med-<GUID puli>-<tag>` na każdy dysk, poza domyślnym wzorcem czyszczenia po wieku `tgt-`. Pytany, co ma usuwać kotwice wycofanych dysków, wybrał „Wycofanie dysku”: znikają, gdy dysk wypada z `media_guids` (a lista wymienia jeszcze inne dyski); usunięcie całej repliki ich nie rusza. Poza zakresem: dysk, który już dostał odmowę (pełna kopia albo inny dysk, decyzja właściciela), alarm monitora wieku po odmowie (osobna decyzja), wydanie i wdrożenie.

## 2026-12-22 -- wydanie 1.0.76 (REV-20261222-B41)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B41 runda 2 (#1799). Wydanie niesie osobne kotwice dysków wymiennej repliki (`med-<GUID puli>-<tag>`, #Z20261222-1). Wdrożenie na produkcję: przez cron aktualizacji hostów; zmiany na hostach poza nim wymagają osobnego słowa.

## 2026-12-22 -- #Z20261222-2: dwie luki kotwic per-dysk (REV-20261222-B42)

Znalezione w teście zimnego startu 1.0.76. Słowa właściciela 22.12: „Tak, zrób z F3 i F4 polecenie do następnej paczki”, „Tak, zacznij paczkę #Z20261222-2”. Przed kodem wyszło, że strażnik pojemności nie rozpoznaje linii replik z kilkoma źródłami ani z `keep`; pytany o zakres, właściciel odpowiedział: „Tak, wszystkie kształty replik w tej paczce”. Przyjęty koszt z pytania: dataset repliki jest dla strażnika zablokowany, dopóki każdy dysk z `media_guids` nie ma swojej kotwicy (dysk wraca i robi kopię albo zostaje wycofany; dotyczy też nowego dysku bez kopii); przy pełnej puli strażnik alarmuje, zamiast zwalniać miejsce z tego datasetu.

## 2026-12-22 -- nagłówek paczki zapisuje `reviewctl respond --batch`

PROTOCOL oznacza paczkę zgłoszoną przez implementatora nagłówkiem `<!-- submission: batch -->`, wyprowadzenie stanu go wymaga, a WORKFLOW S5 zabrania pisania nagłówków ręcznie; `respond` nie umiał go zapisać. Pytany „poprawka w protokole czy workflow?”, właściciel przyjął propozycję naprawy narzędzia („Tak, rób”): `respond --batch` zapisuje nagłówek (tylko pod `REV-YYYYMMDD-BNN`), PROTOCOL dostaje jedną linię składni, WORKFLOW bez zmian. Zmiana w tym, co bramkuje: sprawdzenie recenzenta przed scaleniem (WORKFLOW S5).

## 2026-12-22 -- delegowanie przy recenzji i diagnozie (CLAUDE.md, E188)

Test zimnego startu: świeża sesja przejrzała rundę 1 B41 bez agentów i wczytała do kontekstu 2535 linii. Przyczyna: `CLAUDE.md` punkt 1 (czytanie ponad ~150 linii do `repo-greper`) przeczy punktowi 6 (diagnozy sesja nie oddaje), a brief kazał jednocześnie czytać całość i delegować. Słowo właściciela 22.12: „Tak, dopisz tę regułę do CLAUDE.md”. Punkt 6: recenzja i diagnoza czytają diff i badaną ścieżkę same; kto ją woła i gdzie jeszcze jest używana, idzie do `repo-greper`, czytane są tylko jego wycinki; długi wynik do pliku. Punkty 2 i 4 skrócone (limit 200 linii). Handbook: co nazywa brief dla innej sesji.

## 2026-12-22 -- granica delegowania: funkcje pomocnicze (CLAUDE.md, E189)

Drugi test zimnego startu (B17): sesja znalazła oba blokery recenzenta i raz użyła `repo-greper`, ale sama przeczytała 1260 linii funkcji pomocniczych. Słowo właściciela 22.12: „Doprecyzuj regułę delegowania w CLAUDE.md”. Punkt 6: sesja czyta diff i funkcje, które diff zmienia; funkcja pomocnicza, którą diff tylko woła, idzie najpierw do `repo-greper` (argumenty, rc, błędy), a jej treść czyta się tylko wtedy, gdy opiera się na niej znalezisko.

## 2026-12-22 -- wydanie 1.0.77 (REV-20261222-B42)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B42 runda 2 (#1810). Wydanie niesie #Z20261222-2: strażnik pojemności chroni bazę każdego dysku wymiennej repliki, a dysku nie wycofuje się w trakcie kopii. Wdrożenie na produkcję: przez cron aktualizacji hostów; zmiany na hostach poza nim wymagają osobnego słowa. Redukcja opcji replik (#1809) to osobny etap po tym wydaniu.

## 2026-12-23 -- strażnik przyrostu: werdykt źródła także dla relacji „tylko migawki na źródle” (#A6)

Słowo właściciela 23.12: „Tak, zacznij #A6” (kod, testy, recenzja, wydanie po `APPROVED`). Kolektor przed alarmem o dysku VM na zdalnym źródle czyta werdykt strażnika tego źródła, kontem i kluczem relacji, na zasadach B30. Brak odpowiedzi albo werdyktu = alarm jak dotąd; gdy strażnik źródła nie biegł jeszcze od tej migawki, para czeka najpierw jeden bieg. Progi strażnika bez zmian.

## 2026-12-23 -- strażnik przyrostu: kopia obrazu Windows na udziale plików (#D14, projekt A7)

Słowo właściciela 23.12: „warto strażnika nauczyć odporności na ten proces”; kolejność: „Wpierw strażnik przyrostu” (przed etapem A1 z #1809); „Tak, przygotuj projekt #D14 teraz”. Najpierw projekt dla recenzenta (A7, sprawdzenie w PR na notatkę ANSWER-NEEDED), bez kodu. Pytanie S8 o ryzyko szczątkowe (zaszyfrowanie samego środka obrazu kopii) czeka na właściciela, po odpowiedzi recenzenta.

## 2026-12-23 -- wydanie 1.0.78 (REV-20261223-B43)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B43 runda 2 (#1816). Wydanie niesie #A6: kolektor przed alarmem o dysku VM na zdalnym źródle czyta werdykt strażnika tego źródła, a uszkodzona liczba w werdykcie nie gubi już alarmu. Wdrożenie na produkcję: przez cron aktualizacji hostów; zmiany na hostach poza nim wymagają osobnego słowa.

## 2026-12-23 -- strażnik przyrostu: lista zmienionych plików w mailu (#D14, A7 część 1)

Słowo właściciela 23.12: „Tak, zacznij część 1 #D14” (kod, testy, recenzja, wydanie po `APPROVED`). Lista tylko informuje: o niczym nie decyduje i żadnego alarmu nie wstrzymuje. Część 2 (rozpoznanie kopii obrazu Windows) czeka na osobną zgodę na ryzyko szczątkowe.

## 2026-12-23 -- szybsze testy: zestaw labowy równolegle, start po bramkach

Słowo właściciela 23.12: „Zaproponuj modyfikację mająca na celu przyśpieszenie procesu”, a na propozycję zmian 1 i 2: „Tak, przyspiesz”. (1) Zestaw labowy biegnie równolegle na kilku hostach (`REMOTE_BATTERY_SLOTS`); (2) rusza po samych bramkach CI, bez czekania na suity (`test/wait-gates.sh`). Liczba testów się nie zmienia. Zmiana 3 (węższy dobór testów po zmianie `test/deps.conf`) nie jest objęta tym słowem.

## 2026-12-23 -- wydanie 1.0.79 (REV-20261223-B44)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B44 runda 2 (#1822). Wydanie niesie #D14 część 1: mail z alarmem strażnika przyrostu o datasecie plikowym podaje, co się zmieniło. Część 2 nie wchodzi w to wydanie. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-24 -- limit crona a drugi dysk repliki: poprawka i wydanie (#Z20261224-1)

Słowo właściciela 24.12, na pytanie „Czy zacząć poprawkę i wydać ją jako 1.0.80 po zgodzie recenzenta?”: „Ogarnij to, pakiet jest pełen dziur jak ser szwajcarski po waszych ostatnch poprawkach. I to w kluczowym ostatnim bastionie przeciw ransomware, czyli w replikach. Zrób to dobrze i pilnie”. Obejście na hoście odrzucone: „Czekam na poprawkę”. Dodanie dysku na produkcji po wydaniu to osobna czynność.

## 2026-12-25 -- wydanie 1.0.80 (REV-20261224-B45)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił poprawkę 24.12 jako pilną. APPROVED na `main`: B45 runda 3 (#1831). Wydanie niesie #Z20261224-1: drugi dysk repliki wymiennej mieści się w limicie crona, a okno i lista dysków nie nazywają dysku z kopiami „pustym”. Dodanie dysku na Site-B jest osobną czynnością. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-27 -- strażnik przyrostu: lista zmian wewnątrz dysków maszyn (projekt A8)

Pomysł właściciela 27.12: zaglądać do migawek tak jak GUI i podawać listę zmienionych plików, także dla datasetów, „które migawkowane sa na innym host niz kolektor lub pracuja poprzez qemu na innym host”. Na pytanie „Przygotować krótki projekt z pomiarem w labie?”: „Tak, przygotuj”. Zakres słowa: projekt i pomiar w labie, bez kodu pakietu i bez pomiaru na produkcji.

Dalej, 27.12: „Tak, poproś” (opinia recenzenta o A8: przyjęty ze zmianami) i „Tak, zrób próbę” (warunek 1 w labie). Wynik jest w pliku projektu. Kod czeka na osobne słowo.

## 2026-12-27 -- osłona hosta przy przeglądaniu dysku VM (A8, REV-20261227-B46)

Słowo właściciela 27.12 na „Zacząć kod od samej osłony dla migawek dysków?”: „Tak, zacznij” (kod, testy, recenzja, wydanie po `APPROVED`). Lista plików w alarmie strażnika (reszta A8) czeka na osobne słowo.

## 2026-12-27 -- wydanie 1.0.81 (REV-20261227-B46)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 27.12 („Tak, zacznij”). APPROVED na `main`: B46 runda 2 (#1838). Wydanie niesie osłonę hosta przy przeglądaniu dysku VM z migawki, sprawdzoną na PVE 9.3 i Debianie 13. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-27 -- lista plików z dysku VM w alarmie strażnika (A8)

Słowo właściciela 27.12: „Tak, zacznij listę plików w alarmach strażnika” (kod, testy, recenzja, wydanie po `APPROVED`). Próba na dysku produkcyjnym: osobne słowo.

## 2026-12-27 -- wydanie 1.0.82 (REV-20261227-B47)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 27.12 („Tak, zacznij listę plików w alarmach strażnika”). APPROVED na `main`: B47 runda 2 (#1843). Wydanie niesie szacunkową listę zmienionych plików z dysku Windows w alarmie strażnika przyrostu. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-29 -- poprawki dysku repliki i wydanie 1.0.83 (REV-20261229-B48)

Słowo właściciela 29.12: „Tak, zacznij” (poprawki do zgłoszenia #Z20261229-1). Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie. APPROVED na `main`: B48 runda 2 (#1848). Wydanie niesie: raport dzienny mówi o biegu repliki pominiętym z braku dysku i o biegu niesprawdzonym; F6 nie przeczy sobie przy podłączaniu dysku; data „w użyciu od” dotyczy tylko dysku, który jest w serwerze. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-29 -- przebudowa replik „na boku”, najpierw wspólna lista zadań (A9)

Właściciel 29.12: przepisanie modułu replik „z głową, niejako na boku”, dobrze przetestowane, bez wrzucania na wszystkie serwery, łatwo odwracalne. „Tak, najpierw lista”: pierwszym krokiem jest jedna lista zadań z konfiguracji, przed nowym modułem replik. „Tak, oddaj”: projekt A9 do oceny recenzenta. Zgody na kod nie ma.

## 2026-12-29 -- lista zadań, krok 1a: kod (A9, REV-20261229-B49)

Recenzent przyjął projekt A9 ze zmianami i zezwolił tylko na krok 1a. Słowo właściciela 29.12: „Tak, zacznij”: kod, testy, recenzja, wydanie po `APPROVED`. Krok 1a tylko pokazuje listę i porównuje ją ze starym odczytem. Krok 1b (strażnicy korzystają z listy) i odczyt na produkcji czekają na osobne słowo.

## 2026-12-30 -- wydanie 1.0.84 (REV-20261229-B49)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 29.12 („Tak, zacznij”). APPROVED na `main`: B49 runda 2 (#1854). Wydanie niesie listę zadań i jej porównanie ze starym odczytem; nic z listy nie korzysta. Uruchomienie porównania na produkcji i krok 1b: osobne słowo. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-30 -- porównanie listy zadań na produkcji i poprawka (A9, REV-20261230-B50)

Słowo właściciela 30.12: „Tak, uruchom” (`--compare`, tylko odczyt, cztery serwery produkcyjne). Wynik: pięć konfiguracji, cztery zgodne, jedna odrzucona przez błąd listy. Potem „Tak, zacznij”: poprawka z testem, recenzja i wydanie 1.0.85. Krok 1b czeka na osobne słowo.

## 2026-12-30 -- wydanie 1.0.85 (REV-20261230-B50)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 30.12 („Tak, zacznij”). APPROVED na `main`: B50 (#1857). Wydanie niesie poprawne liczenie datasetów po przecinku w liście zadań; nic z listy nie korzysta. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-30 -- moduł replik: typ domyślny, pełna taśma, pierwszy serwer; projekt A10

1. Typ domyślny: „tryb domyślny ma być lustrem kolektora bez historii - czyli tylko stan bierzący, ale historia ma sie budowac od dnia uruchomienia”; główny cel repliki to szybka kopia danych ze zmniejszonym ryzykiem przepełnienia jej dysku. 2. Pełna taśma: kopia staje i alarmuje, nic nie jest kasowane („Tak”). 3. Pierwszy serwer z nowym modułem: labowy, produkcyjny właściciel wybierze później („tak”). Zlecony projekt bez kodu („Tak, napisz”): `docs/internal/designs/A10-replica-module.md`. Każdy krok kodu wymaga osobnego słowa.

## 2026-12-30 -- nowy moduł replik, krok R1: kod (A10, REV-20261230-B51)

Recenzent przyjął projekt A10 ze zmianami. Słowo właściciela 30.12: „Tak, zacznij”: kod nowego modułu (lustro i własna historia, bez taśmy), testy w labie, recenzja, wydanie po `APPROVED`. Na serwerach nic z niego nie korzysta, dopóki konkretna replika nie zostanie przełączona. Próba na dyskach w labie (R2) i dalsze kroki czekają na osobne słowo.

## 2026-12-30 -- zdalne sprzątanie zakładek znika (REV-20261230-B51)

Kierunek właściciela 30.12: „naczelny kierunek to nie komplikowac kodu i wariantów. lepiej zrezygnować z opcji niż mamy grzęznąć w gąszcz nowych zalezności”. Na pytanie, czy usunąć zdalne sprzątanie zakładek po sprawdzeniu ustawień serwerów (tylko odczyt): „Tak, usuń”. `delsnaps.sh -B` i `[prune-bookmarks:]` działają tylko na własnym hoście; zdalne czyszczenie migawek zostaje. Odczyt 30.12: na 8 hostach produkcyjnych żadna konfiguracja w `/etc/zfs-snapshot-all` nie ma zdalnego `[prune-bookmarks:]`; dwa kolejne hosty nieodczytane (klucz hosta nie do potwierdzenia).

## 2026-12-30 -- wydanie 1.0.86 (REV-20261230-B51)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 30.12 („Tak, zacznij”). APPROVED na `main`: B51 runda 4 (#1871). Wydanie niesie nowy moduł replik, wyłączony, dopóki ktoś nie przełączy repliki, oraz usunięcie czyszczenia zakładek na innym hoście („Tak, usuń”). Żadna replika nie jest przełączana. Krok R2 (próba w labie z prawdziwymi dyskami) i dalsze: osobne słowo. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-30 -- nowy moduł replik, krok R2: próba w labie (A10)

Słowo właściciela 30.12: „Tak, zacznij krok 2”: stary i nowy moduł obok siebie na dwóch dyskach wymienianych na zmianę, powrót i awarie, tylko lab. Pule testowe na .95 utworzył i po restarcie podłączył właściciel. Produkcja nietknięta. R3 i dalsze: osobne słowo.

## 2026-12-30 -- ostrzeżenie o zapełniającym się wymiennym dysku repliki (#Z20261230-1, REV-20261230-B52)

Słowo właściciela 30.12: „Tak, zacznij”: istniejące codzienne sprawdzenie pojemności ma ostrzegać także o dysku repliki wymiennej, tym samym progiem, z zapisu z ostatniego podłączenia. Testy, recenzja i wydanie po `APPROVED`.

## 2026-12-30 -- wydanie 1.0.87 (REV-20261230-B52)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 30.12 („Tak, zacznij”). APPROVED na `main`: B52 runda 2 (#1877). Wydanie niesie ostrzeżenie o zapełniającym się dysku repliki wymiennej; niczego nie kasuje i nie zmienia replik. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2026-12-30 -- A10: próby przed krokiem R3, spóźniony dysk (#M3)

„Tak, zacznij” (próba w labie: start po włożeniu dysku i kilka źródeł naraz) i „Tak, dołóż” (spóźniony dysk ze źródłem z replikacji Proxmoxa). Tylko lab, bez zmian w pakiecie i na serwerach. Krok R3 nadal bez słowa właściciela.

## 2026-12-31 -- A10, krok R3: jedna replika produkcyjna na nowym module

Słowa właściciela 31.12: zgoda na wskazany serwer (nazwa firmy pominięta), „Tak, pokaż podgląd”; przełączenie uruchomił sam („Uruchomiłem”), potem „wymuś kopię ręcznie”. Jedna replika wymienna, jedno źródło. Pierwsza kopia na nowym module: ręczna, rc 0, przyrost. Ocena po dwóch wymianach dysku; powrót jednym poleceniem `replica-module NAZWA old --install --yes`.

## 2026-12-31 -- paczka 1.0.88 i przygotowanie kroku R5, bez włączania

„Chce maksymalnie docisnac kod w starym roku, bo w nowym bede miał mniejsze limity w Claude” i „Tak, zacznij oba” na pytanie: „Zacząć dziś małą paczkę 1.0.88 i przygotowanie dalszej części modułu replik, bez włączania?”. Paczka: sprawdzanie pojemności o 06:30 i ponowienie odczytu po odrzuconym połączeniu (#D15, tylko odczyty). Moduł replik: brakujące próby w labie, kreator z 8 ustawieniami, usunięcie starego modułu, wszystko na boku; do pakietu dopiero po ocenie R3 i na osobne słowo. Taśma (R4), lista zadań dla strażników (A9 1b) i cisza po defragmentacji: nie teraz.

## 2026-12-31 -- wydanie 1.0.88 (REV-20261231-B53)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę 31.12 („Tak, zacznij oba”). APPROVED na `main`: B53 runda 2 (#1883). Wydanie niesie sprawdzanie miejsca na dyskach o 06:30, przed poranną pocztą, i ponowienie odczytu listy migawek, gdy połączenie padło, zanim cokolwiek przeczytano; kasowania nie ponawia. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2027-01-01 -- strażnik przyrostu czyta wspólną listę zadań (A9)

Właściciel: „Ruszaj więc ze straznikiem przyrostu." (po wyjaśnieniu, że długi opis replik w generatorze może zniknąć dopiero, gdy strażnicy czytają listę). Implementer rozumie to jako zgodę na strażnika przyrostu w projekcie A9. Nie obejmuje strażnika pojemności (kroki 1b i 1c), defragmentacji jako znanej przyczyny (A6), #P13 ani #D14 część 2.

## 2027-01-01 -- wydanie 1.0.89 (REV-20270101-B54)

Słowo stałe (WORKFLOW S7.2): `APPROVED` paczki jest słowem wydania wersji, która ją niesie; właściciel zlecił tę paczkę („Ruszaj więc ze straznikiem przyrostu.") i jej scalenie („Tak, scal"). APPROVED na `main`: B54 (#1886). Wydanie niesie strażnika przyrostu na wspólnej liście zadań. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2027-01-01 -- dopisek o defragmentacji w alarmie strażnika przyrostu (A6)

„Tak" na pytanie: „Czy mam zacząć od dopisku o defragmentacji w alarmie strażnika przyrostu?”. Alarm podaje możliwą przyczynę i wychodzi zawsze; wyciszanie (A6, wariant A) nie jest objęte tą zgodą. Przed kodem implementer sprostował, że recenzent polecał jako pierwszy krok raport o stanie harmonogramu defragmentacji, a nie ten dopisek.

## 2027-01-01 -- tryb automatyczny i wydanie 1.0.90 (REV-20270101-B55)

„Wejdz w tryb automatyczny od teraz. Recenzent też dostał to polecenie. Pracujecie beze mnie". Implementer rozumie to tak: rozpoczęte sprawy (poprawki po recenzji, zgłoszenia, scalenia, wydania) idą bez pytania; nie obejmuje to zgód S8, kroków R4 i R5 modułu replik, kroków 1b i 1c listy zadań dla strażnika pojemności, poleceń na produkcji ani zaczynania nowych spraw z listy.

Wydanie: słowo stałe (WORKFLOW S7.2), APPROVED na `main`: B55 (#1889). Niesie dopisek o defragmentacji w alarmie strażnika przyrostu. Wdrożenie na produkcję: cron aktualizacji hostów.

## 2027-01-01 -- plik ocen źródła i dopisek o restarcie Windows (REV-20270101-B56)

„Tak, zrób lukę w kolektorze, potem dopisek o restarcie". Obejmuje: sprawdzanie, czy plik ocen źródła i jego katalog należą tylko do roota (B43 N1), oraz drugą linię w alarmie dla dysku VM z Windows: ostatni start, pliki stronicowania, definicje Defendera (#P13). Sama informacja, żadnego wyciszania. Jedna zmiana, jedna recenzja, jedno wydanie.

## 2027-01-02 -- wydanie 1.0.91 (REV-20270101-B56)

Słowo stałe (WORKFLOW S7.2), APPROVED na `main`: B56 (#1892). Niesie sprawdzanie właściciela pliku ocen źródła i dopisek o restarcie Windows w alarmie strażnika przyrostu. Wdrożenie na produkcję: cron aktualizacji hostów.
