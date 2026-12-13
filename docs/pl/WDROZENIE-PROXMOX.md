# Wdrożenie na Proxmox — instrukcja krok po kroku

Dla administratora, który zna Linuksa i podstawy ZFS, ale ten pakiet widzi
pierwszy raz. Nie zakładamy znajomości wewnętrznej architektury — zakładamy, że
umiesz czytać `zfs list` i edytować plik w `vi`.

Wersja angielska: [DEPLOYMENT-PROXMOX.md](../en/DEPLOYMENT-PROXMOX.md).

---

## 1. Model, który wdrażamy

Dwa hosty Proxmox VE, **bez żadnego wcześniejszego zaufania** między nimi (nie
są w jednym klastrze, nie mają wymienionych kluczy SSH).

| Rola | Nazwa w przykładzie | Adres | Co robi |
|---|---|---|---|
| **Kolektor** | `pve-backup` | `192.168.1.10` | trzyma kopie, zarządza całością, **inicjuje połączenie** |
| **Źródło** | `pve-prod` | `192.168.1.20` | produkcja, oddaje dane, nic nie inicjuje |

Na źródle leżą typowe dla Proxmoksa datasety:

```
rpool/data/vm-100-disk-0      <- produkcyjna VM
rpool/data/vm-101-disk-0      <- produkcyjna VM
rpool/data/vm-999-disk-0      <- maszyna testowa, NIE chcemy jej w kopii
rpool/data/scratch            <- katalog roboczy
rpool/data/scratch/tmp-a        (i jego dzieci)
```

Na kolektorze kopie mają lądować pod `rpool/backups`.

### Dwie fundamentalne zasady, które warto zrozumieć od razu

**Kierunek: kolektor CIĄGNIE (pull).** To `pve-backup` łączy się do
`pve-prod`, nie odwrotnie. Konsekwencja bezpieczeństwa jest zasadnicza:
**włamanie na produkcję nie daje dostępu do kopii.** Serwer produkcyjny nie ma
żadnego klucza do kolektora i nie wie nawet, jak się tam dostać. Ransomware,
który zaszyfruje `pve-prod`, nie ma drogi do `rpool/backups`.

**Podział decyzji: źródło decyduje CO, kolektor decyduje JAK.** Listę
datasetów wybiera administrator *na maszynie źródłowej* — tam, gdzie wiadomo,
co jest czym. Harmonogram i retencję ustala kolektor. Dzięki temu nikt nie musi
zgadywać cudzego układu dysków.

---

## 2. Zanim zaczniesz

Na **obu** hostach:

- Proxmox VE z pulą ZFS (`rpool`),
- dostęp roota po SSH (na czas wdrożenia; docelowo zadania chodzą z konta
  delegowanego),
- łączność sieciowa kolektor → źródło (port 22 lub własny).

Wymagane pakiety (`zfs`, `mbuffer`, `zstd`) **doinstaluje `deploy.sh` sam** —
nie musisz tego robić ręcznie.

Sklonuj repozytorium na oba hosty, w to samo miejsce. Ścieżka `/root/scripts/zfs-snapshot-all`
to ścieżka `deploy.sh`: tam instaluje i aktualizuje pakiet (link `zfs-backup`, cron), więc
klon w innym miejscu zostałby obok nieużywany.

```bash
apt-get install -y git      # świeży Proxmox nie ma gita
git clone https://github.com/AdalbertKing/zfsbackup.git /root/scripts/zfs-snapshot-all
```

> **Debian 11 (Proxmox 7):** `security.debian.org` nie ma już pakietów bullseye, które wskazują
> listy apt, więc `apt-get install -y git` kończy się `404 Not Found`. Wtedy weź `git` i `git-man`
> z archiwum głównego, w tej samej wersji (pokazuje ją `apt-cache madison git git-man`, wiersz bez
> `security`), np. `apt-get install -y git=<wersja> git-man=<wersja>` z wersją podaną w linii 404.
> Dalsze pakiety (sudo, git na źródle) narzędzie instaluje samo. Gdy apt odpowie 404, przypina do najnowszej
> wersji spoza archiwum bezpieczeństwa każdy pakiet wymieniony w liniach 404 apta (do trzech prób), więc
> `git-man` i podobne też są objęte.

> **Nigdy nie kopiuj skryptów przez `scp`/`pscp` na hosty.** Aktualizacje
> chodzą co godzinę przez `--self-update` (`git merge --ff-only`). Plik podmieniony ręcznie
> zabrudzi drzewo i **trwale zablokuje automatyczne aktualizacje** na tym
> hoście — cicho, bez alertu.

> Godzinowa aktualizacja (`--self-update`) ma od `--ff-only` jeden wyjątek: repozytorium
> wydań założone od nowa z inną historią. Przyjmuje jego `main` tylko wtedy, gdy obie historie nie mają ani jednego
> wspólnego commita, a pliki są identyczne z tymi na hoście; w logu pisze
> „adopted the republished release history”. Ta sama reguła obowiązuje w `deploy.sh` dla
> checkoutu roota i konta delegowanego, więc godzinowa aktualizacja roota przepina też konto.
> Każda inna obca historia nadal jest odrzucana.

> Gdy po przesunięciu checkoutu `deploy.sh` się nie powiedzie (np. pełny dysk konta delegowanego),
> kolejny godzinowy bieg stosuje to samo wydanie ponownie, aż się uda: `update-control.sh` zapisuje
> wydanie, na którym host został zastosowany (`applied-revision` w `/root/.zfs-snapshot-all-update-state`).
> Host bez tego zapisu stosuje wydanie jeszcze raz. Aktualizacje wstrzymuje ręcznie
> `deploy.sh --hold-updates` (obejmuje też godzinowe pobranie konta delegowanego), zwalnia
> `--resume-updates`; `--rollback` wraca do poprzedniego wydania i sam wstrzymuje aktualizacje.

