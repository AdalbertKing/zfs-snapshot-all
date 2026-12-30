# Komendy — pełna lista

Wersja angielska: [COMMANDS.md](../en/COMMANDS.md).

Ten dokument jest **spisem tego, co pakiet potrafi**, ułożonym tak, jak się
z niego korzysta, a nie alfabetycznie. Pełny zestaw flag każdego programu daje
jego własne `-h` — tutaj jest to, **po co** dana komenda istnieje i **kiedy**
się jej używa.

---

## 1. Siedem programów i podział pracy

| program | rola |
|---|---|
| `zfs-backup.sh` | **czasowniki operatora** — cykl życia relacji, sterowanie, odtwarzanie. To jest to, czego dotyka człowiek |
| `deploy.sh` | **maszyna**: zależności, konto delegowane, parowanie, zgody. Uruchamiane na hoście, którego dotyczy |
| `snapsend.sh` / `snapget.sh` | **silniki transferu** — push i pull. Wołane przez crona (snapsend także przez odzysk na miejsce), nie ręcznie. Relacja push w 1.0 to tryb CLI dla istniejącej floty (GUI jej nie tworzy) -- przepis w README, sekcja snapsend.sh |
| `delsnaps.sh` | **silnik retencji** — jedyny, który przycina snapshoty według retencji. Dane mogą jeszcze nadpisać `-f` w silnikach transferu i `restore --overwrite` (odtwarzanie na istniejący dataset, `zfs-restore.sh`) |
| `check-snap-age.sh` | **monitor** — czy backup nie zestarzał |
| `gen-cron.sh` | zamienia config na blok w crontabie |

Silniki są **zamrożone** (`docs/project/ENGINE-FREEZE.md`): zmieniają się tylko
na wyraźne polecenie właściciela, z wpisem w tamtym pliku.

---

## 2. Cykl życia relacji — normalna droga, w kolejności

Relacja to: **kolektor + maszyna chroniona + zestaw datasetów + harmonogram**.
Ma nazwę (trafia do linii crona jako `-L` i do configu jako `pair_label`), rekord na kolektorze i konto delegowane na maszynie
chronionej.

```bash
# 1. jednym poleceniem, od zera do działającego harmonogramu
zfs-backup.sh --source=HOST:DATASET --target=KOPIA --name=NAZWA --install --yes
```

To złożenie robi za ciebie trzy kroki poniżej. Jest **idempotentne i wznawialne**
— po przerwaniu uruchamiasz dokładnie to samo jeszcze raz.

Kroki osobno — wołaj je bezpośrednio **tylko po to, żeby odblokować zaciętą
aktywację**:

```bash
zfs-backup.sh add-client NAZWA --host=HOST[:PORT] [--target=X] [--profile=NAZWA]
zfs-backup.sh seed NAZWA [--yes]              # pierwszy transfer, cron NIE instalowany
zfs-backup.sh set-endpoint NAZWA --host=HOST[:PORT]
zfs-backup.sh verify-endpoint NAZWA
zfs-backup.sh final-catchup NAZWA [--yes]
zfs-backup.sh activate-client NAZWA [--yes]   # dopiero to instaluje crona
```

**Parowanie ma dwie strony.** `add-client` produkuje wsad; na maszynie
chronionej trzeba go przyjąć:

```bash
# na maszynie chronionej, z konsoli:
deploy.sh --join=/root/<wsad>.tgz
```

`--join` jest **interaktywny z rozmysłu**: żeby zaakceptować zakres, trzeba
wpisać **liczbę datasetów**. Zgody, której odruch nie da.

---

## 3. Sterowanie relacją

```bash
zfs-backup.sh status [NAZWA]                  # co jest, w jakim stanie
zfs-backup.sh pause-client NAZWA [--reason=TEKST]
zfs-backup.sh resume-client NAZWA
zfs-backup.sh disable-client NAZWA [--reason=TEKST]
zfs-backup.sh enable-client NAZWA
zfs-backup.sh remove-client NAZWA
```

**Pauza a wyłączenie — to nie to samo i różnica jest ważna:**

- **`pause-client`** — pauza *logiczna*. Zadania tej relacji same się pomijają.
  Przełącznik orkiestracji, nie granica bezpieczeństwa: ręczne wywołanie silnika
  **bez `-L NAZWA`** nie jest zatrzymane.
