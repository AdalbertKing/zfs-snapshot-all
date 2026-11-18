# Symulacja -- wiersz `.. [przegląd]` w F4 Kopie (2026-11-18)

Właściciel: „znikający przycisk "other disk" na końcu listy mi się nie podoba -- zawsze na
samej górze, nie podlega przewijaniu, nazwa `.. [browse]` / `.. [przegląd]`”; „pełny
wariant, nazwa `.. [przegląd]`, ale wpierw pokaż na atrapie co i gdzie sprawdzić dla
wszystkich okien”. **Nic nie jest zakodowane** -- to podgląd do decyzji.

## 1. Gdzie ten wiersz dziś jest (main 03450def, sprawdzone w kodzie)

| # | okno | miejsce w kodzie | dziś | po zmianie |
|---|---|---|---|---|
| A | F4 Kopie, układ płaski | `kopie_items` (wiersz `any` na KOŃCU), `render_kopie_tab` | `inny dysk │ │ pula spoza relacji i replik -- Enter wybiera` | pierwszy, przypięty: `.. [przegląd]` |
| B | F4 Kopie, F8 „po relacjach” | to samo, `grouped=True` | `inny dysk -- pula spoza relacji i replik` | pierwszy, przypięty: `.. [przegląd]  pula spoza relacji i replik` |
| C | F4, prawy panel szczegółów (kursor na wierszu) | `render_kopie_tab`, `det_title` | tytuł `inny dysk`, „Inny dysk: najpierw zaimportuj pulę…” | tytuł `.. [przegląd]`, treść bez zmian |
| D | F4, dolny panel (migawki) | `render_kopie` | opis puli spoza relacji, „Enter … F9 -- odzysk” | bez zmian |
| E | wspólny wzór okna `render_tabbed` (F2, F3, F4, F5, F6) | `render_tabbed` | brak przypiętych wierszy | nowy parametr „przypięty pierwszy wiersz”; **używa go tylko F4** -- F2, F3, F5, F6 bez zmian |
| F | `odzysk_rows` „z innego dysku” | `zfs-tui.py:4863` | `render_odzysk` nie ma wywołania (martwy kod); `kopie_groups` bierze z niego tylko relacje | napis ujednolicony na `.. [przegląd]` (bez zmiany zachowania) |

EN: `.. [browse]` (ten sam układ).

## 2. Jak wygląda -- F4 płaski, kursor na górze

Dziś (koniec listy, widać go dopiero po przewinięciu na sam dół):

```
╔═ Kopie na pve10 ═════════════════════════════════════════════════════════════╗
║ Relacja         Kopia                                         Migawek  Najn. ║
║ ──────────────────────────────────────────────────────────────────────────── ║
║ lokalna-hdd…    hdd/backups/hdd/lab                                26  16:12 ║
║ lokalna-hdd…    hdd/backups/hdd/lab/ct-201                         26  16:12 ║
║ ...                                                                          ║
║ ... jeszcze 23                                                               ║
╚═ Enter/Tab do migawek ═══════════════════════════════════════════════════════╝
```

Po zmianie:

```
╔═ Kopie na pve10 ═════════════════════════════════════════════════════════════╗
║ Relacja         Kopia                                         Migawek  Najn. ║
║ ──────────────────────────────────────────────────────────────────────────── ║
║ .. [przegląd]   pula spoza relacji i replik -- Enter wybiera                 ║  <- przypięty
║ lokalna-hdd…    hdd/backups/hdd/lab                                26  16:12 ║  <- kursor tu po wejściu w F4
║ lokalna-hdd…    hdd/backups/hdd/lab/ct-201                         26  16:12 ║
║ ...                                                                          ║
║ ... jeszcze 24                                                               ║
╚═ Enter/Tab do migawek ═══════════════════════════════════════════════════════╝
```

## 3. Po przewinięciu (End) -- wiersz zostaje