> **Crony nadążają za wydaniem (1.1).** Po każdym zastosowanym wydaniu (po cofnięciu też, jeśli wydanie, do którego wraca, ma to polecenie) aktualizacja
> uruchamia `zfs-backup.sh cron-refresh --yes`: blok crona każdego konta jest porównywany z tym, co to
> wydanie generuje z tej samej konfiguracji. Te same zadania -- każde słowo polecenia poza ścieżką kopii kodu silnika,
> datasety i końcówki w swojej kolejności, razem z kontami -- o innej porze albo ze wzorcem `-X` inaczej ujętym w cudzysłów są
> przepisywane; każda inna różnica (zadanie dodane, usunięte albo z innymi argumentami) niczego nie
> zmienia i wysyła jeden mail alarmowy („cron po aktualizacji”) z ich listą -- zainstaluj to sam po
> przeczytaniu. Konto, którego kopia kodu nie pobrała jeszcze wydania, jest porównywane w następnym
> godzinowym biegu; po dobie dalej w tyle to też alarm. Każde wydanie jest porównywane raz (zapisuje to
> `cron-refresh-rev` w tym katalogu): wydanie zastosowane przez starszą aktualizację bez tego kroku -- pierwsze,
> które go niesie -- jest porównywane w najbliższym godzinowym biegu. Porównanie dłuższe niż 30 minut jest przerywane
> z ostrzeżeniem i nie jest ponawiane co godzinę: porówna je następne wydanie (albo uruchom sam
> `zfs-backup.sh cron-refresh --yes`). Konfiguracje nie są zmieniane. Wynik: `/root/.zfs-snapshot-all-update-state/last-cron-refresh.log`;
> `zfs-backup.sh cron-refresh` bez `--yes` pokazuje to samo porównanie i niczego nie zmienia.

---

## 3. Procedura wdrożenia

Każdy krok ma wyraźnie zaznaczone, **na którym hoście** się go wykonuje.
Kolejność jest obowiązkowa.

To jest ręczna ścieżka krok po kroku. To samo robi kreator w GUI (F3 Relacje, Ins) albo jedno polecenie
`zfs-backup.sh --source=HOST: [--install]` (zob. `zfs-backup.sh --help`): paruje źródło, źródło samo proponuje swoje
datasety, a Ty wybierasz przed instalacją. Gdy na źródle brak pakietu, `zfs-backup.sh prepare-source HOST` go tam kładzie,
a kreator, jeśli pakiet na źródle jest w innej wersji niż na kolektorze, ostrzega i podaje polecenie aktualizacji
(`update-control.sh --self-update`).

### Krok 1 — przygotowanie kolektora `pve-backup`

```bash
cd /root/scripts/zfs-snapshot-all
./deploy.sh --backup-user=zfsbackup
```

Co się dzieje: instalują się zależności, powstaje konto delegowane
`zfsbackup` i wpis crona z automatyczną aktualizacją. Dataset na kopię (np.
`rpool/backups`) wybierasz przy zakładaniu relacji (kreator: pole Cel, CLI: `--target=`).
Wypisuje następny krok, `zfs-backup gui`: relacje, repliki i ich harmonogram tworzy sam pakiet,
więc linii crona nie pisze się ręcznie.

`--backup-user=zfsbackup` znaczy: **zadania backupu nie będą chodzić z roota.**
Warto — to ogranicza szkody, gdyby cokolwiek poszło nie tak.

Konto dostaje uprawnienia ZFS do datasetów hosta. Domyślnie są to `rpool/data`
i `rpool/ROOT/pve-1`, czyli układ Proxmoksa zainstalowanego na ZFS. Jeśli system
stoi na ext4 albo LVM, a dane są w innej puli (np. `hdd`), żadnego z nich nie ma
i `deploy.sh` kończy się błędem (brak tylko jednego daje ostrzeżenie; brak `rpool/ROOT/pve-1`, gdy `/` nie leży na ZFS, jest zwykłą linią, bez
ostrzeżenia). Podaj wtedy
swoje datasety:

```bash
./deploy.sh --backup-user=zfsbackup --grant-datasets=hdd
```

Lista jest zapamiętywana: kolejne uruchomienia i aktualizacje używają jej automatycznie.

Na starym systemie (Debian 10 / PVE 6) domyślny `awk` to mawk 1.3.3, który nie zna klas
znaków POSIX; `deploy.sh` sprawdza sam awk i przy błędzie instaluje `gawk`. Jeśli
`deploy.sh` uruchomiono bez `--backup-user`, kreator GUI przed pokazaniem planu proponuje
założenie wybranego w nim konta (np. `zfsbackup`). Instalacja kopii lokalnej dla konta nadaje mu
też zgodę na zamrażanie gości, gdy szablon zamraża, i odmontowuje (`canmount=noauto`)
zamontowany przez dawne zadanie dataset celu bez migawek i z mniej niż 1 MiB danych -- konto nie odmontuje go
przy pierwszym pełnym odbiorze. Plan mówi o obu.
Gdy na hoście leżą już kopie tych danych (reinstalacja, przyniesione dyski), kreator
proponuje cel, pod którym pójdą przyrostowo, a dla kopii w innym układzie pokazuje
`zfs rename -p`, które przenosi je tam, dokąd kopiuje relacja.

Sprawdź, że jest czysto:

```bash
./deploy.sh --check-only
```

### Krok 2 — zgłoszenie klienta (nadal `pve-backup`)

```bash
./zfs-backup.sh add-client prod01 --host=192.168.1.20 --mode=backup
```

- `prod01` — trwała nazwa tej relacji. **Nie zmieni się nigdy**, nawet gdy
  źródło zmieni adres IP. Używaj jej we wszystkich późniejszych komendach.
