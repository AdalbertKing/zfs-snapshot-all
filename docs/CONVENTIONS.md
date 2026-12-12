# Konwencje pakietu — kanon

Uchwała z 2026-08-21, po audycie klasy „to samo pojęcie, inna gramatyka
zależnie od warstwy". Ten dokument jest **normatywny**: nowy kod ma się
stosować, istniejący był do niego doprowadzony w koszykach A (PR #98)
i B/C (PR tej zmiany). Rozjazdy, które ZOSTAJĄ, są wymienione na końcu —
każdy z powodem, nie z przeoczenia.

## 1. Listy datasetów

**Przecinek.** Wejście przyjmuje też spacje (`dataset_list_split`,
`lib-scope.sh`) — bo wewnętrzny format przechowywania jest spacjowy i
istniejące manifesty muszą się parsować — ale dokumentujemy i emitujemy
przecinek. Dotyczy każdej flagi przyjmującej więcej niż jeden dataset.

## 2. Konto delegowane

Dwa czasowniki, dwie flagi — to jest **rozróżnienie**, nie rozjazd:

- `--local-user=NAME` — **wybór**: jako kto mają chodzić zadania (zfs-backup
  i deploy znaczą tu to samo);
- `--backup-user=NAME` — **bootstrap**: utwórz/utrzymuj konto delegowane.

Konto nigdy nie pochodzi z `server.conf` — jest faktem relacji.

## 3. Druga maszyna

`--host` to forma zwykła (zfs-backup), `--peer` forma deploy'a (aliasowane
wzajemnie od tej uchwały), `--lan` alias historyczny. W configu `src`/`dst`
zostają — to strony transferu, nie nazwa maszyny.

**Dwukropek**: w `--source=HOST:DATASET` oddziela dataset, w
`--host=HOST:PORT` port. Zostaje (obie formy są zakorzenione), ale
`--source` z datasetem złożonym z samych cyfr ostrzega, że wygląda to na
port.

## 4. Czasowniki

- **Audyt bez skutków**: `--plan` (alias `--check-only` w deploy zostaje).
- **Wykonanie**: `--install` tam, gdzie efektem jest blok crona;
  `--apply` tam, gdzie efektem jest przepisanie configu;
  `--commit-scope` dla podpisania zakresu. Trzy słowa zostają — nazywają
  różne skutki, nie ten sam.
- Silniki działają domyślnie (`-n` = dry-run) — zamrożone i słusznie:
  to narzędzia-motory, nie planery.

## 5. Potwierdzenia

Każdy prompt przyjmuje `t|T|tak|TAK|y|Y|yes|YES`. Wszystko inne = odmowa.
Każda komenda z promptem ma `--yes` i `-y`.

## 6. Kody wyjścia

`0` czysto · `1` awaria narzędzia · `2` błąd użycia · `3` **znaleziska**
(raport, na który się reaguje — nie awaria). `check-snap-age` ma własny
kontrakt monitorowy (0/1/2/3=UNKNOWN) i jest z niego **wyłączony** — to
kontrakt Nagios-kształtny, starszy i zamrożony.

## 7. Pola configu

- `keep` = licznik (ile zatrzymać); `retain` = surowe flagi retencji
  (biała lista, patrz koszyk A3); `age` = to samo co retain w sekcji
  bookmarków. Wielka litera = licznik, mała = wiek — **wielkość litery
  zmienia znaczenie** i generator ostrzega przy podejrzanej małej.
- Rekursja: `[dataset:]` ma `no|flat|atomic` (dwa tryby wysyłki silnika);
  `[prune:]`/`[prune-bookmarks:]` mają `yes|no` (delsnaps ma jedną
  rekursję). Odmowa `flat`/`atomic` w sekcji prune tłumaczy mapowanie.
- `prefix` (co tworzę) i `pattern` (co tnę) muszą się widzieć — generator
  to krzyżowo sprawdza wszędzie tam, gdzie oba są w zasięgu.

## 8. Wersja

`--version` wszędzie. Silniki noszą własne `VERSION='vX.Y'`;
`deploy.sh`/`zfs-backup.sh` drukują SHA checkoutu — bo wdrożeniem JEST
godzinny `git pull`, więc SHA to uczciwa wersja.

## 9. Rozjazdy, które ZOSTAJĄ (i dlaczego)

| co | gdzie | dlaczego zostaje |
|---|---|---|
| `-F` = reconcile vs clear-cut | silniki | zamrożone; kontrakt z każdym crontabem floty. Bariera: lint `retain`/`age` + `ssh_flags` |
| `-H` = historia vs licznik | silniki | jw. |
| `-v N` vs `-v` bool | silniki vs delsnaps/monitor | jw.; wskazówki w deploy poprawione, kandydat na okno odmrożenia |
| pozycyjne odwrócone (snapsend/snapget) | silniki | celowe od v2.61, udokumentowane |
| delsnaps bez flag = skasuj wszystko | delsnaps | **decyzja właściciela** (filozofia admin-tool); generator odmawia wyemitowania takiej linii, ręczne użycie pozostaje na odpowiedzialność operatora |
| `3` = UNKNOWN w check-snap-age | monitor | kontrakt monitorowy, zamrożony |
| wiek `1h` przy progu `90m` | check-snap-age | zamrożony; kandydat na okno odmrożenia |
| `schedule` vs `*_schedule` | config | sekcja bookmarków ma jedno zadanie, reszta trzy; ujednolicenie = migracja configów floty za kosmetykę |
| cztery słowa na „zatrzymaj" | całość | to cztery RÓŻNE mechanizmy; słownik nazywa różnice, patrz LAB-RUNBOOK §9 |