- **`disable-client`** — **peer odrzuca** komendy tej relacji, także te bez `-L`.
  Egzekwowane po drugiej stronie.

**Co obejmuje pauza:** pull, prune **i** monitor. Działa tylko tam, gdzie linie
zadań niosą `-L NAZWA` — a ono bierze się z `pair_label` w configu, więc config
bez `pair_label` (stary, ręczny) nie jest pauzowalny.

---

## 4. Odtwarzanie

### Podgląd — nic nie rusza

```bash
zfs-backup.sh restore --plan
zfs-backup.sh restore --plan --dataset=DATASET
```

Pokazuje, co da się odtworzyć, skąd, i **kiedy naprawdę** zrobiono każdy
snapshot — po właściwości ZFS `creation`, nigdy po nazwie. Nazwa i `creation`
mogą się rozjeżdżać o strefę czasową między hostami.

### Odtworzenie na własną maszynę

```bash
zfs-backup.sh restore RELACJA --yes                      # cała relacja, najnowszy punkt
zfs-backup.sh restore RELACJA --target DATASET --yes     # jeden dataset
zfs-backup.sh restore RELACJA --target ds1,ds2 --yes     # wybrane
zfs-backup.sh restore RELACJA --at="2026-08-10 12:00" --yes
```

`--at` to **czas zegarowy**, rozwiązywany per dataset po `creation`.

To samo polecenie z `--check` zamiast `--yes` robi tylko sprawdzenia sprzed biegu i niczego nie
zmienia. Pokazuje dla każdego datasetu tryb (create / rewind / replace), starszą wspólną migawkę,
gdy cel nie ma już punktu, co cofnięcie skasuje na celu i datasety pod celem, których kopia nie
ma (zostają nietknięte). Z `--yes` ta sama lista trafia do dziennika biegu. GUI pokazuje ją
w oknie przed „Uruchom”.

### Odtworzenie na **inną** maszynę

```bash
zfs-backup.sh restore SKAD DOKAD --yes                   # te same ścieżki
zfs-backup.sh restore SKAD DOKAD --target ds --onto ds2 --yes   # inna ścieżka
```

Zapis z dwukropkiem (`RELACJA:DATASET`, `SKAD:ds DOKAD:ds2`) nie jest już czytany: nazwa datasetu
ZFS może zawierać `:`, więc został wycofany (2026-08-30) i teraz kończy się odmową z formą flag
jak wyżej.

`DOKAD` to **etykieta parowania** (nazwa, pod którą kolektor zna sparowaną maszynę), nigdy dowolny host — czyli maszyna, z którą
kolektor jest już sparowany, ma przypięty klucz i może poprosić o zgodę. Nie da
się wskazać maszyny, której ten host nigdy nie spotkał. Cel musi być
**sparowany**, nie aktywowany.

### Przekazanie kopii nowej maszynie

```bash
zfs-backup.sh move-to-client SKAD DOKAD [--yes]
```

Gdy maszyna relacji została **wymieniona**. Kopia **nie rusza się z dysku** —
zmienia się to, z której maszyny jest backupowana, więc **nie ma ponownego
seedu**. Odmawia, dopóki dane nie są już na nowej maszynie, i **dowodzi tego po
GUID, per dataset**. Starą relację **pauzuje**, nie kasuje.

**Kolejność jest wymuszona:** sparuj → odtwórz na nią → przekaż. Odwrotnie
harmonogram celuje w pustą maszynę.

### Trzy warunki, które muszą być spełnione

1. **Zgoda** — maszyna chroniona musi ją opublikować (punkt 5).
2. **Pauza** — restore sam wstrzymuje harmonogram relacji na czas odtwarzania
   i po zakończeniu go wznawia (pauzę założoną wcześniej przez człowieka
   zostawia nietkniętą). Jeśli pauzy nie da się założyć, restore **odmawia**.
3. **Cel odmontowany** przy trybie `replace` — konto delegowane nie odmontuje
   pod Linuksem.

---

## 5. Zgody — na maszynie chronionej

Uruchamiane **jako root na maszynie, która ma być zapisywana**. Kolektor nie
może nadać sobie niczego sam; to jest cała wartość tego mechanizmu.

```bash
deploy.sh --allow-restore=ETYKIETA [--replace]
deploy.sh --deny-restore=ETYKIETA
deploy.sh --show-restore=ETYKIETA
```