- `--mode=backup` — mówi: „nie wypisuję tu listy datasetów, wybierze ją
  administrator źródła". To jest ta ścieżka, którą chcesz. (Wariant `sync` —
  patrz rozdział 6.)

Komenda wypisze **ścieżkę do paczki parującej** (plik `.tgz`) i dokładne
polecenie do uruchomienia na źródle. Zapisz je.

Paczka nie zawiera żadnych sekretów kolektora — zawiera klucz publiczny i
parametry relacji.

### Krok 3 — przeniesienie paczki na źródło

Skopiuj plik `.tgz` na `pve-prod` dowolną drogą (`scp` z Twojej stacji
roboczej, pendrive, cokolwiek). To jedyny moment, gdy coś przenosisz ręcznie.

### Krok 4 — przyjęcie parowania na źródle `pve-prod`

```bash
cd /root/scripts/zfs-snapshot-all
./deploy.sh --join=/root/prod01-package.tgz
```

Powstaje dedykowane konto dla tej jednej relacji, z zainstalowanym kluczem
kolektora i — to ważne — **z zerowymi uprawnieniami do ZFS.**

To jest bezpieczny stan pośredni, nie niedoróbka: kolektor może się już
połączyć i zrobić `zfs list` (listowania `zfs allow` nie ogranicza), ale nie
może odczytać ani bajta danych, dopóki świadomie tego nie nadasz w kroku 7.

Komenda wypisze **LABEL** — etykietę tego parowania, potrzebną w kolejnych
krokach na źródle. Etykieta to krótka nazwa hosta kolektora (`hostname -s`),
nie adres źródła. W tej instrukcji kolektor nazywa się `pve-backup`, więc
etykietą jest `pve-backup`. To co innego niż nazwa relacji (`prod01`), która trafia do crona jako `-L`.

### Krok 5 — wygenerowanie pliku zakresu (`pve-prod`)

```bash
./deploy.sh --draft-scope=pve-backup
```

Powstaje `/etc/zfs-snapshot-all/peers/pve-backup.scope` — wygenerowany z
**prawdziwego** inwentarza ZFS tej maszyny, nie zgadnięty. W środku:
propozycja aktywnych sekcji plus pełna lista datasetów jako komentarz, z której
możesz dopisywać.

### Krok 6 — wybór datasetów i wykluczeń (`pve-prod`)

**To jest jedyny krok wymagający myślenia.** Edytujesz plik:

```bash
vi /etc/zfs-snapshot-all/peers/pve-backup.scope
```

Gramatyka ma cztery pola i żadnej magii:

| Pole | Znaczenie |
|---|---|
| `include_parent` | czy brać **sam** wymieniony dataset |
| `include_children` | czy brać **wszystko pod nim** |
| `exclude` | pomiń **dokładnie ten jeden** dataset |
| `exclude_tree` | pomiń ten dataset **i wszystko poniżej** |

#### Wariant A — z rekurencją i wykluczeniami (typowy)

Bierzemy wszystkie dyski VM spod `rpool/data`, ale bez maszyny testowej i bez
całego katalogu roboczego:

```ini
[dataset:rpool/data]
    include_parent   = no
    include_children = yes
    exclude          = rpool/data/vm-999-disk-0
    exclude_tree     = rpool/data/scratch
```

Czytaj to tak: *„sam `rpool/data` mnie nie interesuje (to kontener, nie dane),
wszystko pod nim tak, oprócz tej jednej maszyny i oprócz całej gałęzi
`scratch`."*

Efekt — objęte kopią zostaną `vm-100-disk-0` i `vm-101-disk-0`. Pominięte:
`vm-999-disk-0`, `scratch` i wszystkie jego dzieci.

#### Wariant B — bez rekurencji (wybór ręczny)

Gdy chcesz dokładnie wskazać, co ma być kopiowane, i nic więcej:

```ini
[dataset:rpool/data/vm-100-disk-0]
    include_parent   = yes
    include_children = no

[dataset:rpool/data/vm-101-disk-0]
    include_parent   = yes
    include_children = no
```

Tu `include_parent = yes` znaczy „ten konkretny dataset", a
`include_children = no` — „i nic pod nim" (dyski VM zwykle i tak nie mają
dzieci).

**Który wybrać?** Wariant A, jeśli reguła brzmi „wszystkie maszyny z tej puli".
Wariant B, jeśli backupujesz wybrane maszyny, a reszta świadomie zostaje poza.
Zwróć uwagę na ograniczenie opisane w rozdziale 7 — ono może przeważyć wybór.

Plik jest czytany jako **dane, nigdy jako kod**. Literówka, nieznane pole czy
zdublowana sekcja = odmowa z numerem linii i powrót do edycji, nie połowiczne
wdrożenie.

### Krok 7 — nadanie uprawnień (`pve-prod`)

```bash
./deploy.sh --commit-scope=pve-backup
```

Dopiero **teraz** konto kolektora dostaje uprawnienia ZFS — i dokładnie do
tego, co wybrał plik z kroku 6.

To celowo osobna, świadoma komenda: plik zakresu edytuje się często i z
pomyłkami, a nadanie uprawnień ma być jednym, przemyślanym aktem. Przed
wykonaniem zobaczysz **cały plan** (co zostanie nadane, co odebrane), a nie
odkrywanie go po drodze.

Ponowne uruchomienie po edycji pliku **także odbiera** to, czego nowy zakres
już nie obejmuje — ale wyłącznie w granicach tej relacji. Grant nadany przez
kogoś innego albo ręcznie jest dla tej komendy niewidzialny i pozostaje
nietknięty.

### Krok 8 — pierwsza kopia (wracamy na `pve-backup`)

