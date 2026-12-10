# Odzysk z repliki (nośnik wymienny)

Wersja angielska: [RESTORE-FROM-REPLICA.md](../en/RESTORE-FROM-REPLICA.md).

Wszystkie komendy jako **root na kolektorze**. Przykłady: pula nośnika `repl`.

Replika to lustro drzewa kopii: `repl/replica/<ścieżka kopii na kolektorze>`.
Żadna relacja na nią nie wskazuje — dysk leży w szufladzie i nie ma go w niczyich
rekordach. Dlatego adresuje się ją przez `--from-copy`, który nie potrzebuje
rekordu relacji.

## 1. Popatrz, zanim dotkniesz

```
zfs-media-gate.sh status repl weekly
```

`repl` to nazwa puli, `weekly` etykieta zadania — oba z sekcji `[replica:weekly]`
w configu. Odpowie, czy nośnik jest i czy wolno go wypiąć.

## 2. Podłącz

```
zfs-backup.sh media-attach weekly --yes
```

W GUI: **F6 Replika**, zaznacz replikę, **F9** (Podłącz/odłącz). Okno „Przywróć z dysku” (F4, F9)
samo proponuje podłączenie, gdy nośnik repliki jest w gnieździe, a jego pula nie jest zaimportowana,
i pyta na końcu, czy go odłączyć.

`media-attach` importuje pulę nośnika (tylko dysk tej repliki, gdy jej dyski są wpisane po GUID) i ładuje klucz
zaszyfrowanego nośnika z pliku na tym hoście. Od tej chwili **trzyma go operator**: zaplanowana kopia
tej repliki pomija bieg (nic nie kopiuje, nic nie eksportuje), F6 pokazuje „trzyma operator”, a monitor
wieku alarmuje jak przy każdym nośniku, który przestał dostawać kopie. Gdy kopia akurat trwa,
`media-attach` odmawia -- poczekaj albo przerwij ją (`stop-replica`).

## 3. Zobacz, co na nim leży

```
zfs list -H -o name -r repl/replica | head -30
```

## 3a. Klucz nośnika zaszyfrowanego

`media-attach` ładuje klucz z pliku nośnika na tym hoście (ten, który zapisał `prepare-media`); gdy
pliku nie ma, odmawia. Wtedy pulę importuje się ręcznie (`zpool import <pula>`), a `restore --from-copy`
ładuje klucz sam, po pytaniu o zgodę (gdy nie ma `--yes`), a przed czymkolwiek innym: najpierw z pliku klucza nośnika na tym hoście (ten, który
zapisał `prepare-media`), potem z `--key-file=ŚCIEŻKA`, a gdy nie ma żadnego -- pyta o klucz
(wpisywany bez wyświetlania) albo o ścieżkę pliku. Klucz załadowany przez odzysk jest na końcu
zdejmowany.

## 4a. Odzysk NA DATASET KOPII — ten dla dużych danych

```
zfs-backup.sh restore \
    --from-copy repl/replica/hdd/backups/<host>/<ścieżka> \
    --onto      hdd/backups/<host>/<ścieżka> \
    --overwrite --config=/etc/zfs-snapshot-all/jobs.<host>.<konto>.conf
```

Cel **musi istnieć**. Schodzi delta albo samo cofnięcie — komunikat
`ROLLBACK ONLY, no transfer` (w linii Strategy planu) znaczy: kopia miała już najnowszy punkt repliki, więc
zeszły tylko snapshoty nowsze, **zero bajtów na łączu**.

To jest powód, dla którego ten tryb istnieje. Lądowanie na wolne miejsce (4b) przy
10 TB potrzebuje drugie tyle miejsca i przenosi każdy bajt, podczas gdy dataset
kopii już stoi i dzieli historię z repliką.

**Bez `--yes`** pokazuje zbiór strat i pyta. Odpowiedz `n`, żeby tylko zobaczyć.
`--check` jest przygotowaniem biegu `restore RELACJA`; z `--from-copy` jest odmawiane, a podglądem jest
bieg bez `--yes` z odpowiedzią `n`.

Z `--overwrite` odzysk dla każdego celu sprawdza, zanim zapyta, czy nie niszczy tego, co żyje: dataset zamontowany
jako `/` nie jest cofany na miejscu, tylko odbierany jako nowe środowisko startowe obok; dysk gościa, który działa na
tym hoście (albo jest celem repliki pvesr), jest odmawiany, dopóki go nie zatrzymasz.

## 4b. Odzysk OBOK, gdy chcesz najpierw obejrzeć

```
zfs-backup.sh restore \
    --from-copy repl/replica/hdd/backups/<host>/<ścieżka> \
    --onto      hdd/podglad
```

Cel **musi być wolny**; ta forma nigdy nie nadpisuje. Dzieci jadą razem, każde na
swojej pozycji względnej.

Domyślnie ląduje **sam punkt** (jeden snapshot). `--with-history` przenosi wszystkie
snapshoty kopii do tego punktu (najstarszy w całości, potem przyrost) -- odtworzona kopia
kolektora ma wtedy historię i retencja nie zaczyna się od zera.

## 4c. To samo z GUI