`--replace` jest osobne i nigdy nie wynika ze zwykłej zgody: pozwala
**zniszczyć** to, co maszyna ma teraz, i położyć starszą kopię. Bez niego
kolektor może pisać tam, gdzie jest wolne miejsce.

Odzysk potrzebuje `--replace` tylko wtedy, gdy maszyna nie ma z kopią żadnej wspólnej migawki
z chwili punktu odzysku lub wcześniejszej.
Jeśli nie ma już punktu odzysku, ale ma starszą wspólną migawkę (po GUID), odzysk cofa ją do tej
migawki i dosyła resztę z kopii. Wystarcza do tego zwykła zgoda; cofnięcie niszczy to, co maszyna
ma po tej migawce.

Zgoda **nie wygasa**. Nadaje dokładnie `receive,rollback,create,canmount,mountpoint`
i przy cofnięciu zabiera **dokładnie je** — uprawnienia backupu zostają.

---

## 6. Wdrożenie maszyny

```bash
deploy.sh                              # przygotuj hosta
deploy.sh --check-only                 # audyt, nic nie zmienia
deploy.sh --backup-user=zfsbackup      # utwórz konto delegowane
deploy.sh --self-update                # aktualizacja pakietu
deploy.sh --rollback                   # cofnij aktualizację
```

Parowanie i zakres:

```bash
deploy.sh --pair ...                   # strona inicjująca (kolektor)
deploy.sh --join=WSAD                  # strona przyjmująca
deploy.sh --draft-scope=ETYKIETA       # wypisz propozycję zakresu
deploy.sh --commit-scope=ETYKIETA      # nadaj zakres
deploy.sh --leave=ETYKIETA             # rozbierz relację po stronie peera
deploy.sh --unpair                     # zakończ relację po tej stronie
```

---

## 7. Silniki — wołane przez crona

Nie uruchamia się ich ręcznie w normalnej pracy. Pełne listy flag: `-h`.

```bash
snapsend.sh [opcje] DATASETY [BAZA_CELU]      # push
snapget.sh  [opcje] ZDALNE_DATASETY [BAZA]    # pull
delsnaps.sh [opcje] DATASETY WZORZEC RETENCJA # kasowanie
check-snap-age.sh [-R] [-L ETYKIETA] DATASETY WZORZEC WARN CRIT
```

Rodziny flag, które warto znać:

| flaga | znaczenie |
|---|---|
| `-m PREFIKS` | prefiks nazwy snapshotu; przy `-e` wybiera **istniejący** |
| `-r` / `-R` | rekursja: jeden atomowy strumień / osobne zadanie na dataset |
| `-L ETYKIETA` | relacja, do której należy wywołanie — **to czyta pauza** |
| `-K` / `-k` / `-O` | klucz, przypięty known_hosts, opcje ssh |
| `-b BAJTY` | limit pasma (**bajty**, nie bity) |
| `-z` / `-Z` / `-A` | kompresja / autotune |
| `-q TRYB` | quiesce gościa przed snapshotem |
| `-f` | pełny wysył: **niszczy i odtwarza cel**, wymaga roota |
| `-F` | *snapget*: rekoncyliacja przy kolizji nazw pod innym GUID |
| `-t` | cel jest **dokładną ścieżką**, nie bazą (ścieżka odtwarzania) |
| `-e` / `-E PREFIKS` | weź **najnowszy istniejący** snapshot i nie rób żadnego (kopia pasywna); `-E` nigdy nie przyjmuje tej rodziny snapshotów. Pod `-e` zarezerwowane przez Proxmoxa `__replicate_`, `vzdump` i `__migration__` są pomijane samoczynnie |
| `-i` | pomiń snapshoty pośrednie: jedna różnica do najnowszego zamiast wszystkich snapshotów pomiędzy |
| `-M` | *snapget*: lustro: po pobraniu zniszcz na celu snapshoty, których źródło już nie ma (według GUID, więc przemianowany snapshot zostaje) |
| `-s` | *snapget*: tylko snapshoty: zrób snapshot tam, gdzie żyje źródło, nic nie przesyłaj |
| `--source-keep=N` | *snapget*, replika aktywna: po udanym pobraniu zniszcz na **źródle** starsze własne snapshoty zadania poza N najnowszymi (tylko te, które oznaczył ten cel; nic pod `-r`) |