```bash
./zfs-backup.sh seed prod01
```

Pełny transfer bazowy. Trwa tyle, ile trwa przesłanie danych — dla kilkuset GB
przez gigabit licz w godzinach. Można spokojnie puścić w `screen`/`tmux`.

### Krok 9 — weryfikacja połączenia (`pve-backup`)

```bash
./zfs-backup.sh verify-endpoint prod01
```

Potwierdza, że adres, którym połączenie faktycznie chodzi, działa i jest ten,
o którym myślisz. **Cron nie zostanie zainstalowany, dopóki ten krok nie
przejdzie** — to celowa bramka, nie formalność.

### Krok 10 — uruchomienie (`pve-backup`)

```bash
./zfs-backup.sh activate-client prod01
```

Dopiero teraz powstają wpisy w cronie. Od tej chwili backup chodzi sam.

### Krok 11 — sprawdzenie

```bash
./zfs-backup.sh status
./zfs-backup.sh test prod01
zfs list -r rpool/backups
```

Stan `active` = gotowe.

---

## 4. Gdzie wylądują dane (wariant `backup`)

Ścieżka docelowa składa się z: **cel + adres źródła + pełna ścieżka
źródłowa**:

```
rpool/backups/192.168.1.20/rpool/data/vm-100-disk-0
rpool/backups/192.168.1.20/rpool/data/vm-101-disk-0
```

Wygląda rozwlekle, ale jest jednoznaczne: po adresie od razu wiadomo, z
której maszyny pochodzi kopia, a oryginalna ścieżka jest zachowana w całości.
Dzięki temu jeden kolektor może przyjmować `rpool/data/vm-100-disk-0` z
dziesięciu różnych hostów bez żadnej kolizji nazw.

---

## 4a. Jak czytać wygenerowaną linię crona

Tych linii nikt nie pisze ręcznie — generuje je `gen-cron.sh` z pliku konfiguracyjnego. Ale
otwiera się je zwykle raz na pół roku, przy awarii, więc rozbiór jednego przykładu (skrócony;
minuta w pierwszym polu jest tu **tylko przykładowa** — każda relacja dostaje własną, patrz rozdział 5):

```text
17 * * * * … snapget.sh -m "automated_hourly_" -i -K /root/.ssh/pairing/192.168.1.20_ed25519     -A -L prod01 "zfsbackup-pve-backup@192.168.1.20:rpool/data/vm-100-disk-0"     "rpool/backups/192.168.1.20" …
```

| fragment | co znaczy | skąd się wziął |
|---|---|---|
| `17 * * * *` | co godzinę, w minucie wybranej dla tej relacji (tu :17) | `send_schedule` — kadencja z profilu, minuta dobrana na kolektorze |
| `-m "automated_hourly_"` | takim prefiksem nazywaj tworzone snapshoty; po nim rozpoznaje je retencja i monitoring | `prefix` |
| `-i` | przy nadrabianiu zaległości **przeskocz od razu do najnowszego stanu**, zamiast przechodzić przez wszystkie snapshoty po drodze. Szybciej i mniej danych, ale na kopii nie będzie stanów pośrednich | Twój `flags` |
| `-K …/192.168.1.20_ed25519` | loguj się na źródło **tym konkretnym kluczem** (tym z parowania). Robi to, co `ssh -i`, ale litera `i` była już zajęta — patrz wyżej | Twój `flags` |
| `-A` | **zmierz łącze i sam zdecyduj**, czy kompresja się opłaca. Wynik pamiętany tydzień: prędkość łącza per host, podatność danych per dataset | dokłada generator, domyślnie |
| `-L prod01` | ten transfer należy do **relacji `prod01`**. Dzięki temu `pause-client` i `disable-client` mogą go zatrzymać, zanim cokolwiek zrobi (patrz [PAUZA-I-BLOKADA.md](PAUZA-I-BLOKADA.md)) | `pair_label` |
| `"zfsbackup-…@192.168.1.20:rpool/data/vm-100-disk-0"` | **skąd bierzemy**: konto na źródle, jego adres i dataset. Ścieżka dosłowna — dokładnie to, co pokazuje tam `zfs list` | `src` |
| `"rpool/backups/192.168.1.20"` | **katalog bazowy, nie miejsce docelowe** | cel z `--target` + adres źródła |

Ostatni wiersz to najczęstsze nieporozumienie. Dane **nie** wylądują w
`rpool/backups/192.168.1.20`, tylko o kilka poziomów głębiej — skrypt dokleja pod spodem całą
oryginalną ścieżkę ze źródła:

```text
rpool/backups/192.168.1.20/rpool/data/vm-100-disk-0
```

czyli dokładnie to, co opisuje rozdział 4. Gdybyś w tym miejscu wpisał(a) ręcznie od razu pełną
ścieżkę docelową, kopia wylądowałaby o poziom za głęboko, a każdy przebieg robiłby pełny transfer
od zera.

Linia monitora dla tego samego datasetu wygląda tak:

```text
*/15 * * * * … check-snap-age.sh -L prod01 "rpool/backups/192.168.1.20/rpool/data/vm-100-disk-0"     "automated_hourly" 90m 150m …
```

— czyli sprawdza **cel**, nie źródło, i zna tę samą etykietę relacji, więc podczas pauzy
odpowiada „to normalne, ta relacja stoi" zamiast budzić Cię co 15 minut.

---

## 5. Co się dzieje po wdrożeniu

Retencję i harmonogram wybiera **profil** (w GUI przy zakładaniu relacji, np.:
`default`, `full`, `d7h24`, `d30h24`, `m31w4d7h24`, `m12w4d7h24-gfs`; wszystkie dostarczane to pliki w `profiles/`,
opis w `profiles/README.md`; nazwa mówi, ile się trzyma). Relacja, której nikt nie przypisał innego profilu,
dostaje `default`, wartości z `profiles/default.conf`:

| Szczebel | Prefiks snapshotów | Zostaje | Alert: ostrzeżenie / krytyczny |
|---|---|---|---|
| godzinowy | `automated_hourly_` | **24** | 90 min / 150 min |
| dzienny | `automated_daily_` | **7** | 30 h / 48 h |
| tygodniowy (niedziela) | `automated_weekly_` | **4** | 8 dni / 10 dni |
| miesięczny | `automated_monthly_` | **3** | 35 dni / 40 dni |

To retencja **płaska**, nie GFS: każdy szczebel to **osobna rodzina
snapshotów**, robiona własnym zadaniem (własny `send_schedule`) i sprzątana
własnym zadaniem (własny `prune_schedule`), a licznik trzyma po prostu N
najnowszych sztuk danej rodziny, niezależnie od ich wieku. Dzięki temu długa
przerwa w dopływie nowych kopii (np. źródło wyłączone na miesiąc) nic nie
wypycha z kopii. Dłuższą historię dają inne profile (np. `full` trzyma 12
miesięcznych).

**Minuty.** Wartości w rodzaju „godzinowy o :01, sprzątanie o :21" to tylko
wartości wyjściowe szablonu. Kolektor dobiera relacji **własną wolną minutę**
(liczoną z jej nazwy, z pominięciem minut już zajętych na tym hoście), a w relacji
każdemu kolejnemu datasetowi następną wolną minutę, bo datasety jednej relacji czytają
tę samą pulę przez to samo łącze, więc idą jeden po drugim; na kolektorze jedno
zadanie zarządzane (wysyłka, sprzątanie po którejkolwiek stronie, replika) na minutę.
Wysyłka idzie w swojej minucie, sprzątanie kopii na celu w pierwszej wolnej minucie nie wcześniej niż
**20 minut po niej**, sprzątanie snapshotów na źródle (przez SSH) **40 minut później**.
Profil z kilkoma szczeblami zachowuje odstępy między nimi — każdy szczebel jest przesunięty o
minutę relacji. Dataset, który już działa, zachowuje swoje minuty (edycja nie przesuwa
harmonogramu). Dzięki temu zadania nie startują w jednej minucie na tym samym
łączu i dyskach. Faktyczne godziny zobaczysz w wygenerowanych liniach crona.

**Źródło, które sprzątnęło, gdy kolektora nie było.** Kolektor zostawia na źródle zakładkę `tgt-` przy najnowszej
migawce, jaką trzyma. Gdy tej migawki już nie ma na źródle, pojedynczy dataset (bez `-r`) idzie dalej od zakładki:
przyrost od zakładki do pierwszej następnej migawki, której `-E` nie wyklucza, potem reszta do najnowszej, więc
migawki zrobione po drodze też dochodzą (z `-i`: tylko jedna różnica). Dawniej bieg wracał do starszej wspólnej
migawki, a `zfs recv -F` kasował na kopii migawki nowsze. Migawki Proxmoksa `__replicate_` nigdy nie są pierwszym
krokiem. Ta droga zachowuje pozostałe zabezpieczenia: wysyłka na ścieżkę sync albo dokładną (`-t`), której kopię
zapisano po jej najnowszej migawce, jest odmawiana, a gdy migawek między zakładką a najnowszą nie da się wylistować
w całości, bieg odmawia i następny próbuje od nowa.

Alerty idą mailem. Domyślnie jeden zbiorczy raport dziennie na host; na czas
wdrażania warto przełączyć na natychmiastowe:

```bash
./deploy.sh --alerts=immediate
```

Temat mówi, czym jest mail: `[ZFS][REPORT]` raport dzienny, `[ZFS][WARNING]` ostrzeżenie, pojemność puli albo
przyrost danych, `[ZFS][ALERT]` nieudany bieg. Reguła pocztowa łapiąca `[ZFS]` działa dalej; reguła na stare
`[ZFS CAPACITY]` albo `[ZFS GROWTH]` wymaga nowego tematu. Bez nazwy instalacji nadawca i temat niosą pełną nazwę hosta (`hostname -f`),
nigdy krótką. Gdy jedna osoba dostaje maile z kilku instalacji, nazwij każdą: F10 (ustawienia hosta), albo

```bash
./zfs-backup.sh settings set alerts.site=Site-A --yes
```

albo przy wdrożeniu `./deploy.sh --site=Site-A` (litery, cyfry, `.` `_` `-`); `deploy.sh` ostrzega, gdy nazwy
brak. Nadawca każdego maila (raport dzienny i każdy alert) brzmi wtedy `zfs-backup Site-A pve-backup.firma.pl`,
a temat alertu `[ZFS][ALERT] Site-A pve-backup.firma.pl: …`.

### Poczta na czystym Debianie (nie-Proxmox)

Na Proxmoksie to działa samo, bo instalator PVE konfiguruje postfixa. **Na
czystym Debianie zwykle nie ma żadnego MTA** — i wtedy backup chodzi
poprawnie, a każda awaria jest niema.

`deploy.sh` doinstaluje pakiet `mailutils`, ale to daje tylko *polecenie*
`mail`. Dostarczanie wymaga MTA, czyli osobnego pakietu. Dlatego skrypt
**wydaje osobny werdykt** o alertowaniu — w każdym trybie, także w
`--check-only`:

```
alert delivery: postfix present, no queued mail -- prerequisites OK; actual delivery UNVERIFIED in this run (--test-mail probes it)
ALERTING IS NOT WIRED UP: 'mail' exists but no MTA provides sendmail(8)
mail transport present (postfix) but 3 message(s) are STUCK IN THE QUEUE
```

