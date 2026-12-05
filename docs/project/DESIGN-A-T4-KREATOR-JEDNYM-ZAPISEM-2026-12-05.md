# A-T4: kreator nowej relacji jednym zapisem -- opis przed kodem

Audyt 2026-12-04 (Fable), pozycja A-T4: „To zmiana projektu, nie łatka […] Przed kodem: opis dla
właściciela, co widzi operator po awarii drugiego kroku dziś i co ma widzieć.” „Drugi krok” to tu
każdy krok po założeniu (2-5 niżej). Ten plik jest tym opisem. Kodu jeszcze nie ma.

## Dziś (z kodu, `tui/new-relation.sh`, 701420c3)

Po „Uruchom” kreator wykonuje do pięciu osobnych poleceń, każde tylko wtedy, gdy poprzednie dało 0:

1. założenie relacji z szablonem bazowym (`build_argv install`). Relacja jest od razu aktywna, a przy
   relacji z kopią pierwsza kopia rusza zaraz po aktywacji (`activate_first_copies`, audyt D1);
2. `set-datasets` -- gdy w drzewie są wyjątki `[-]`;
3. `set-tiers` -- tabela „Ręcznie” (szczeble i liczby inne niż w szablonie);
4. `set-tiers` -- retencja źródła;
5. krótka retencja (fastprune).

Gdy krok 2-5 się nie uda, operator widzi:

- okno „Nowa relacja: BŁĄD” z dziennikiem i zdaniem „Relacja 'X' założona do połowy (stan: active)”;
- menu „stan pośredni”: **Wycofaj** (`delete-relation`, tu i na źródle) albo **Ponów** (ta sama
  komenda od początku: założenie, potem kroki 2-5).

Co jest wtedy na hostach (z kodu, na żywo niesprawdzone):

- relacja działa na **tabeli szablonu bazowego**, nie na tej z okna;
- rekord nazywa szablon bazowy (dopiero udany krok 3 zrobiłby z niej relację „bez szablonu”);
- pierwsza kopia mogła już ruszyć na tabeli bazowej. Wyjątki z drzewa pierwsza kopia szanuje
  (komentarz przy kroku 2 w `new-relation.sh`), ale w configu relacji ich nie ma, dopóki krok 2 nie
  przejdzie. Wyjątek: migawki zdalne dostają pozycje drzewa już w `--source` przy kroku 1.

## Ma być

Jedno polecenie zapisuje wszystko naraz: zakres z wyjątkami, tabelę, retencję źródła i krótką
retencję, w jednej podmianie configu i crona, **przed** aktywacją i przed pierwszą kopią. Silnik ma
to już dla zmiany relacji: `edit-relation` przyjmuje słowa `set-tiers` w tej samej podmianie (X27).
To samo dla tworzenia:

- polecenie zakładania przyjmuje słowa `--tier=... --keep=...` (oraz zakres z wyjątkami);
- plan („Plan” w kreatorze) pokazuje tabelę po zmianie, jak dziś `edit-relation`;
- rekord: relacja z tabelą zmienioną w oknie jest „bez szablonu” (reguła A-B62, A-T1);
- awaria = nic nie założone. Okno mówi „Relacja 'X' nie została założona”, odpowiedzi zostają i
  wraca się do podsumowania, jak dziś przy awarii samego kroku 1. Stanu pośredniego z tabelą bazową
  nie ma.

Czego to nie rusza: parowania i kont na źródle (krok 1 dziś też je robi), terminu pierwszej kopii
(decyzja właściciela z 01.11, `DESIGN-EDYCJA-RELACJI-PIERWSZE-MIGAWKI-2026-11-01.md`: „czeka na
termin”, audyt nazywa tę pozycję D1; wykonana w PR #1511).

## Decyzja właściciela (2026-12-05)

1. A-T4 (kreator jednym zapisem) idzie do **1.1**, nie do 1.0.
2. Pytanie „razem z D1” odpada: D1 (pierwsza kopia na swój termin) jest już w 1.0, PR #1511
   (REV-20261204-B75).
3. Do 1.0 tylko jedno, zrobione w REV-20261204-B77: okno „założona do połowy” (`tui/new-relation.sh`,
   stan pośredni) mówi, gdy kreator miał po utworzeniu nałożyć tabelę z okna („Ręcznie”, retencja
   źródła, krótka retencja): „Relacja działa teraz na liczbach szablonu bazowego, nie na tabeli z
   tego okna. Wybierz Wycofaj albo Ponów.” Test: `test/tui/run.sh`, przypadek „new-relation A-T4”.

Na 1.1: Przed kodem: na labie (pve10 -> pve9b) wywołać awarię kroku 3 dzisiejszego kreatora i sprawdzić
punkt „Co jest wtedy na hostach” przebiegiem, nie z kodu.