Silnik, który zastaje blokadę trzymaną przez inny przebieg tego samego zadania, kończy się z **rc 75**:
przebieg został pominięty, nic nie skopiowano. To informacja: `zfs-job.sh` nie wysyła z tego powodu
własnego maila, a raport dzienny pokazuje to szarym wierszem (z przyczyną), nie jako błąd.

**`-H`/`-D`/`-W`/`-M`/`-Y`** w `delsnaps.sh` to *ile sztuk zostawić*; małe litery
`-h`/`-d`/`-w`/`-m`/`-y` ustawiają próg wieku — kasowane są snapshoty starsze niż
podana liczba godzin/dni/tygodni/miesięcy/lat. `-G` włącza drabinę GFS.

---

## 8. Harmonogram

```bash
gen-cron.sh -c CONFIG              # wypisz blok, nic nie instaluj
gen-cron.sh -c CONFIG --install    # zainstaluj/zamień zarządzany blok
gen-cron.sh --uninstall            # zdejmij blok (config zostaje)
gen-cron.sh --publish-inventory    # jako root: opublikuj nazwy zadań roota dla kont delegowanych
```

Uruchamiaj **jako konto relacji**, nie jako root — `REPO_DIR` bierze się z tego,
gdzie leży skrypt, więc root wygeneruje ścieżki roota.

**Zawsze rób kopię i diff przed instalacją.** Linia godzinnego self-update
(`update-control.sh --self-update` u roota, `git pull` u konta delegowanego) siedzi **poza** zarządzanym blokiem i musi przetrwać.

---

## 9. Diagnostyka

```bash
zfs-backup.sh status                 # stan wszystkich relacji
zfs-backup.sh progress               # postęp trwających transferów
zfs-backup.sh settings               # ustawienia hosta i skąd bierze się każda wartość
zfs-backup.sh settings set alerts.site=Site-A --yes   # nazwa instalacji w tematach maili
zfs-backup.sh test NAZWA             # próbny pull (dry-run) każdego datasetu relacji
zfs-backup.sh --version
deploy.sh --check-only               # audyt hosta
deploy.sh --test-mail                # czy alerty wychodzą
```

Temat maila mówi, jaki to rodzaj maila: `[ZFS][REPORT]` dzienne podsumowanie, `[ZFS][WARNING]`
ostrzeżenie, zapełnienie puli lub przyrost danych, `[ZFS][ALERT]` nieudany przebieg. Przy ustawionym
`alerts.site` każdy mail (raport dzienny i każdy alert) ma nadawcę `zfs-backup <Site> <pełna nazwa hosta>`
i temat `[ZFS][...] <Site> <pełna nazwa hosta> ...`, np. `[ZFS][ALERT] Site-A pve2.firma.pl: ...`. Bez niego
stoi tam samo `zfs-backup <pełna nazwa hosta>` i `[ZFS][...] <pełna nazwa hosta> ...`; zawsze pełna nazwa
(`hostname -f`), nigdy krótka. Nazwę ustawia F10 albo `deploy.sh --site=NAZWA`; stopka raportu dziennego
przypomina o tym, gdy jej brak.

---

## 10. Gdzie co leży

| ścieżka | co |
|---|---|
| `/etc/zfs-snapshot-all/jobs.<host>[.<konto>].conf` | config zadań |
| `/etc/zfs-snapshot-all/clients/<nazwa>.conf` | rekord relacji (kolektor) |
| `/etc/zfs-snapshot-all/peers/<etykieta>.conf` | manifest parowania |
| `/etc/zfs-snapshot-all/settings.ini` | ustawienia hosta |
| `/var/lib/zfs-snapshot-all/relationships/<etykieta>/paused` | znacznik pauzy |
| `/var/lib/zfs-snapshot-all/restore-grants/<etykieta>` | zgoda na odtwarzanie |
| `/usr/local/sbin/zfs-pair-gate` | bramka wymuszonej komendy ssh |
| `/root/scripts/cron.log`, `/root/scripts/zfs-snapshot-stats.log` | logi zadań roota |
| `~/cron.log`, `~/zfs-snapshot-stats.log` | logi zadań konta delegowanego (`~` = jego katalog domowy) |

---

## 11. Pozostałe czasowniki `zfs-backup.sh`, według tematu

Pełne flagi: `zfs-backup.sh --help`. Czasowniki bez `--yes` tylko planują.

### Relacje

