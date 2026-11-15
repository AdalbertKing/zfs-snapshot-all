# STAN — bieżący stan projektu

Zastępuje `docs/PROJECT_STATUS.md` (zamrożony 2026-11-13). Najwyżej 150 linii.
Odświeżany raz na wydanie (`docs/project/WORKFLOW.md` W8). Każda pozycja ma źródło;
pozycja bez dzisiejszego sprawdzenia jest tak oznaczona.

Stan na: 2026-11-15, kandydat `main` = `4c5c134e`.

## Wydanie

| co | wartość | źródło |
|---|---|---|
| ostatnia wersja (wydana) | 1.0.22 (wydana 2026-11-14), zfsbackup `fd6cf3c` = release of `8bde60a4` | `git ls-remote` zfsbackup |
| kandydat, niewydany | 1.0.23: U190 (PR #1240), ponowienie celu pvesr i drugi wiersz błędu ZFS (PR #1242, REV-20261115-198 PR #1244, poprawki z `/code-review` PR #1248) | `CHANGELOG.md` `[1.0.23]` |
| co blokuje `publish.sh --push` | REV w stanie OPEN lub IMPLEMENTED; plik wysyłany na hosty bez złożonego zakresu recenzji | `release/review-gate.sh`, `release/coverage-gate.sh` |
| gotowość kandydata (W12.3) | **READY FOR REVIEW** -- czeka na werdykt REV-20261115-B01; bez niego `coverage-gate` odmawia | ten PR |

## Recenzje

Kto ma ruch: job CI `ledger` w najnowszym biegu na `main`.

| REV | stan 2026-11-15 | źródło |
|---|---|---|
| REV-20261115-198 (ponowienie pvesr, interwał czekania) | CLOSED (PR #1246) na `a3ffef94` | `remote-suite.sh derive origin/main` |
| REV-20261115-B01 (paczka 1.0.23, `8bde60a4..4c5c134e`: U190, pvesr, poprawki z `/code-review`) | złożona (V3.14), czeka na recenzenta; bez niej `coverage-gate` odmawia (próba na sucho 2026-11-15: 6 plików) | `responses/REV-20261115-B01.md` |

## Hosty

Odczyt 1.0.22: 2026-11-15 ~20:40, `git log -1` w `/root/scripts/zfs-snapshot-all` (root) i w checkoucie konta `zfsbackup`; na labie ścieżki konta nie znalazłem.

| host | rola | wersja | sprawdzone |
|---|---|---|---|
| pve9 (192.168.28.99) | lab, host suit | checkout deweloperski, nie wydanie | tak |
| pve9b (192.168.28.98) | lab | `fd6cf3c6` (root; konta `zfsbackup` brak) | tak |
| pve10 (192.168.28.97) | lab | — | nie: klucz ssh odrzucony |
| pve11 (192.168.28.96) | lab | `fd6cf3c6` (root); konto nieodczytane | tak (root) |
| site-A pve1 (192.168.28.9) | produkcja | `fd6cf3c` (root i konto) | tak |
| site-A pve2 (192.168.28.8) | produkcja | `fd6cf3c` (root i konto) | tak |
| Site-B pve0 (192.168.11.10) | produkcja | — | nie: ssh timeout 2026-11-15 |
| Site-B pve1 (192.168.11.11) | produkcja | — | nie: ssh timeout 2026-11-15 |
| trzecia firma | produkcja, osobny projekt | — | nie |

## Znane czerwone

Brak. Pełna suita `test/snapsend` 494/0 na `ac79309d` (pve9, 2026-11-15); twins 110/0; CI zielone na PR #1248 (GitHub Actions).

## Otwarte

- Backlog: `docs/project/FINISZ-BACKLOG.md`.
- Site-B nieosiągalne z tego stanowiska od 2026-11-15 (ssh timeout): nie wiadomo, czy pve0/pve1 są na 1.0.22,
  ani jaki jest harmonogram `pvesr` na pve1 (HANDOFF 6a.4).
- Brakujące dowody kandydata 1.0.23: ponowienie pvesr sprawdzone na prawdziwym ZFS z atrapą `zfs` (kasuje zaplanowaną migawkę),
  nie z prawdziwym odbiorem `pvesr`; linia F6 (U190) nie przejdziona w GUI na żywo w tej rundzie.
- Porządek na GitHubie przed kolejną firmą (właściciel, 2026-11-13): w historii zfsbackup nazwy
  klientów są w 8 z 57 commitów (HEAD czysty); repo dev publiczne. Propozycja czeka na decyzję.
