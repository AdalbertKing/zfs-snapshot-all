# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-16, `main` = `6265608c`; kandydat 1.0.24 = `main` po scaleniu tego PR-a (SHA w raporcie gotowości PR-a).

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.23 (wydana 2026-11-15), zfsbackup `c39baa08` = release of `4187e4c4` | `git ls-remote` zfsbackup, 2026-11-16 |
| kandydat, niewydany | 1.0.24: przejęcie ponownie opublikowanej historii wydań przez aktualizację i `deploy.sh` (PR #1258, #1259), U140 (PR #1254); poza wydaniem: selektor suit nie przepuszcza błędu gita (PR #1264) | `CHANGELOG.md` `[1.0.24]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.3) | **READY FOR REVIEW** -- wszystkie REV CLOSED; wydanie tylko na „publikuj” właściciela | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-16 | źródło |
|---|---|---|
| REV-20261115-B02 (U140, PR #1254) | CLOSED na `d2bca555` | `remote-suite.sh derive origin/main` |
| REV-20261116-B01 (przygotowanie porządku GitHub, `d2bca555..cdc3a872`: PR #1258, #1259) | CLOSED na `cdc3a872` | `remote-suite.sh derive origin/main` |
| REV-20261116-199 (selektor suit: błąd gita to nie pusty wybór, PR #1264) | CLOSED (PR #1266 werdykt APPROVED, PR #1267 zamknięcie) na `59c3a5dd` | `remote-suite.sh derive origin/main` |

## Hosty

Odczyt 1.0.23: 2026-11-16 09:31 CET (zegary hostów: pve9b/pve11 08:31 UTC, site-A 09:31 CET), `git log -1` w `/root/scripts/zfs-snapshot-all` (root) i w checkoucie konta `zfsbackup` (na pve11 jako konto).

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie; klon dev po ssh kluczem tylko do odczytu (2026-11-16) | tak |
| pve9b (192.168.28.98) | lab | `c39baa08` (root; konta `zfsbackup` brak) | tak |
| pve10 (192.168.28.97) | lab | — | nie: klucz ssh odrzucony |
| pve11 (192.168.28.96) | lab | `c39baa08` (root i konto) | tak |
| site-A pve1 (192.168.28.9) | produkcja | `c39baa0` (root i konto) | tak |
| site-A pve2 (192.168.28.8) | produkcja | `c39baa0` (root i konto) | tak |
| Site-B pve0 (192.168.11.10) | produkcja | — | nie: brak połączenia (ssh timeout, ping 100% strat, przy odczycie 2026-11-16 09:31 CET); ostatni odczyt 1.0.22 `fd6cf3c` 2026-11-15 |
| Site-B pve1 (192.168.11.11) | produkcja | — | nie: brak połączenia, jak wyżej |
| trzecia firma | produkcja, osobny projekt | — | nie |

Żaden odczytany host nie ma blokady aktualizacji (`update-hold`).

## Znane czerwone

Brak. CI 55/55 na PR #1264 i #1265 (GitHub Actions). Bateria pve9 (`test/remote-battery.sh`): 53 suity PASS na `5c832a08` (2026-11-15), `remote` ręcznie; `selfupdate` 83/0 na `6feb219a`; `impact` 37/0 na `ce48c0c8`.

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
- SPROSTOWANIE 2026-11-15: awaria repliki z 2026-11-14 (poprawka pvesr w 1.0.23) była u trzeciej firmy (osobny projekt),
  nie na Site-B (źródło: HANDOFF `2026-11-09-usb-media`, sekcja 6a). Na Site-B `pvesr list` (20:40 CET) pokazuje
  zadania 100-0 i 106-0 z pve1 na pve0 oraz 101-0 z Enabled=No; żadnego dla VM 102/105. Odpowiedzi
  REV-20261115-198 i REV-20261115-B01 oraz pliki recenzenta tych REV (zamknięte) nazywają Site-B; zostają bez
  zmian, ten wpis je prostuje (E134).
- Brakujące dowody kandydata 1.0.24: przejęcie nowej historii wydań sprawdzone w suicie `selfupdate`
  (repozytoria jednorazowe), nie na żywym hoście -- pierwsze prawdziwe przejęcie nastąpi przy przełączeniu
  repo wydań; linia U140 sprawdzona w `test/tui`, nie przejdziona w GUI na żywo w tej rundzie.
- Porządek na GitHubie (właściciel, 2026-11-15 „Ruszaj”): repo dev -> prywatne; zfsbackup -> archiwum prywatne;
  nowe publiczne zfsbackup jednym commitem z drzewem bieżącego wydania. Kolejność: wydanie 1.0.24 (hosty muszą mieć
  kod przejęcia przed przełączeniem), blokada aktualizacji produkcji, zmiany na GitHubie, lab, produkcja -- każdy
  krok na zgodę właściciela. Zrobione: klucz tylko do odczytu na pve9 (2026-11-16).