| czasownik | po co | przykład |
|---|---|---|
| `edit-relation` | zmień zainstalowaną relację na miejscu (sekcje generowane od nowa z szablonu podanego w `--profile=`, zawsze wymagany); bez parowania i bez ruchu danych | `zfs-backup.sh edit-relation NAZWA --profile=P --plan` |
| `delete-relation` | usuń relację w całości: zadania tutaj, konto na źródle (`deploy.sh --leave`, pomijane, gdy z tego hosta korzysta inna relacja) i rekord, co zwalnia nazwę; kopie na dysku zostają, chyba że `--destroy-copies`; bez `--yes` tylko plan. Plan wymienia migawki, które zostają i których po zmianie nie czyści żadna linia konfiguracji (źródło na innym hoście jest liczone z `--check-source`). Gdy połowa źródła się nie uda (źródło nie odpowiada albo jego `--leave` zawodzi), rekord zostaje do ponowienia, a `deploy.sh --uninstall` odmawia, dopóki to polecenie nie przejdzie (`--keep-source`, gdy źródła już nie ma). Tak samo blokuje usunięty rekord bez tej informacji (starsze wydanie, samo `remove-client`) | `zfs-backup.sh delete-relation NAZWA --yes` |
| `add-source` | dołóż jeden dataset do zainstalowanej relacji, po obu stronach | `zfs-backup.sh add-source NAZWA hdd/db --yes` |
| `remove-source` | wyjmij jeden dataset z relacji, po obu stronach; odebrane kopie zostają | `zfs-backup.sh remove-source NAZWA hdd/db --yes` |
| `export-relation` | zapisz deklaracje relacji jako dokument (z `--json`) | `zfs-backup.sh export-relation NAZWA --json` |
| `import-relation` | odtwórz relację z takiego pliku; bez `--yes` tylko wypisuje polecenia. Przerwany w połowie mówi, które polecenie ponowić; własne poziomy i retencja z pliku czekają w `clients/NAZWA.import-pending.json`, aż ta aktywacja się zakończy | `zfs-backup.sh import-relation plik.json --name=NOWA --yes` |
| `test NAZWA` | próbny pull (dry-run) każdego datasetu relacji | `zfs-backup.sh test NAZWA` |
| `set-datasets` | co obejmuje relacja, jednym wywołaniem: `DS:flat` = dataset i jego dzieci, dzisiejsze i przyszłe; `DS:no` = sam dataset, jego wymienione dzieci są osobnymi pozycjami; config jest prawdą (sekcje relacji są przepisywane do dokładnie tej listy, potem cron); bez `--yes` tylko plan | `zfs-backup.sh set-datasets NAZWA --dataset=hdd/db:flat --yes` |
| `quiesce-skip` | VM, których relacja NIE zamraża, gdy jeden dataset obejmuje kilku gości: `--vm=106` albo `--vm=101,106`; pozostałe są zamrażane według szczebli; dyski pominiętej VM są w migawkach spójne jak po awarii, z wyboru (bez `_crash_`, bez rc 8); `--none` znowu zamraża wszystkie, `--show` wypisuje listę; zapis jako `quiesce_skip` w każdej sekcji relacji; bez `--yes` tylko plan. W GUI: zmiana relacji, wiersz „Zamrażanie VM”; lista idzie za numerem VM, więc nowa VM o tym numerze też nie jest zamrażana | `zfs-backup.sh quiesce-skip NAZWA --vm=106 --yes` |
| `set-transfer` | jak jedzie kopia jednej relacji: `--history=all\|newest\|auto:N`, `--compression=zstd\|gzip\|none\|default`, `--cipher=`, `--autotune=yes\|no`; `default` = wartość fabryczna; bez `--yes` tylko plan | `zfs-backup.sh set-transfer NAZWA --compression=zstd --yes` |
| `set-bandwidth` | limit łącza pary hostów, zastosowany do każdej aktywnej relacji na tym łączu jedną podglądaną transakcją; `--bandwidth=` bez wartości zdejmuje limit | `zfs-backup.sh set-bandwidth --peer=HOST --bandwidth=RATE --yes` |
| `show-config` / `edit-config` | `show-config`: sekcje configu, które należą do relacji; `edit-config`: jak `crontab -e` dla configu -- kopia w edytorze, sprawdzenie przez gen-cron, podgląd zmiany bloku crona, instalacja po jednym potwierdzeniu (`--yes`: bez pytania); poprzedni config zostaje jako `<config>.edit-<czas>`; kod wyjścia 3 = zamknięto bez zmiany | `zfs-backup.sh edit-config NAZWA` |