Po podłączeniu (sekcja 2): **F4 Kopie**, wiersz „.. [przegląd]” na górze listy (pula spoza relacji i replik, np. dysk podłączony do tego hosta). Enter przegląda
go (migawka zamontowana tylko do odczytu, mc), F9 przywraca w tych samych oknach co kopię relacji (dataset, cel,
migawka, plan, Uruchom). Dopóki pula nie jest zaimportowana, wiersz mówi, żeby ją najpierw zaimportować.

## 5. Odłącz

```
zfs-backup.sh media-detach weekly --yes
```

W GUI: **F6 Replika**, **F9**. Eksportuje **tylko jeśli `media-attach` importował** — pula podniesiona
ręcznie nie zostanie zabrana spod operatora -- i kończy trzymanie: następna zaplanowana kopia idzie
normalnie. Gdy eksport się nie uda (powłoka w katalogu montowania, otwarte okno przeglądu), trzymanie
zostaje i kopie dalej czekają; zamknij to, co używa puli, i powtórz. Pula zaimportowana ręcznie przed `media-attach` też zostaje i trzymanie z nią: wyeksportuj ją sam (`zpool export <pula>`) i uruchom `media-detach` jeszcze raz.

## Co warto wiedzieć

**Ile trwa odczyt.** Pomiar 2026-11-30: dysk USB 2,5" 1,8 TB, jeden zaszyfrowany zvol czytany surowo
do `/dev/null` przez 10 minut: średnio 92 MB/s, czyli ok. 2,4 h na 800 GB. To sam odczyt; zapisu na
cel nie mierzono, może być wolniejszy.

**Config trzeba nazwać**, gdy host ma więcej niż jeden. Każdy należy do innego
konta i niesie inne relacje; wybór za operatora mógłby wycelować odzysk według
cudzych rekordów.

**Kilka datasetów naraz** przecinkiem, pary pozycyjne:
`--from-copy a,b --onto x,y`. Listy muszą mieć równą długość. Błąd jednej pary nie kończy biegu: próbowana jest każda,
a wynik każdej (OK / FAILED) jest wypisany na końcu.

**Pauza dzieje się sama.** Źródło relacji nie ma, ale **cel ma** — kopia
kolektora jest zapisywana przez pull. Bieg rozpoznaje relację właściciela celu i
stawia jej harmonogram na czas odzysku (`paused 'src9'` … `resumed 'src9'`).
Niczego nie trzeba zatrzymywać ręcznie.

**Czas.** Każdy dataset dokłada swój stały narzut, więc dużo małych trwa długo: na labie 10 datasetów
i 20 MB zajęło 67 s, a jeden zaszyfrowany 70 MB około 4 s. Szybkość dużego datasetu zależy od dysku;
na USB nie jest zmierzona.

**Kontener bez własnej migawki** (np. `…/replica`) nie ma czego odtworzyć: ekran odzysku podaje
datasety pod nim, które mają migawki. Otwórz go strzałką → i zaznacz je.

**Ścieżka klucza, której nie ma na tym hoście**, jest zgłaszana od razu i niczego się nie próbuje
(poza nośnikiem z hasłem, gdzie tekst z ukośnikiem może być hasłem).
Przy nośniku z kluczem hex nie jest też próbowana odpowiedź, która nie jest plikiem ani 64 cyframi hex.

**Odtworzone datasety nie są montowane** — `recv -u`, celowo. Żeby zajrzeć:
`zfs set mountpoint=… && zfs mount`.

## Gdy dysk zostanie wyrwany W TRAKCIE biegu

`prepare-media` zakłada pulę nośnika z `failmode=continue`. Poniżej zachowanie ZFS
obserwowane w testach, przy utracie dysku w trakcie zapisu (`wait` to domyślne
ustawienie ZFS, dla puli założonej inaczej niż przez `prepare-media`):

| | zapis **już w locie** | **nowy** zapis po utracie dysku |
|---|---|---|
| `continue` (pula z `prepare-media`) | stoi w `D`, przeżywa `kill -9` | natychmiast `Input/output error` |
| `wait` (domyślne ZFS-a) | stoi w `D`, przeżywa `kill -9` | też stoi w `D` |

**Żadne z nich nie zabija hosta.** W testach `zpool status` odpowiadał, a
pozostałe pule były `ONLINE`. Hosta zabija `panic` — wartość, której tu nie
używamy.

**Odblokowanie, i to jest właściwa dźwignia:**

```
zpool clear <pula>
```

Samo podpięcie dysku z powrotem **nie wystarcza** — pula zostaje `SUSPENDED`, a
proces dalej stoi. Dopiero `zpool clear` ją zwalnia i wtedy zaległy sygnał
wreszcie dochodzi. Działa tak samo przy obu ustawieniach `failmode`.

**`failmode` nośnika to `continue`, ustawiane przez `prepare-media`.** Zmiana na
`wait` daje niewiele — procesu złapanego w połowie zapisu i tak nie ratuje, a
hosta żadne z ustawień nie zagraża. Osłoną jest to, co brama już robi: pula jest
zaimportowana **wyłącznie w oknie biegu**, a `status` mówi, kiedy wolno wypiąć.
Narażenie istnieje tylko w trakcie biegu, nie między nimi.