Jeśli zobaczysz którykolwiek z dwóch ostatnich, alerty z tego hosta nie
działają. Gdy poczta stoi w kolejce, werdykt pokazuje też przyczynę zapisaną przez
postfiksa i sposób naprawy, np.:

```
why: connect to mx.example.com[192.0.2.25]:25: Connection refused
fix: outbound port 25 is blocked or unreachable from here -- send through your mail provider instead: deploy.sh --smtp-relay=SMTP-SERVER:587 --smtp-user=ACCOUNT
```

Można też samemu zainstalować i skonfigurować MTA (`apt-get install postfix`,
przy pytaniu instalatora **„Local only"** dla poczty do lokalnego roota).

### Wysyłka przez skrzynkę dostawcy poczty (`--smtp-relay`)

Wiele sieci blokuje wychodzący port 25, a wiele serwerów pocztowych odrzuca
pocztę od `root@<host>.lan`. Wtedy host musi wysyłać przez konto pocztowe u
dostawcy, tak jak program pocztowy:

```bash
./deploy.sh --email=ty@example.com --smtp-relay=smtp.example.com:587 --smtp-user=ty@example.com
```

Najpierw host się przedstawia: pełna nazwa (FQDN), adresy i firma (`alerts.site`);
w terminalu trzeba potwierdzić (`y`), inna odpowiedź kończy przebieg bez zmian.
Dwa hosty dwóch firm mogą mieć tę samą krótką nazwę (`pve0`). Bez terminala albo z
`--smtp-password-file` ta linia jest tylko wypisana.

Hasło jest pytane w terminalu, zanim cokolwiek się zmieni (bez terminala:
`--smtp-password-file=PLIK`, pierwsza linia); nigdy nie idzie w linii poleceń.
Następnie `deploy.sh`:

- na hoście bez żadnego MTA instaluje postfiksa (przed fazą 1, żeby `mailutils`
  nie ściągnął exim4), a do logowania `libsasl2-modules`; zainstalowane pakiety
  zostają także po nieudanym dalszym kroku. Hosta, którego poczta idzie przez inny
  MTA (exim4, msmtp), odmawia, zanim cokolwiek zmieni, i podaje polecenie zamiany;
- kopiuje `main.cf`, `sasl_passwd`, `sasl_passwd.db` i `smtp_generic` do
  `/etc/postfix/zfs-backup-relay.bak-<czas>/` i dopiero potem ustawia relay, TLS
  (STARTTLS na 587, TLS od pierwszego bajtu na 465), logowanie (`sasl_passwd`,
  prawa 600) i nadawcę: adresy tego hosta (`myhostname`, `myorigin`) wychodzą
  jako `--smtp-from` (domyślnie `--smtp-user`, gdy jest adresem). Cudze
  `smtp_generic_maps` zostaje nietknięte; domeny hosta nie przepisuje, gdy jest
  równa domenie odbiorcy alertów; ostrzega, gdy adres nadawcy jest taki sam jak odbiorcy alertów
  (zalecana osobna skrzynka do wysyłania);
- odczytuje wynik z `postconf`; przy każdym błędzie przywraca zapisane pliki i
  mówi to wprost;
- wysyła mail testowy z własnym Message-ID i czyta log postfiksa tylko dla tej
  wiadomości: pokazuje `status=sent`; odmowę serwera (np. DMARC) podaje słowami
  serwera i dopisuje sposób naprawy. Gdy w logu nie ma linii tej wiadomości
  (journald trzyma tylko ostrzeżenia, brak `/var/log/mail.log`), wynik brzmi
  „UNKNOWN” -- sprawdź skrzynkę.

Bez `--smtp-relay` konfiguracja poczty zostaje dokładnie taka, jaka była, więc
host z własną działającą pocztą ją zachowuje. `--check-only
--smtp-relay=HOST:PORT` niczego nie zmienia: sprawdza, czy serwer odpowiada na tym
porcie, i ostrzega, gdy poczta hosta idzie przez inny MTA (wtedy prawdziwy przebieg
odmówi).

`--email=ADRES` przy istniejącym `/etc/zfs-alert.conf` niczego nie zapisuje (istniejąca
konfiguracja wygrywa). Gdy adres różni się od zapisanego, `deploy.sh` ostrzega, dokąd
naprawdę idą alerty (mail testowy na `ADRES` dowodzi tylko tego adresu), i podaje
polecenie: `zfs-backup.sh settings set alerts.email=ADRES --yes`.

**Sprawdzenie po fakcie** — najprostszy dowód, że poczta faktycznie wychodzi:

```bash
./deploy.sh --check-only
mailq
```

Pusta kolejka po wysyłce znaczy, że wiadomość wyszła z hosta; mail testowy czyta
dodatkowo log postfiksa, bo wiadomość odrzucona przez serwer też znika z kolejki
(jako zwrot).
Wiadomości zalegające w `mailq` znaczą, że alerty są produkowane i nie
docierają — to stan do naprawy, nie kosmetyka.

---

## 6. Wariant `sync` — lustro zamiast archiwum

Zamiast `--mode=backup` w kroku 2:

```bash
./zfs-backup.sh add-client prod01 --host=192.168.1.20 --mode=sync
```

Różnica jest jedna, ale zasadnicza: **ścieżki są odtwarzane jeden do jednego.**

Tak samo **migawki**: relacja `sync` jest lustrem. Każde ściągnięcie niesie
`snapget.sh -M`, więc to, co źródło usunie ze swojej retencji, znika tu przy
następnym przebiegu, a cel nie ma własnej retencji. Historia dłuższa niż
retencja źródła to zadanie relacji `backup`, nie `sync`. „Zniknęła ze źródła” rozstrzyga GUID: migawka
przemianowana na źródle zostaje, a migawka, która tylko dzieli nazwę z migawką źródła, ale ma inny GUID, liczy się
jako nieobecna na źródle. Gdy lista GUID-ów którejś strony nie daje się odczytać albo nie zgadza się z jej listą
nazw, nic nie jest kasowane.

Relacja `backup` z kolei sprząta na swoim celu także migawki **obce** tak jak
własne. Każde ściągnięcie niesie `-I`, więc wszystko, co źródło trzyma
pomiędzy dwiema naszymi migawkami — ręczną, rodzinę innego narzędzia —
ląduje na kopii i inaczej zostawałoby tam na stałe. Dlatego `[dataset:]` celu
(i jego drabina `[prune:]`) ma `prune_foreign = yes`; gen-cron wtedy renderuje
sprzątanie najdrobniejszego szczebla bez wzorca nazwy i z
`-P "<rodzina>:all"` dla każdej innej rodziny sprzątanej w tym miejscu. Obca
migawka liczy się więc razem z godzinowymi i znika, kiedy zniknęłaby godzinowa.
Rodziny replik trzymają dwie najnowsze.

```
źródło:  rpool/data/vm-100-disk-0
cel:     rpool/data/vm-100-disk-0     <- identyczna ścieżka, drugi host
```

Nie ma przedrostka z etykietą, nie ma `--target` (podanie go zostanie
odrzucone) — nie ma czego nazywać, skoro układ ma być identyczny.

**Kiedy tego użyć:** gdy budujesz maszynę zapasową gotową do przejęcia roli,
a nie archiwum. Po awarii `pve-prod` maszyny stoją na `pve-backup` pod tymi
samymi ścieżkami, których szuka konfiguracja Proxmoksa.

**Kiedy NIE:** `sync` **odmówi sparowania z hostem z tego samego klastra
PVE** — i słusznie. W jednym klastrze ta sama ścieżka to fizycznie ten sam
dataset, więc „źródło" i „cel" byłyby jednym obiektem, a synchronizacja
nadpisywałaby dane same sobą. Bramka stoi przy zgłoszeniu klienta, zanim
cokolwiek zostanie sparowane.

Wykluczenia i rekurencja działają dokładnie tak samo — plik zakresu jest ten
sam. Zmienia się wyłącznie mapowanie ścieżek.

---

## 7. Ograniczenia, o których musisz wiedzieć

Nazywamy je wprost, bo każde z nich zaskoczy Cię później, jeśli nie teraz.

### 7.1. Nowy dataset: zależy od kształtu zakresu

To najważniejszy punkt tej instrukcji.

**Pełne poddrzewo** (`include_parent = yes` i `include_children = yes`, bez żadnego
`exclude` ani `exclude_tree`) zostaje jednym korzeniem rekurencyjnym: silnik rozwija je na źródle
**przy każdym biegu** (`snapget -R`), a uprawnienie korzenia dziedziczą potomkowie. Dataset utworzony pod takim korzeniem
jutro dołącza przy najbliższym biegu crona, bez żadnej komendy.

Zakres **zawężony ręcznie** — z wykluczeniami albo z wyłączonym `include_parent` / `include_children`,
jak w wariantach A i B z kroku 6 — jest rozwijany w **konkretną listę datasetów w momencie aktywacji**
(uprawnienia nadaje `--commit-scope`) i ta lista zostaje zamrożona; aktywacja mówi to w logu
(„is hand-narrowed ..."). Jeśli jutro utworzysz `rpool/data/vm-102-disk-0`, **nie trafi ona do kopii** — nie ma
uprawnień i nie ma jej na liście.

Nie jest to błąd, tylko konsekwencja modelu: uprawnienia nadaje się świadomie,
per dataset. Ale znaczy to, że przy zakresie zawężonym **każda nowa maszyna wymaga jednej komendy na
kolektorze**, która robi cały obieg po obu stronach (plik zakresu na źródle, ponowne nadanie uprawnień,
ponowna aktywacja i pierwsza kopia nowego datasetu):

```bash
./zfs-backup.sh add-source prod01 rpool/data/vm-102-disk-0          # plan; z --yes wykonuje
```

W GUI to lista datasetów relacji (`set-datasets`). Ręcznie to dwie komendy na
źródle:

```bash
./deploy.sh --draft-scope=pve-backup   # tylko gdy plik zakresu nie istnieje
./deploy.sh --commit-scope=pve-backup  # po sprawdzeniu/uzupełnieniu pliku
```

a następnie na kolektorze:

```bash
./zfs-backup.sh activate-client prod01   # przegeneruje zadania
```

> **Wpisz to do swojej procedury tworzenia VM.** Maszyna, o której backupie
> wszyscy są przekonani, a której nikt nigdy nie skopiował, to najdroższy
> możliwy sposób odkrycia tego ograniczenia.

Dla zakresu zawężonego automatycznego obejmowania nowych datasetów nie ma:
uprawnienia zostają nadawane świadomie, per dataset.

### 7.2. Kopie są crash-consistent, nie application-consistent

W trybie pull konto kolektora **domyślnie nie ma prawa zamrozić systemu plików gościa** (quiesce) —
maszyna wirtualna żyje na zdalnym hoście. Profil `default` prosi o zamrożenie (`auto,degrade`) na szczeblach
dziennym, tygodniowym i miesięcznym (godzinowy nie zamraża). Bez prawa migawka dochodzi niezamrożona:
nazywa się `..._crash_...`, przebieg kończy się kodem 8, a raport dzienny liczy to jako ostrzeżenie
(stan „bez zamrożenia"), nie jako błąd. Prawo jest opcją do świadomego nadania: na źródle
`deploy.sh --join=… --allow-quiesce` daje kontu parowanej relacji prawo
zamrażania gości, których dyski leżą pod nadanymi datasetami (decyzja należy do
źródła — paczka parująca o to nie prosi). Szczebel z zamrażaniem, w którego zakresie nie ma dysku gościa
(`vm-N-disk-M`, `subvol-N-disk-M`), robi zwykłą migawkę i nie potrzebuje tego prawa. Bez tego snapshot odpowiada stanowi
„jakby wyciągnięto wtyczkę": systemy plików odtworzą się z dziennika, ale baza
danych w trakcie transakcji może wymagać własnego odzyskiwania.

Dla większości zastosowań to wystarcza. Dla baz z twardym wymogiem spójności
aplikacyjnej potrzebny jest backup po stronie aplikacji (dump) **obok** tego
mechanizmu.

### 7.3. Zmiana adresu źródła

Gdy `pve-prod` zmieni IP, **nie parujesz od nowa.** Nazwa `prod01` jest
niezależna od adresu:

```bash
./zfs-backup.sh set-endpoint prod01 --host=192.168.5.20
./zfs-backup.sh verify-endpoint prod01
./zfs-backup.sh activate-client prod01
```

Jeśli VPN zachowuje ten sam `host:port` — nie robisz nawet tego, wystarczy
`verify-endpoint`.

---

## 8. Podłączenie drugiego źródła

Ten sam kolektor obsługuje wiele źródeł. Powtarzasz kroki 2–10 z nową nazwą:

```bash
./zfs-backup.sh add-client prod02 --host=192.168.1.21 --mode=backup
```

Każda relacja dostaje **własne konto na źródle, własny klucz i własny zakres
uprawnień**. Relacje o sobie nawzajem nie wiedzą i nie mogą się nawzajem
dotknąć — kompromitacja jednego źródła nie otwiera drogi do pozostałych.

### Zmiana relacji, która już działa

Żeby zmienić retencję albo harmonogram, nie kasuj i nie zakładaj relacji od
nowa:

```bash
./zfs-backup.sh edit-relation prod01 --profile=full --plan
./zfs-backup.sh edit-relation prod01 --profile=full --yes
```

Sekcje relacji są generowane od nowa z profilu, tak jak przy zakładaniu, i
instalowane tą samą drogą: z podglądem i z tymi samymi bramkami. Żadne dane nie
są wysyłane ponownie. Bez `--profile` użyty zostaje profil zapisany przy
relacji, co daje starszej relacji dzisiejsze rozłożenie minut. Rodzina
snapshotów musi pozostać ta sama: profil bez wspólnej rodziny to nowa relacja
(`delete-relation`, potem założenie od nowa), nie edycja. Edytować można tylko
relację zainstalowaną (aktywną). W GUI: Enter na relacji w F3, potem `e`.

---

## 9. Demontaż

Na kolektorze całość jednym poleceniem (w GUI: Del na F3):

```bash
./zfs-backup.sh delete-relation prod01          # plan; z --yes wykonuje
```

Robi po kolei `remove-client` tutaj, `deploy.sh --leave` na źródle (pomija je, gdy ten sam host obsługuje
inną relację) i usuwa pozostały po relacji rekord, który trzyma jej NAZWĘ, więc „usuń i załóż od nowa" działa.
**Nie kasuje danych** w `rpool/backups` (chyba że dodasz `--destroy-copies`) — jeśli mają zniknąć, robisz to
świadomie.

Po kawałku, gdy tak wolisz: `./zfs-backup.sh remove-client prod01` (zadania z crona, wpis klienta, sekcje configu;
rekord `removed` zostaje i trzyma nazwę), a na źródle (sprząta konto, klucz i uprawnienia ZFS tej relacji):

```bash
./deploy.sh --leave=pve-backup
```

---

## 10. Ściąga — cała procedura

```bash
# --- KOLEKTOR pve-backup ---
./deploy.sh --backup-user=zfsbackup
./zfs-backup.sh add-client prod01 --host=192.168.1.20 --mode=backup
#   -> przenieś wypisaną paczkę .tgz na pve-prod

# --- ŹRÓDŁO pve-prod ---
./deploy.sh --join=/root/prod01-package.tgz
./deploy.sh --draft-scope=pve-backup
vi /etc/zfs-snapshot-all/peers/pve-backup.scope      # wybór + wykluczenia
./deploy.sh --commit-scope=pve-backup

# --- KOLEKTOR pve-backup ---
./zfs-backup.sh seed prod01
./zfs-backup.sh verify-endpoint prod01
./zfs-backup.sh activate-client prod01
./zfs-backup.sh status
```

---

## 11. Gdy coś nie działa

| Objaw | Gdzie szukać |
|---|---|
| `seed` kończy się błędem uprawnień | czy `--commit-scope` na pewno wykonane? `zfs allow rpool/data` na źródle |
| `verify-endpoint` odmawia | adres/port; komunikat rozróżnia „nie mogę się połączyć" od problemu z danymi |
| brak wpisów w cronie | klient nie doszedł do `endpoint_verified` — sprawdź `status` |
| nowa VM nie jest kopiowana | to punkt 7.1, nie awaria |
| aktualizacje przestały przychodzić | `git -C /root/scripts/zfs-snapshot-all status` — brudne drzewo blokuje `--ff-only`; sprawdź też, czy aktualizacje nie są wstrzymane (`--hold-updates`, `--rollback`: plik `update-hold` w `/root/.zfs-snapshot-all-update-state`), zwalnia `deploy.sh --resume-updates` |
| backup działa, ale nie ma alertów | `./deploy.sh --check-only` wyda werdykt o poczcie; potem `mailq`. Na nie-Proxmoksie zwykle brak MTA (rozdz. 5) |
| `mailq` pokazuje `alias database unavailable` | brak `/etc/aliases.db` — `newaliases` odbudowuje |

Stan całości zawsze pokaże:

```bash
./zfs-backup.sh status
./deploy.sh --check-only
```