### Repliki (kopie na wymiennych dyskach)

| czasownik | po co | przykład |
|---|---|---|
| `add-replica` | dodaj lub zmień replikę (upsert); bez `--install` tylko plan; `--ask` = okna GUI | `zfs-backup.sh add-replica usb1 --source=hdd/dane --dst=usbrep1/replica --install` |
| `list-replicas` | lista replik i stan nośnika: here, available, away, wrong_medium | `zfs-backup.sh list-replicas` |
| `run-replicas` | uruchom teraz wszystkie repliki; brak nośnika to ciche pominięcie | `zfs-backup.sh run-replicas --name=usb1` |
| `prepare-media` | przygotuj dysk na nośnik repliki (**kasuje go**); `--list` pokazuje wolne dyski | `zfs-backup.sh prepare-media usbrep1 /dev/sdX --yes` |
| `run-relation` | jedna kopia teraz każdego datasetu relacji, jej najdrobniejszym zainstalowanym zadaniem; odmowa, gdy relacja jest spauzowana | `zfs-backup.sh run-relation NAZWA` |
| `replica-restart` | replika ze zerwanym łańcuchem zaczyna od nowa na tym samym dysku: pełna kopia obok starej, którą niszczy dopiero udana nowa | `zfs-backup.sh replica-restart usb1 --yes` |
| `replica-module` | który moduł prowadzi tę replikę, `new` albo `old` (domyślny); pokazuje, co zrobiłyby oba, i odmawia, gdy się różnią; bez `--install` tylko plan | `zfs-backup.sh replica-module usb1 new --install` |
| `replica-orphans` | kopie na nośniku repliki, których żadne jej źródło już nie zasila (rozmiar, ostatnia migawka); tylko lista -- pakiet ich nie usuwa, usuwa je admin ręcznie | `zfs-backup.sh replica-orphans usb1` |
| `scrub-media` | scrub wymiennego nośnika repliki teraz, do końca, potem eksport. Sam z siebie nośnik dostaje scrub po udanej kopii, gdy ostatni scrub ma co najmniej 30 dni (albo po zakończonym resilverze); eksport czeka wtedy na koniec scrubu, bez limitu czasu (`MEDIA_SCRUB_WAIT=0`; ustawiony limit znów pauzuje scrub do następnej udanej kopii). Błędy i nieudany eksport: [WARNING] z monitora nośnika; każdy bieg pisze własny dziennik (`<NAME>.scrub-media.<run>.log`, zakładany przed startem), który kończy się wynikiem; kończy się „SAFE TO UNPLUG” tylko po eksporcie dysku przez ten bieg, każda inna linia END kończy się „DO NOT UNPLUG THE DISK.”; bieg zabity w trakcie nie ma linii END | `zfs-backup.sh scrub-media usb1 --yes`; GUI: `scrub-media usb1 --new-log`, potem `--yes --log=ŚCIEŻKA` |
| `media-attach` / `media-detach` | podłącz nośnik repliki dla operatora (przegląd migawek, odzysk z dysku) i trzymaj go: zaplanowana kopia pomija bieg, dopóki `media-detach` go nie odłączy; w GUI F6 Replika, F9 | `zfs-backup.sh media-attach usb1 --yes` |
| `stop-replica` | przerywa trwającą kopię repliki (zawieszony dysk): TERM dla silnika i wszystkich procesów pod nim (`zfs send`, `zfs recv`), KILL po 10 s dla tych procesów, potem do 30 s na koniec silnika (inaczej rc 4); kolejne źródła i datasety tego biegu też nie ruszają (gdy bieg w 30 s po zatrzymaniu ani się nie skończy, ani nie dojdzie do odłączenia: rc 4, „NOT proved stopped”); zadanie potem odłącza nośnik. Migawka źródłowa zachowuje blokadę, a nośnik punkt wznowienia, więc następny bieg kontynuuje; komunikat podaje, jak zamiast tego zwolnić blokadę ręcznie. Procesu zawieszonego w jądrze (D) nie da się zabić: wtedy wisi sam dysk. Monitor nośnika robi to sam po 6 h bez zapisanych bajtów (CRITICAL, [ALERT]); `ZFS_STALL_STOP=0` to wyłącza | `zfs-backup.sh stop-replica usb1 --yes` |
| `remove-replica` | zatrzymaj zadanie, a z `--install` usuń jego pliki stanu; kopia na nośniku zostaje, kopia trwająca w tej chwili jest nazwana i nie jest zatrzymywana | `zfs-backup.sh remove-replica usb1 --install` |
| `install-media-trigger` / `remove-media-trigger` | opcjonalna reguła udev, która uruchamia repliki po pojawieniu się dysku z etykietą ZFS: tylko te repliki, których to nośnik (według GUID puli, a bez listy GUID według nazwy puli). Na hoście ze starszą regułą uruchom ponownie `install-media-trigger --install`. Zdjęcie reguły: `remove-media-trigger --remove` (bez flagi tylko plan; dawne `--install` nadal działa) | `zfs-backup.sh install-media-trigger --install` |