```
╔═ Kopie na pve10 ═════════════════════════════════════════════════════════════╗
║ Relacja         Kopia                                         Migawek  Najn. ║
║ ──────────────────────────────────────────────────────────────────────────── ║
║ .. [przegląd]   pula spoza relacji i replik -- Enter wybiera                 ║  <- nadal widoczny
║ sejf-a          replab/replica/hdd/backups/pve9b/hdd/ct            12  16:03 ║
║ sejf-a          replab/replica/hdd/backups/pve9b/hdd/ct/subvol-…   12  16:03 ║
║ sejf-a          replab/replica/hdd/backups/v-pokaz  (zvol)          3  16:33 ║  <- kursor (End = ostatnia KOPIA)
╚═ Enter/Tab do migawek ═══════════════════════════════════════════════════════╝
```

## 4. F8 „po relacjach”

```
╔═ Kopie na pve10, po relacjach ═══════════════════════════════════════════════╗
║ Kopia                                                         Migawek  Najn. ║
║ ──────────────────────────────────────────────────────────────────────────── ║
║ .. [przegląd]  pula spoza relacji i replik                                   ║  <- przypięty
║ ▸ lokalna-hdd-lab  kopia lokalna  lokalnie                                   ║
║   ├ hdd/backups/hdd/lab                                            26  16:12 ║
║ ...                                                                          ║
╚══════════════════════════════════════════════════════════════════════════════╝
```

## 5. Ruch kursora (decyzje do akceptacji)

| klawisz | gdzie kursor | uwaga |
|---|---|---|
| wejście w F4 | pierwsza KOPIA, nie `..` | jak w mc: `..` jest na górze, ale nie łapie Entera przez przypadek. Kontekst z F2/F3 (U82) ustawia kursor jak dziś. |
| ↑ na pierwszej kopii | `..` | lista przewija się na samą górę |
| Home | `..` | |
| End | ostatnia kopia | |
| Enter / F7 na `..` | `browse --any` (drzewo -> migawki -> partycja) | bez zmian |
| F9 na `..` | odzysk z puli spoza relacji | bez zmian |
| Tab na `..` | nic (brak migawek) | bez zmian |

## 6. Co i gdzie sprawdzić (lista kontrolna -- tak samo przejdę ją na pve10 przed scaleniem)

| # | gdzie | co | oczekiwane |
|---|---|---|---|
| 1 | F4, 150 kolumn | góra listy | `.. [przegląd]` pierwszy, kursor na pierwszej kopii |
| 2 | F4, End, PgDn | przewijanie | `..` zostaje w 1. wierszu listy; „... jeszcze N” liczy tylko kopie |
| 3 | F4, ↑ z pierwszej kopii, Home | kursor | staje na `..`; prawy panel: tytuł `.. [przegląd]` |
| 4 | F4 na `..`: Enter, F7, F9 | akcje | drzewo `--any` / odzysk z puli -- jak dotąd; Esc wraca do F4 |
| 5 | F4, F8 | układ po relacjach | `..` przypięty nad pierwszą grupą |
| 6 | F4 przy 100 i 80 kolumnach (panel pod listą) | wąski ekran | `..` widoczny, napis przycięty, nie zawinięty |
| 7 | F4, mało kopii (bez przewijania) | krótka lista | `..` na górze, bez pustej linii |
| 8 | F2 -> F4 (kontekst biegu, U82) | kursor | na kopii z biegu, nie na `..` |
| 9 | F2, F3, F5, F6 | wspólny wzór | bez zmian (brak przypiętego wiersza, przewijanie jak dotąd) |
| 10 | GUI po angielsku | napis | `.. [browse]` |
| 11 | ASCII (`ch.ascii`) | znaki | `..` bez zmian, ramki ASCII |

## 7. Poza oknami (ta sama paczka)

- Dokumentacja PL+EN, która dziś mówi „wiersz „z innego dysku”” / "from another disk":
  `docs/pl/JAK-TO-DZIALA.md`, `docs/pl/ODZYSK-Z-REPLIKI.md`, `docs/en/HOW-IT-WORKS.md`,
  `docs/en/RESTORE-FROM-REPLICA.md`, tutorial (PL+EN).
- `tui/lang/en.json` + `en.extra.json`: `.. [przegląd]` -> `.. [browse]`.
- Testy suity `tui`: pozycja wiersza (pierwszy), przypięcie przy przewinięciu, kursor
  startowy, F2/F3/F5/F6 bez przypięcia; kontrola negatywna na main.
- CHANGELOG [Unreleased].
