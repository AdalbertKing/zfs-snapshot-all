# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8, W9). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-15, kandydat `main` = `4c5c134e`.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.22 (wydana 2026-11-14), zfsbackup `fd6cf3c` = release of `8bde60a4` | `git ls-remote` zfsbackup |
| kandydat, niewydany | 1.0.23: U190 (PR #1240), ponowienie celu pvesr i drugi wiersz błędu ZFS (PR #1242, REV-20261115-198 PR #1244, poprawki z `/code-review` PR #1248) | `CHANGELOG.md` `[1.0.23]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.3) | **READY FOR REVIEW** -- B01 CLOSED; wydanie tylko na „publikuj” właściciela | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-15 | źródło |
|---|---|---|
| REV-20261115-198 (ponowienie pvesr, interwał czekania) | CLOSED (PR #1246) na `a3ffef94` | `remote-suite.sh derive origin/main` |
| REV-20261115-B01 (paczka 1.0.23, `8bde60a4..4c5c134e`: U190, pvesr, poprawki z `/code-review`) | CLOSED (PR #1251 werdykt APPROVED, PR #1252 zamknięcie) na `4c5c134e` | `docs/internal/reviews/REV-20261115-B01.md` |

## Hosty

Odczyt 1.0.22: 2026-11-15 20:27–20:28 CET (zegary hostów: pve9b/pve11 19:27 UTC, site-A 20:27 CET), `git log -1` w `/root/scripts/zfs-snapshot-all` (root) i w checkoucie konta `zfsbackup`.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie | tak |
| pve9b (192.168.28.98) | lab | `fd6cf3c6` (root; konta `zfsbackup` brak) | tak |
| pve10 (192.168.28.97) | lab | — | nie: klucz ssh odrzucony |
| pve11 (192.168.28.96) | lab | `fd6cf3c6` (root i konto) | tak |
| site-A pve1 (192.168.28.9) | produkcja | `fd6cf3c` (root i konto) | tak |
| site-A pve2 (192.168.28.8) | produkcja | `fd6cf3c` (root i konto) | tak |
| Site-B pve0 (192.168.11.10) | produkcja | `fd6cf3c` (root); konto nieodczytane | tak, osobny odczyt (niżej) |
| Site-B pve1 (192.168.11.11) | produkcja | `fd6cf3c` (root); konto nieodczytane | tak, osobny odczyt (niżej) |
| trzecia firma | produkcja, osobny projekt | — | nie |

Site-B odczytane osobno: 2026-11-15 20:40:55 CET (zegar hostów), przed publikacją 1.0.23.

## Znane czerwone

Brak. Pełna suita `test/snapsend` 494/0 na `ac79309d` (pve9, 2026-11-15); twins 110/0; CI zielone na PR #1248 (GitHub Actions).

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
- SPROSTOWANIE 2026-11-15: awaria repliki z 2026-11-14 (poprawka pvesr w 1.0.23) była u trzeciej firmy (osobny projekt),
  nie na Site-B (źródło: HANDOFF `2026-11-09-usb-media`, sekcja 6a). Na Site-B `pvesr list` (20:40 CET) pokazuje
  zadania 100-0 i 106-0 z pve1 na pve0 oraz 101-0 z Enabled=No; żadnego dla VM 102/105. Odpowiedzi
  REV-20261115-198 i REV-20261115-B01 oraz pliki recenzenta tych REV (zamknięte) nazywają Site-B; zostają bez
  zmian, ten wpis je prostuje (E134).
- Brakujące dowody kandydata 1.0.23: ponowienie pvesr sprawdzone na prawdziwym ZFS z atrapą `zfs` (kasuje zaplanowaną migawkę),
  nie z prawdziwym odbiorem `pvesr`; linia F6 (U190) nie przejdziona w GUI na żywo w tej rundzie.
- Porządek na GitHubie przed kolejną firmą (właściciel, 2026-11-13): w historii zfsbackup nazwy
  klientów są w 8 z 57 commitów (HEAD czysty); repo dev publiczne. Propozycja czeka na decyzję.