Opcje `add-replica` warte znania: `--passive` (bez własnych snapshotów, niesie istniejące;
`--exclude-family=A,B` pomija rodziny takie jak `__replicate_`), `--keep=N` (nośnik trzyma własnych N
najnowszych snapshotów), `--vacuum='rodzina:N ...'` z `--passive` (odkurzacz: bez lustra, to, co źródło skasuje, zostaje na nośniku, który trzyma N najnowszych z każdej podanej rodziny; rodzin spoza listy nie kasuje, chyba że ich nazwa zaczyna się od podanej -- wtedy liczą się z nią; stare kopie, których nazwę źródło użyło ponownie, dostają nazwę `prev_<nazwa>_<GUID>` i odkurzacz trzyma 7 takich na dataset (`prev_:N` zmienia liczbę), a kasuje tylko te, które zmiana nazwy oznaczyła lokalną własnością `zfsbackup:s1-prev` (także na kopii, która przyszła ze znacznikiem, nic nie kasuje); w GUI trzy warianty -- 10 dobowych, 8 tygodniowych i 12, 36 albo 60 miesięcznych -- albo własne liczby dobowych, tygodniowych i miesięcznych (0 = tej rodziny nie kopiuje), godzinowe i roczne niekopiowane (`--exclude-family`), domyślnie codziennie 4:00; inne rodziny tylko tutaj; bieg musi iść częściej niż najkrótsze okno retencji źródła), `--media-guid=GUID` (dyski repliki według GUID puli, powtarzaj dla rotacji),
`--on-insert=yes` (uruchom też po włożeniu dysku), `--schedule=auto|'30 2 * * *'|on-insert`,
`--history=all|newest|auto:N` (co niosą **kolejne** biegi: wszystkie migawki pomiędzy -- domyślnie --,
tylko różnicę do najnowszej, albo wybór silnika; bez znaczenia, gdy ostatnia wspólna migawka już
zniknęła i zostaje zakładka). Pierwsza kopia repliki zaczyna od najnowszej migawki, więc starszych
na nośniku nie ma; migawki późniejsze przychodzą z kolejnymi biegami. `--first-copy=second-oldest` (z
`--passive`; w GUI „Kopia kolektora z pełną historią”) zaczyna ją od drugiej najstarszej migawki każdego
datasetu, gdy ta jest tygodniowa, miesięczna lub roczna; drugi przebieg w tym samym biegu przynosi resztę, pominięta zostaje
tylko najstarsza. Plan mówi, od kiedy zaczyna się historia na nośniku.
`--rotate-every=7d|no` (nośnik wymienny): dysk ma być wymieniany co najmniej tak często (h, d albo w);
po tym czasie monitor wysyła mail „disk not swapped” -- przy kilku dyskach wymiana to inny dysk, przy
jednym wyjęcie i ponowne włożenie. Edycja bez tej opcji zostawia wartość; `no` ją usuwa.
`--rotate-beep=yes|HH-HH|no` (razem z `--rotate-every`): niewymieniony dysk dodatkowo piszczy (karta dźwiękowa i głośnik PC)
przy każdym biegu monitora (domyślnie co kwadrans), od poniedziałku do piątku w podanych godzinach (`yes` = 08-16); mail zostaje. Host bez
głośnika: `deploy.sh --enable-beep`. Edycja bez tej opcji zostawia wartość; `no` ją usuwa.
`migrate-nocopy [--plan]` (root; deploy uruchamia ją przy każdej aktualizacji): relacja lokalna „tylko
migawki” założona przed 1.0.48 dostaje puste `dst =` i przeliczony cron, więc `[defaults] dst` nie zrobi
z niej kopii.
Przebiegi jednej repliki nigdy się nie nakładają: drugi kończy się z rc 75. Pierwsza kopia, która się
nie zmieści na dysku, jest odrzucana, zanim cokolwiek zostanie zapisane. Zaszyfrowany dataset bez
załadowanego klucza idzie tylko jako `--raw` (kopia zaszyfrowana); bez `--raw` polecenie odmawia
od razu, zamiast paść przy pierwszym przebiegu -- dodaj `--raw`, pomiń go `--exclude-child` albo
załaduj klucz. Kreator GUI dodaje `--raw` sam.