## 10. Okno odmrożenia silnika — stanowisko

Nie odmrażać dla B/C — wszystko powyżej dało się zrobić nad silnikiem.
Odmrozić **raz**, przy zaplanowanej operacji czasów (silnik ma zwracać
czasy operacji wyższym warstwom), i w tym samym oknie zabrać kandydatów
z tabeli §9 (`-v N` w delsnaps/monitorze, format wieku w komunikatach
monitora, ewent. `-Q` w snapsend dla parytetu). Jedno okno, jedna
kampania ponownego dowodu na żywo — nie śmierć przez tysiąc odwilży.

## 11. GUI

- Klawisze okna stoją tylko na jego dolnej ramce, przy akcji; klawisze F tylko na pasku. Treść okna nie niesie listy klawiszy.
- Jeden wygląd przeglądania w całym pakiecie: wzór to F2 Przebiegi (tabela z nagłówkami, panel faktów, zakładka na dole; `render_tabbed`). Żaden panel nie rysuje własnego drzewa.
- GUI pokazuje prawdę ZFS: prawdziwe `dataset@migawka` i kolumny jak `zfs list -t snapshot`; etykieta zastępcza najwyżej obok nazwy, nigdy zamiast.
- Proste, bez udziwnień. Operację projektuje się całościowo (decyzję podejmuje polecenie CLI, GUI ją pokazuje i potwierdza), nie łata okno po oknie.
- Nowy rodzaj relacji idzie ustaloną ścieżką okien (Ins / e / Del). Czego odmawia CLI, a GUI ma pokazać, naprawia się w CLI; klawiszy się nie chowa ani nie zastępuje objaśnieniem.
- Polskie teksty: krótko, informatycznie prosto, jeden fakt na linię. Słowa „zasiew” się nie używa: „pierwsza migawka”, „pierwsza kopia”, „pierwszy bieg”.
- Formularze i kreator w whiptail; tabele F2-F6 w curses (wyjątki: siatka szczebli `tui/grid.py`, drzewo wyboru datasetów). GUI w przeglądarce nie — na hostach PVE zajmuje port 8006.
- Żadnych ukrytych szablonów: szablon to tylko ściąga przy tworzeniu relacji. Relacja zmieniona ręcznie to relacja bez nazwy szablonu.
- Drobne zmiany etykiet, grup pól i nawiasów wykonawca robi sam i zgłasza; układ ekranów, nowe klawisze i logika idą przez właściciela.

## 12. Kanon produktu

- Relacja to para hostów, wiele datasetów w jednej; nazwa relacji to nazwa hosta po drugiej stronie.
- To narzędzie świadomego administratora: nie poprawiamy i nie ograniczamy składni, którą wpisuje admin (jak `rm`). Odmowy zostają tam, gdzie chronią cudze dane; zgadywanie intencji nie jest powodem do odmowy.
- Żadnych automatycznych objazdów ani przekierowań złego wejścia: jedna intencja, jedna jawna droga; zły wybór kończy się odmową z komunikatem.
- Profile to szablony dla admina, projektowane od kształtu retencji; nie są kopią ręcznie dzierganej produkcji.
- `migrate-profile` to narzędzie CLI dla nas, nie funkcja GUI; żaden nowy czasownik go nie dubluje.
- Grant szerszy niż replikacja przy `--exclude` jest zaakceptowany i nie jest luką: zawężenie kosztuje automatyczne dołączanie nowych datasetów.
- Drabina GFS (`-G`) po przestoju dłuższym niż jej zasięg kasuje migawki. Decyzja właściciela: zostaje, zachowanie jest opisane w nagłówku `delsnaps.sh`.
- Rozjazd celu (migawki po wspólnej bazie, także puste, albo `written`): kopia pod bazą i lustro
  (`snapget -M`) idą za źródłem (`recv -F` z wpisem w logu; lustro odmawia, gdy ścieżka to dysk
  działającego gościa); sync bez `-M` i push bez bazy, `-t`: `written` != 0 to odmowa. Brak wspólnej
  migawki albo stan nieustalony: odmowa. Zmiana tej polityki wymaga słowa właściciela.
- Po instalacji CONFIG v4 jest jedyną prawdą; profil/preset działa tylko przy CREATE i nie jest potem odtwarzany.
- Jawne `--source` jest autorytatywne; nieprawidłowe oznacza odmowę całości, bez częściowego sukcesu i bez cofania się do odkrywania.
- Rekursja to pole HOW configu `recursive = no|flat|atomic`, nie topologia relacji; ukryte `-r/-R` we flagach odmawia.