### Retencja

| czasownik | po co | przykład |
|---|---|---|
| `show-tiers` | szczeble retencji jednej relacji, z jej bloku w configu | `zfs-backup.sh show-tiers NAZWA` |
| `set-tiers` | zmień szczeble w configu jedną atomową podmianą; relacja jest potem bez szablonu | `zfs-backup.sh set-tiers NAZWA --tier=SZCZEBEL --keep=N --plan` |
| `save-profile --from-relation` | zapisz jako nowy szablon to, co relacja trzyma teraz (jej config) | `zfs-backup.sh save-profile --from-relation=NAZWA --as=NOWY` |
| `audit-source-retention` | audyt: które źródła pull nie mają ograniczonej retencji; `--apply` dopisuje brakujące | `zfs-backup.sh audit-source-retention` |
| `list-profiles` / `delete-profile` | szablony: lista; `delete-profile` kasuje własny szablon (fabrycznych nie), relacje z niego dalej chodzą, a plan mówi, ile ich jest | `zfs-backup.sh delete-profile NAZWA` |
| `migrate-templates` | (root; deploy uruchamia ją przy każdej aktualizacji) relacja z ukrytym szablonem (`hidden = yes`) albo `relacja-*` jest pokazywana jako „bez szablonu”, a ukryte pliki lądują w `<katalog szablonów>.retired-DATA`; `--plan` nic nie zapisuje | `zfs-backup.sh migrate-templates --plan` |
| `monitor` | uruchamia każdą linię monitora zarządzanego bloku, na każdym koncie, które go ma; werdykt na linię i najgorszy dla hosta; kod wyjścia jak silnik: 0/1/2/3 | `zfs-backup.sh monitor` |

### Odzysk

| czasownik | po co | przykład |
|---|---|---|
| `restore --plan` | co da się odtworzyć i skąd (tylko odczyt) | `zfs-backup.sh restore --plan` |
| `restore RELACJA` | odtwórz relację z jej kopii (patrz punkt 4) | `zfs-backup.sh restore NAZWA --yes` |
| `restore --from-copy` | odtwórz z kopii na tej puli, gdy rekordów relacji już nie ma — opis w [ODZYSK-Z-REPLIKI.md](ODZYSK-Z-REPLIKI.md) | `zfs-backup.sh restore --from-copy KOPIA --onto DATASET` |
| `browse` | snapshot kopii zamontowany tylko do odczytu w katalogu tymczasowym, pliki kopiujesz na zewnątrz, po wyjściu odmontowany (tylko systemy plików; root) | `zfs-backup.sh browse NAZWA --ask` |

### GUI

| czasownik | po co | przykład |
|---|---|---|
| `gui` | ekran sterowania (wymaga `python3`; F3 Relacje, F6 Replika); pasek tytułu pokazuje wersję pakietu | `zfs-backup.sh gui` |
| `settings` | ustawienia hosta (`settings.ini`): lista, `get KLUCZ`, `set KLUCZ=WARTOŚĆ... --yes`, `test-mail`, `--ask` | `zfs-backup.sh settings set alerts.site=Site-A --yes` |

---

## 12. Dobrze wiedzieć zawczasu

**Po odtworzeniu z cofnięciem następny backup odmówi.** To poprawne: kopia trzyma
snapshoty, których źródło już nie ma, i są jedynym śladem po tym okresie.
Odmowa wymienia je z nazwy i podaje wyjście — `zfs rollback -r <kopia>@<punkt>`
robi jedno i drugie naraz, bez roota i bez ponownego wysyłania.
