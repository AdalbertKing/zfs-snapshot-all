#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""tree.py -- DRZEWO WYBORU DATASETOW w curses: kratki jak w Eksploratorze / programach do backupu.

Wyjatek od zasady "formularze w whiptail" (wlasciciel, decyzja X12, 2026-10-12): zamiast
niezgrabnego "koszyka" (lista + Dodaj miejsce / Wyjatki / Usun) -- jedno drzewo z kratkami.
Dane dla wolajacego zostaja te same: KORZENIE (zaznaczone "miejsce" = ten dataset i wszystko
pod nim, co istnieje albo POWSTANIE) i WYJATKI przy korzeniu (datasety pod nim pomijane
razem ze wszystkim, co pod nimi).

    tree.py --spec SPEC.json --out OUT.json [--keys k1,k2,... ] [--width W] [--height H]

SPEC: {"title", "host",
       "datasets": [{"name","used":bajty|tekst|brak,"type":"filesystem"|"volume"}],  -- jak list-datasets --json
       "roots": [nazwy], "excl": {korzen: [nazwy]},        -- wybor poczatkowy
       "hide": [nazwy],      -- ukryte razem z tym, co pod nimi (cel kopii); nigdy nie widac, nie da sie zaznaczyc
       "no_exc": bool,       -- true = bez wyjatkow, tylko cale miejsca
       "show_mode": bool, "recursion": "flat"|"atomic",
       "legend": tekst       -- opcjonalnie: pierwsza linia (domyslnie legenda kopiowania)
       "single": bool        -- U68: wybor JEDNEJ pozycji (bez kratek); Enter wybiera, roots=[wybrany]
       "selectable": [nazwy] -- przy single: tylko te da sie wybrac (np. majace migawki); reszta
                                to galezie do rozwijania (brak klucza = kazda)
       "flat": {"heads": [NAME, ...]} -- U121: lista zamiast drzewa (migawki); pozycja z "datasets"
                                ma "cells" (komorki kolumn po NAME); zawsze z single
       "snap_tab": bool      -- U121: szerokie okno ma na dole migawki datasetu pod kursorem
                                (`zfs list` na TYM hoscie, gdy kursor sie zatrzyma)}
OUT:  {"action":"next"|"back", "roots":[w kolejnosci drzewa], "excl":{korzen:[posortowane wg drzewa]},
       "recursion":"flat"|"atomic"}      -- przy "back" roots/excl/recursion takie jak na starcie

MODEL: stanem sa korzenie + wyjatki; obraz jest z nich wyliczany. Dataset jest zaznaczony, gdy
lezy w korzeniu (lub jest nim) i nie lezy w wyjatku tego korzenia. Kratka [x] = zaznaczony i nic
widocznego pod nim nie jest odznaczone, [ ] = odwrotnie, [-] = zaznaczony czesciowo albo ZAMKNIETY,
[.] = sam NIE zaznaczony, ale cos pod nim tak (B33).
ZAMKNIETY (wlasciciel 2026-10-26, "wszystkie obecne dzieci, bez przyszlych"): zaznaczony dataset z
dziecmi, ktorego przyszle dzieci nie wejda -- pozycja DS:no z obecnymi dziecmi (spec/wynik "closed").
Spacja:
  * zaznaczony z dziecmi, nie zamkniety -> ZAMKNIETY (odmowa przy no_exc/no_close i trybie atomowym:
    wtedy jak nizej);
  * zaznaczony korzen -> korzen znika (z wyjatkami);
  * zaznaczony pod korzeniem r -> staje sie wyjatkiem r (odmowa przy no_exc i przy trybie atomowym);
  * odznaczony przez wyjatek e -> gdy to e, wyjatek znika (korzenie wewnatrz e wchodza w r);
    inaczej n staje sie wlasnym korzeniem, e zostaje pominiety (B33, #238);
  * odznaczony poza korzeniami (tez [.]) -> staje sie korzeniem, korzenie pod nim znikaja.
Cel kopii z "hide" lezacy pod nowym zasiegiem jest pomijany sam (wyjatek niewidoczny); gdy to
niemozliwe (no_exc, tryb atomowy) -- odmowa. Klawisz S (tylko show_mode): flat <-> atomic.

--keys: bez terminala -- nazwy klawiszy (up, down, left, right, pgup, pgdn, home, end, space,
enter, esc, plus, minus, goto:NAZWA -- kursor na dataset z rozwinietymi przodkami, tylko dla
testow -- albo jeden znak), potem wydruk ekranu i linie "MSG: ..." (kazdy
komunikat pokazany w trakcie); tak to sprawdzaja testy. Wydruk robi ta sama funkcja, co rysuje
curses (render), wiec test widzi dokladnie to, co wlasciciel.
Okno samo nie zapisuje niczego poza OUT -- zapis robi czasownik w kreatorze.
"""
import argparse
import json
import time
import os
import subprocess
import sys


def _load_cat():
    """Katalog jezyka okna: ZFS_TUI_LANG dziedziczony z GUI (wt-lib.sh go eksportuje); pl = pusty."""
    lang = os.environ.get("ZFS_TUI_LANG") or "en"
    if lang == "pl":
        return {}
    try:
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "lang", lang + ".json"),
                  encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


LANG_CAT = _load_cat()


def _(s):
    """Tekst okna w biezacym jezyku; bez wpisu w katalogu -- polski."""
    return LANG_CAT.get(s, s)


def under(n, r):
    """n to r albo lezy pod r."""
    return n == r or n.startswith(r + "/")


def human(n):
    n = float(n or 0)
    for u in ("B", "K", "M", "G", "T", "P"):
        if n < 1024 or u == "P":
            return ("%d%s" % (n, u)) if u == "B" or n >= 100 else ("%.1f%s" % (n, u))
        n /= 1024.0


def used_text(v):
    if v is None or v == "":
        return ""
    try:
        return human(float(v))
    except (TypeError, ValueError, OverflowError):
        return ""


def wrap(text, width):
    """Zawijanie komunikatu po slowach; najwyzej 3 linie."""
    out, cur = [], u""
    for wd in text.split(u" "):
        if cur and len(cur) + 1 + len(wd) > width:
            out.append(cur)
            cur = wd
        else:
            cur = (cur + u" " + wd) if cur else wd
    out.append(cur)
    return out[:3]


def wrap_legend(text, width):
    """#249 (test marudnego admina 19.12): legenda „[x] ...   [-] tylko obecne albo część ...”
    łamana po słowach dzieliła opis znaku („[-] tylko” / „obecne albo część”). Pozycje legendy
    (rozdzielone 2+ spacjami) idą do linii w całości; dłuższa niż linia -- po słowach, ciąg
    dalszy wcięty. Najwyżej 5 linii (wrap obcinał do 3 i gubił ostatnie znaki)."""
    items = [i.strip() for i in text.strip().split(u"  ") if i.strip()]
    out, cur = [], u""
    for it in items:
        if cur and len(cur) + 3 + len(it) <= width:
            cur = cur + u"   " + it
            continue
        if cur:
            out.append(cur)
        cur = u""
        if len(it) <= width:
            cur = it
            continue
        line = u""
        for wd in it.split(u" "):
            if line and len(line) + 1 + len(wd) > width:
                out.append(line)
                line = u"    " + wd
            else:
                line = (line + u" " + wd) if line else wd
        cur = line
    if cur:
        out.append(cur)
    return out[:5]


class Tree(object):
    def __init__(self, spec):
        self.spec = spec
        self.single = bool(spec.get("single"))
        # Okno wyboru CELU (kreator, „Dokąd -- przeglądaj”; właściciel 2026-10-29, wariant A):
        # kolumny USED/AVAIL jak `zfs list`, okno wysokości treści, a w dolnej linii prawdziwa
        # ścieżka dla wiersza pod kursorem ("cursor_line" z {cur}). Inne okna bez zmian.
        self.cols = any(isinstance(d, dict) and "avail" in d for d in spec.get("datasets", []))
        # U156 (właściciel 2026-11-04, makieta „Dokąd” w układzie F2): przy szerokim terminalu
        # okno wygląda jak F2 -- tabela z kolumnami, panel faktów o wierszu z prawej, zakładka
        # na dole. Fakty i zakładkę liczy wołający (tree.py nie woła zfs): "facts" =
        # {dataset: [[rodzaj, tekst], ...]} (rodzaj: h nagłówek grupy, g dobrze, w uwaga, "" zwykły),
        # "tab" = {"title", "heads", "rows": {dataset: [[rodzaj, [komórki]], ...]}}. "allow_new":
        # Ins kończy z action "new" i kursorem w roots -- wołający pyta o nazwę nowego datasetu.
        # Na wąskim terminalu (< WIDE kolumn) zostaje dotychczasowe okno.
        self.facts = spec.get("facts") or {}
        self.tab = spec.get("tab") or {}
        self.flat = spec.get("flat") or None
        self.snap_tab = bool(spec.get("snap_tab")) and not self.tab
        if self.snap_tab:
            self.tab = {"title": _(u"Migawki"), "heads": [u"NAME", u"USED", u"REFER", u"CREATION"], "rows": {}}
        self.tab_focus, self.tab_top = False, 0   # Tab: strzalki przewijaja dolna zakladke
        self.allow_new = bool(spec.get("allow_new")) and self.single
        self.spans = []
        self.wide = False
        self.W, self.H = 80, 24
        self.fit = bool(spec.get("fit"))
        self.cursor_line = spec.get("cursor_line") or u""
        sel = spec.get("selectable")
        self.selectable = set(sel) if sel is not None else None
        self.show_mode = bool(spec.get("show_mode")) and not self.single
        self.no_exc = bool(spec.get("no_exc"))
        self.no_close = bool(spec.get("no_close"))
        self.recursion = "atomic" if spec.get("recursion") == "atomic" else "flat"
        hide = list(dict.fromkeys(h for h in (spec.get("hide") or []) if h))
        self.hide = set(hide)
        # tylko najwyzsze wpisy hide (pod ukrytym i tak nic nie ma)
        self.hide_min = [h for h in hide if not any(o != h and under(h, o) for o in hide)]
        self._build(spec.get("datasets") or [])
        # stan na starcie -- wraca przy "back"
        self.init = {"roots": list(spec.get("roots") or []),
                     "excl": dict((r, list(v)) for r, v in (spec.get("excl") or {}).items()),
                     "recursion": self.recursion, "closed": list(spec.get("closed") or [])}
        self.closed = set(self.init["closed"])
        self.roots = sorted(dict.fromkeys(self.init["roots"]), key=self.tkey)
        self.excl = dict((r, list(dict.fromkeys(self.init["excl"].get(r) or []))) for r in self.roots)
        self.expanded = set(n for n in self.order if self.nodes[n]["depth"] == 0)
        # expand_to (U83): galezie nad tymi nazwami otwarte od razu -- przy wyborze jednej
        # kopii nie trzeba rozwijac pieciu pustych poziomow do jedynego datasetu relacji.
        for n in self.roots + [e for r in self.roots for e in self.excl[r]] + list(spec.get("expand_to") or []):
            parts = n.split("/")
            for i in range(1, len(parts)):
                self.expanded.add("/".join(parts[:i]))
        self.msg = ""
        self.shown = []      # --keys: kazdy komunikat pokazany w trakcie (test go widzi)
        self.done = None
        self.top = 0
        self.msg_rows = []
        self.resize(80, 24)
        rows = self.rows()
        first = [r for r in self.roots if r in self.nodes]
        self.cur = first[0] if first else (rows[0] if rows else "")
        if self.single:
            # Jedna pozycja: korzenie z SPEC to tylko kursor na starcie, nic nie jest "zaznaczone".
            self.roots, self.excl = [], {}

    # -- drzewo z nazw: rodzic = nazwa bez ostatniego skladnika; brak rodzica na liscie = poziom 0
    def _build(self, datasets):
        names, seen, info = [], set(), {}
        for d in datasets:
            n = d.get("name") if isinstance(d, dict) else d
            if not n or n in seen or any(under(n, h) for h in self.hide):
                continue
            seen.add(n)
            names.append(n)
            info[n] = d if isinstance(d, dict) else {}
        self.nodes = {}
        for n in names:
            p = n.rsplit("/", 1)[0] if "/" in n else None
            self.nodes[n] = {"name": n, "parent": p if p in seen else None, "kids": [], "sub": [],
                             "depth": 0, "used": info[n].get("used"), "type": info[n].get("type"),
                             "avail": info[n].get("avail"), "used_snap": info[n].get("used_snap"), "snaps": info[n].get("snaps"),
                             "newest": info[n].get("newest"), "cells": info[n].get("cells") or [], "note": info[n].get("note") or u""}
        self.tops = []
        for n in names:
            p = self.nodes[n]["parent"]
            (self.nodes[p]["kids"] if p else self.tops).append(n)
            q = p
            while q:
                self.nodes[n]["depth"] += 1
                q = self.nodes[q]["parent"]
        self.order, stack = [], list(reversed(self.tops))
        while stack:
            n = stack.pop()
            self.order.append(n)
            stack.extend(reversed(self.nodes[n]["kids"]))
        for n in reversed(self.order):
            for k in self.nodes[n]["kids"]:
                self.nodes[n]["sub"] += [k] + self.nodes[k]["sub"]
        self.pos = dict((n, i) for i, n in enumerate(self.order))

    def tkey(self, n):
        return (0, self.pos[n], n) if n in self.pos else (1, 0, n)

    def rows(self):
        out, stack = [], list(reversed(self.tops))
        while stack:
            n = stack.pop()
            out.append(n)
            if n in self.expanded:
                stack.extend(reversed(self.nodes[n]["kids"]))
        return out

    # -- model: zaznaczenie wynika z korzeni i wyjatkow
    def covering(self, n):
        """Korzenie, przez ktore n jest zaznaczony (lezy w nim i nie w jego wyjatku)."""
        return [r for r in self.roots if under(n, r)
                and not any(under(n, e) for e in self.excl.get(r, []))]

    def checked_map(self):
        return dict((n, bool(self.covering(n))) for n in self.order)

    def can_pick(self, n):
        return self.selectable is None or n in self.selectable

    def mark(self, n, chk):
        if self.single:
            return u"" if self.can_pick(n) else u"·"
        sub = self.nodes[n]["sub"]
        if chk[n]:
            return u"[-]" if (sub and n in self.closed) or any(not chk[s] for s in sub) else u"[x]"
        # B33 (#238, wlasciciel 2026-12-18 „Tak, dołóż [.]”): niezaznaczony przodek z zaznaczonym
        # potomkiem to [.], nie [-] -- [-] wygladal jak „sam dataset” i Spacja na nim brala cala pule.
        return u"[.]" if any(chk[s] for s in sub) else u"[ ]"

    def need_skip(self, n):
        """Cele kopii (hide) pod n: (blad albo "", lista do pominiecia)."""
        hs = [h for h in self.hide_min if h.startswith(n + "/")]
        if not hs:
            return u"", []
        if self.no_exc:
            return _(u"Pod %s leży cel kopii (%s). Zaznacz węższe miejsce.") % (n, hs[0]), hs
        if self.recursion == "atomic":
            return _(u"Pod %s leży cel kopii (%s); przy kopiowaniu atomowym nie da się go pominąć. Zaznacz węższe miejsce.") % (n, hs[0]), hs
        return u"", hs

    def can_close(self, n):
        return (bool(self.nodes[n]["kids"]) and n not in self.closed and not self.no_exc
                and not self.no_close and self.recursion != "atomic")

    def unclose(self, n):
        self.closed = set(c for c in self.closed if not (c == n or under(c, n)))

    def space(self, n):
        cov = self.covering(n)
        if cov and self.can_close(n):         # [x] -> [-]: obecne dzieci, bez przyszlych
            self.closed.add(n)
            return
        if cov:
            if n in cov:                      # zaznaczony korzen -> korzen znika
                self.roots.remove(n)
                self.excl.pop(n, None)
                self.unclose(n)
                return
            r = cov[0]
            if self.no_exc:
                self.msg = _(u"Tu nie da się pominąć samego %s -- możesz tylko odznaczyć całe %s.") % (n, r)
                return
            if self.recursion == "atomic":
                self.msg = (_(u"Przy kopiowaniu atomowym (-r) nie da się pominąć części gałęzi. ") +
                            (_(u"Zmień sposób klawiszem S albo odznacz całe %s.") % r if self.show_mode
                             else _(u"Odznacz całe %s.") % r))
                return
            for r in cov:
                self.excl[r] = [e for e in self.excl.get(r, []) if not under(e, n)] + [n]
            self.unclose(n)
            return
        cands = [e for r in self.roots if under(n, r) for e in self.excl.get(r, []) if under(n, e)]
        if cands:
            e = min(cands, key=len)
            if e != n:
                # B33 (#238, u klienta 2026-12-18): bylo "Zaznacz najpierw e" -- zeby wziac sam
                # lisc, trzeba bylo zaznaczyc pustych przodkow i robily sie na nich migawki.
                # Jak w kreatorze od pustego drzewa: n staje sie wlasnym korzeniem, e dalej pominiety.
                err, hs = self.need_skip(n)
                if err:
                    self.msg = err
                    return
                for r in [r for r in self.roots if under(r, n)]:
                    self.roots.remove(r)
                    self.excl.pop(r, None)
                self.unclose(n)
                self.roots.append(n)
                self.excl[n] = list(hs)
                self.msg = _(u"%s zaznaczony osobno; %s dalej pominięty.") % (n, e)
                return
            err, hs = self.need_skip(e)       # zdjecie wyjatku nie moze odslonic celu kopii
            if err:
                self.msg = err
                return
            # B33 (#238): korzenie wewnatrz e (zaznaczone osobno) sa teraz pokryte przez r --
            # zostalyby podwojna pozycja relacji (e/...:flat pod e:flat). Ich wyjatki przechodza na r.
            rs = [r for r in self.roots if e in self.excl.get(r, [])]
            for r in rs:
                self.excl[r] = [x for x in self.excl[r] if x != e and x not in hs] + hs
            # REV-20261218-B33 F4: od najplytszego, i tylko korzen, ktory po scaleniu jest
            # naprawde pokryty. Korzen pod wyjatkiem wchlonietego (p/e/x/y/z pod p/e/x/y)
            # zostaje osobnym korzeniem -- wczesniej znikal po cichu.
            for x in sorted([x for x in self.roots if x != e and x.startswith(e + "/")], key=len):
                r = next((r for r in rs if under(x, r)
                          and not any(under(x, y) for y in self.excl[r])), None)
                if r is None:
                    continue
                self.excl[r] += [y for y in self.excl.get(x, []) if y not in self.excl[r]]
                self.roots.remove(x)
                self.excl.pop(x, None)
            if hs:
                self.msg = _(u"Cel kopii %s pominięty automatycznie.") % u", ".join(hs)
            return
        err, hs = self.need_skip(n)           # n poza korzeniami -> staje sie korzeniem
        if err:
            self.msg = err
            return
        for r in [r for r in self.roots if under(r, n)]:
            self.roots.remove(r)
            self.excl.pop(r, None)
        self.unclose(n)
        self.roots.append(n)
        self.excl[n] = list(hs)
        if hs:
            self.msg = _(u"Cel kopii %s pominięty automatycznie.") % u", ".join(hs)

    def toggle_mode(self):
        if self.recursion == "atomic":
            self.recursion = "flat"
            return
        exc = [e for r in self.roots for e in self.excl.get(r, [])]
        if any(e not in self.hide for e in exc):
            self.msg = _(u"Kopiowanie atomowe (-r) nie pozwala pomijać. Zdejmij najpierw pominięte (odznaczone) datasety.")
        elif exc:
            self.msg = _(u"Tryb „całość naraz” (-r) skopiowałby też miejsce docelowe kopii (%s). Zaznacz mniejsze miejsca, które go nie zawierają.") % exc[0]
        else:
            self.recursion = "atomic"

    # -- klawisze
    def key(self, k):
        k = {"plus": "+", "minus": "-", " ": "space"}.get(k, k)
        if self.msg:
            self.shown.append(self.msg)
        self.msg = ""
        if k.startswith("goto:"):         # tylko --keys (testy): kursor na dataset, przodkowie rozwinieci
            n = k[5:]
            if n not in self.nodes:
                self.msg = u"goto: nie ma %s w drzewie" % n
                return
            p = self.nodes[n]["parent"]
            while p:
                self.expanded.add(p)
                p = self.nodes[p]["parent"]
            self.cur = n
            return
        if self.tab_focus:
            page = max(1, self.tab_room() - 1)
            if k in ("esc", "tab"):
                self.tab_focus = False
            elif k in ("up", "down", "pgup", "pgdn", "home", "end"):
                last = max(0, len(self.tab_rows()) - self.tab_room())
                top = {"up": self.tab_top - 1, "down": self.tab_top + 1, "pgup": self.tab_top - page,
                       "pgdn": self.tab_top + page, "home": 0, "end": last}[k]
                self.tab_top = max(0, min(top, last))
            return
        if k == "tab":
            self.tab_focus = bool(self.tab) and self.wide
            return
        was = self.cur
        self.key_main(k)
        if self.cur != was:
            self.tab_top = 0

    def key_main(self, k):
        rows = self.rows()
        idx = rows.index(self.cur) if self.cur in rows else 0
        nd = self.nodes.get(self.cur)
        if k == "esc":
            self.done = "back"
        elif k == "ins" and self.allow_new:
            if rows:
                self.roots, self.done = [self.cur], "new"
        elif k in ("enter", "space") and self.single:
            if not rows:
                return
            if self.can_pick(self.cur):
                self.roots, self.done = [self.cur], "next"
            elif nd and nd["kids"]:
                self.expanded.add(self.cur)
                self.msg = _(u"%s nie można wybrać -- rozwinąłem gałąź, wybierz coś poniżej.") % self.cur
            else:
                self.msg = _(u"%s: nic do wybrania.") % self.cur
        elif k == "enter":
            if self.roots:
                self.done = "next"
            else:
                self.msg = _(u"Zaznacz co najmniej jedno miejsce (Spacja).")
        elif k in ("s", "S") and self.show_mode:
            self.toggle_mode()
        elif not rows:
            return
        elif k == "space":
            self.space(self.cur)
        elif k in ("up", "down", "pgup", "pgdn", "home", "end"):
            page = self.list_height(1)
            idx = {"up": idx - 1, "down": idx + 1, "pgup": idx - page, "pgdn": idx + page,
                   "home": 0, "end": len(rows) - 1}[k]
            self.cur = rows[max(0, min(idx, len(rows) - 1))]
        elif k in ("right", "+"):
            if nd["kids"]:
                if self.cur not in self.expanded:
                    self.expanded.add(self.cur)
                else:
                    self.cur = nd["kids"][0]
        elif k in ("left", "-"):
            if nd["kids"] and self.cur in self.expanded:
                self.expanded.discard(self.cur)
            elif nd["parent"]:
                self.cur = nd["parent"]

    def result(self):
        if self.done == "new":
            return {"action": "new", "roots": [self.cur], "excl": {self.cur: []},
                    "closed": [], "recursion": self.recursion}
        if self.done != "next":
            return {"action": self.done or "back", "roots": self.init["roots"],
                    "excl": self.init["excl"], "recursion": self.init["recursion"],
                    "closed": self.init["closed"]}
        roots = sorted(self.roots, key=self.tkey)
        chk = self.checked_map()
        return {"action": "next", "roots": roots,
                "excl": dict((r, sorted(self.excl.get(r, []), key=self.tkey)) for r in roots),
                "closed": sorted((c for c in self.closed if chk.get(c)), key=self.tkey),
                "recursion": self.recursion}

    # -- obraz
    def resize(self, width, height):
        self.w = max(78, min(width - 2, 100))
        self.h = max(14, min(height - 2, 50))
        self.W, self.H = max(78, width), max(14, height)
        self.wide = self.W >= WIDE

    def list_height(self, msg_lines):
        if self.wide:
            return max(3, self.top_h() - 5 - (1 if self.show_mode else 0) - msg_lines)
        return max(3, self.h - 6 - (1 if self.show_mode else 0) - msg_lines)

    # -- obraz F2 (szeroki terminal) -----------------------------------------------
    def lbw_inner(self):
        return max(60, int((self.W - 1) * 0.6)) - 1

    def tab_rows(self):
        return (self.tab.get("rows") or {}).get(self.cur) or [] if self.tab else []

    def tab_room(self):
        """Ile wierszy zakladki widac naraz (bez naglowka, kreski i ramek)."""
        return max(1, self.H - 1 - self.top_h() - 3)

    # -- migawki datasetu pod kursorem (snap_tab)
    def pending(self):
        return self.snap_tab and self.wide and bool(self.cur) and self.cur not in self.tab["rows"]

    def fetch(self):
        ds = self.cur
        try:
            p = subprocess.run(["zfs", "list", "-H", "-t", "snapshot", "-o", "name,used,refer,creation", "-S", "creation",
                                "-d", "1", "--", ds], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
            out, err = p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace").strip()
            rows = []
            for ln in out.splitlines():
                c = ln.rstrip("\r").split("\t")
                if len(c) == 4 and "@" in c[0]:
                    rows.append([u"", [u"@" + c[0].split("@", 1)[1]] + c[1:]])
            if p.returncode != 0:
                rows = [[u"w", [err.splitlines()[-1] if err else _(u"migawki nie do odczytania")]]]
        except (OSError, subprocess.SubprocessError) as e:
            rows = [[u"w", [u"%s" % e]]]
        self.tab["rows"][ds] = rows or [[u"", [_(u"brak migawek")]]]

    def top_h(self):
        if not self.tab:
            return self.H - 1
        if self.snap_tab:              # stala wysokosc: okno nie skacze przy kazdym datasecie
            return self.H - 1 - max(8, self.H // 3)
        return self.H - 1 - min(max(len(self.tab_rows()), 1) + 4, max(6, self.H // 3))

    def panel(self):
        """Fakty o wierszu pod kursorem: od wołającego albo ogólne (nazwa, rozmiar, migawki)."""
        f = self.facts.get(self.cur)
        if f:
            out = [(k or u"", t) for k, t in f]
            lg = (self.spec.get("legend") or u"").strip() if self.flat else u""
            return (out + [(u"", u""), (u"h", _(u"Opis"))], lg) if lg else out
        nd = self.nodes.get(self.cur)
        if not nd:
            return []
        out = [(u"h", _(u"Dataset")), (u"", self.cur)]
        if nd["used"] is not None:
            # B23: ile z tego to migawki (usedbysnapshots), gdy okno je podalo (Przeglądaj)
            ms = used_text(nd.get("used_snap"))
            out.append((u"", (_(u"Użyte     %s") % used_text(nd["used"])) + ((u"  " + _(u"(migawki %s)") % ms) if ms else u"")
                        + (u"  (zvol)" if nd["type"] == "volume" else u"")))
        if nd.get("avail") is not None:
            out.append((u"", _(u"Wolne     %s") % used_text(nd["avail"])))
        if nd.get("snaps") not in (None, u""):
            out.append((u"", _(u"Migawki   %s") % nd["snaps"]))
        # U194 (owner 2026-11-25): when and how big the newest snapshot is -- the fact that
        # tells the admin he picked the right dataset. USED/REFER as zfs list names them.
        nw = nd.get("newest")
        if isinstance(nw, list) and len(nw) == 3:
            try:
                at = time.strftime("%Y-%m-%d %H:%M", time.localtime(int(nw[0])))
            except (TypeError, ValueError, OverflowError):
                at = u"?"
            sz = u"  ".join(u"%s %s" % (k, used_text(v)) for k, v in (("USED", nw[1]), ("REFER", nw[2]))
                           if isinstance(v, int) and v >= 0)
            out.append((u"", _(u"Ostatnia  %s") % at + (u"  " + sz if sz else u"")))
        if nd.get("note"):
            out.append((u"", _(u"Uwagi     %s") % nd["note"]))
        if nd["kids"]:
            out.append((u"", _(u"Pod nim   %d datasetów") % len(nd["sub"])))
        legend = _(self.spec.get("legend") or u"") or (u"" if self.single else
                 _(u"[x] kopiowane z potomnymi, także przyszłymi   [-] tylko obecne albo część   [.] nie, coś pod nim tak   [ ] nie"))
        if legend.strip():
            out += [(u"", u""), (u"h", _(u"Oznaczenia") if not self.single else _(u"Opis"))]
        return out, legend.strip()

    def flat_cols(self, iw):
        """Kolumny listy plaskiej: (szerokosc NAME, szerokosci reszty). Ostatnie kolumny odpadaja,
        gdy pelna nazwa migawki by sie nie zmiescila -- nazwa wazniejsza."""
        heads = self.flat.get("heads") or [u"NAME"]
        cw = [max([len(heads[j + 1])] + [len(nd["cells"][j]) for nd in self.nodes.values() if j < len(nd["cells"])])
              for j in range(len(heads) - 1)]
        iw -= 1
        need = max([len(n) for n in self.nodes] + [8]) + 2
        while cw and iw - sum(cw) - 2 * len(cw) < need:
            cw.pop()
        return iw - sum(cw) - 2 * len(cw), cw

    def flat_row(self, name, cells, nw, cw):
        left = u" " + name
        if len(left) > nw:
            left = left[:max(1, nw - 1)] + u"…"
        return left.ljust(nw) + u"".join(u"  " + (cells[j] if j < len(cells) else u"").rjust(w) for j, w in enumerate(cw))

    def wide_row(self, n, chk, nw, cw):
        nd = self.nodes[n]
        if self.flat:
            return self.flat_row(n, nd["cells"], nw, cw)
        exp = (u"- " if n in self.expanded else u"+ ") if nd["kids"] else u"  "
        m = self.mark(n, chk)
        name = n if nd["depth"] == 0 else n.rsplit("/", 1)[1]
        left = u" " + u"│ " * nd["depth"] + exp + (m + u" " if m else u"") + name
        if len(left) > nw:
            left = left[:max(1, nw - 1)] + u"…"
        size = used_text(nd["used"])
        if not self.cols and nd["type"] == "volume":
            size = (u"zvol " + size).strip()
        cells = [size.rjust(cw[0])]
        if self.cols:
            cells.append(used_text(nd.get("avail")).rjust(cw[1]))
        cells.append((u"%s" % (nd.get("snaps") if nd.get("snaps") not in (None, u"") else u"")).rjust(cw[2]))
        cells.append((nd.get("note") or u"")[:cw[3]].ljust(cw[3]))
        return left.ljust(nw) + u"  " + u"  ".join(cells)

    def render_wide(self):
        W, H = self.W - 1, self.H          # ostatnia kolumna terminala zostaje pusta (curses)
        rows, chk = self.rows(), self.checked_map()
        lbw = max(60, int(W * 0.6))
        pw = W - lbw
        iw = lbw - 2
        th = self.top_h()
        mlines = [u" " + l for l in wrap(self.msg, iw - 2)] if self.msg else []
        cw = [7, 7, 7, 14] if self.cols else [9, 0, 7, 14]
        nw = iw - sum(cw) - 2 * len([c for c in cw if c]) - (0 if self.cols else 0)
        if not self.cols:
            cw = [9, 0, 7, 14]
            nw = iw - (9 + 7 + 14) - 6
        # U175: an Uwagi note longer than 14 (replica: "bez migawek -- ...") widens its
        # column as far as the name column keeps 30.
        ln = max([len(nd.get("note") or u"") for nd in self.nodes.values()] + [0])
        if ln > cw[3]:
            grow = min(ln - cw[3], max(0, nw - 30))
            cw[3] += grow
            nw -= grow
        hdr_cells = [_(u"Użyte").rjust(cw[0])] + ([_(u"Wolne").rjust(cw[1])] if self.cols else []) + \
                    [_(u"Migawki").rjust(cw[2]), _(u"Uwagi").ljust(cw[3])]
        hdr = (u" " + _(u"Dataset")).ljust(nw) + u"  " + u"  ".join(hdr_cells)
        if self.flat:
            nw, cw = self.flat_cols(iw)
            hdr = self.flat_row(self.flat["heads"][0], self.flat["heads"][1:], nw, cw)
        lh = self.list_height(len(mlines))
        idx = rows.index(self.cur) if self.cur in rows else 0
        self.top = max(0, min(self.top, len(rows) - lh))
        if idx < self.top:
            self.top = idx
        elif idx >= self.top + lh:
            self.top = idx - lh + 1
        left = [hdr]
        more_up = _(u" ↑ więcej ") if self.top > 0 else u""
        left.append(u" " + u"─" * (iw - 2 - len(more_up)) + more_up)
        if self.show_mode:
            left.append(_(u" Tryb: całe drzewo datasetów atomowo") if self.recursion == "atomic"
                        else _(u" Tryb: każdy dataset osobno"))
        first = len(left)
        for n in rows[self.top:self.top + lh]:
            left.append(self.wide_row(n, chk, nw, cw))
        left += [u""] * (first + lh - len(left))
        nexc = sum(1 for r in self.roots for e in self.excl.get(r, []) if e not in self.hide)
        auto = any(e in self.hide for r in self.roots for e in self.excl.get(r, []))
        down = _(u"   ↓ więcej") if self.top + lh < len(rows) else u""
        if self.flat:
            left.append(u" %d / %d%s" % (idx + 1, len(rows), down))
        elif self.single and self.cursor_line:
            left.append(u" " + self.cursor_line.replace(u"{cur}", self.cur or u"-") + down)
        elif self.single:
            left.append(_(u" Kursor: %s") % (self.cur or u"-") + down)
        else:
            left.append(_(u" Wybrane miejsca: %d   pominięte: %d%s") % (
                len(self.roots), nexc, _(u"   (cel kopii pominięty automatycznie)") if auto else u"") + down)
        mfirst = len(left)
        left += mlines
        left = left[:th - 2] + [u""] * max(0, th - 2 - len(left))
        # prawy panel
        pnl = self.panel()
        legend = u""
        if isinstance(pnl, tuple):
            pnl, legend = pnl
        right = []
        for k, t in pnl:
            if k == u"h":
                right.append((u"h", u" ── " + t))
            else:
                for i, l in enumerate(wrap(t, pw - 4) or [u""]):
                    right.append((k, u" " + (l if i == 0 else u"  " + l)))
        for l in wrap_legend(legend, pw - 4):
            right.append((u"", u" " + l))
        right = right[:th - 2]
        title = u" %s " % (self.spec.get("title") or _(u"Wybór datasetów"))
        if len(title) > lbw - 6:
            title = title[:lbw - 8] + u"… "
        hint = (_(u"Enter wybiera  Esc wraca") if self.flat else
                _(u"Enter wybiera  → rozwija  ← zwija  Esc wraca") + (_(u"  Ins nowy dataset") if self.allow_new else u"")
                if self.single else
                _(u"Spacja zaznacza  → rozwija  ← zwija  Enter dalej  Esc wraca") + (_(u"  S tryb") if self.show_mode else u""))
        if self.tab:
            hint += _(u"  Tab %s") % (self.tab.get("title") or u"").lower()
        if self.tab_focus:
            hint = u""
        ptitle = u" %s " % (self.cur or u"")
        if len(ptitle) > pw - 4:
            ptitle = u" …" + ptitle[-(pw - 6):]
        out = [u"╔═" + title + u"═" * max(0, lbw - 3 - len(title)) + u"╗" +
               u"┌─" + ptitle + u"─" * max(0, pw - 3 - len(ptitle)) + u"┐"]
        self.spans = []
        for i in range(th - 2):
            l = left[i] if i < len(left) else u""
            k, r = right[i] if i < len(right) else (u"", u"")
            out.append(u"║" + l[:iw].ljust(iw) + u"║" + u"│" + r[:pw - 2].ljust(pw - 2) + u"│")
            if k:
                self.spans.append((i + 1, lbw + 1, r[:pw - 2], k))
        hb = hint[:lbw - 6]
        out.append((u"╚═ " + hb + u" " + u"═" * max(0, lbw - 5 - len(hb)) if hb else u"╚" + u"═" * (lbw - 2)) + u"╝" + u"└" + u"─" * (pw - 2) + u"┘")
        if self.tab:
            trows = self.tab_rows()
            if self.pending():
                trows = [[u"", [_(u"czytam...")]]]
            heads = self.tab.get("heads") or []
            tw = W - 2
            ncol = max(len(heads), max([len(c) for _k, c in trows] or [0]))
            widths = [len(h) for h in heads] + [0] * (ncol - len(heads))
            for _k, c in trows:
                for j, v in enumerate(c if len(c) > 1 or ncol == 1 else []):   # jedna komorka = zdanie
                    widths[j] = max(widths[j], len(v))
            room = self.tab_room()
            self.tab_top = max(0, min(self.tab_top, len(trows) - room))
            below = len(trows) - self.tab_top - room
            trows = trows[self.tab_top:self.tab_top + room]
            if below > 0:
                trows = trows[:-1] + [[u"", [_(u"... jeszcze %d") % (below + 1)]]]
            def line(cells):
                return u" " + u"   ".join(cells[j].ljust(widths[j]) for j in range(len(cells)))
            ttl = u" %s: [%s] " % (self.cur or u"", self.tab.get("title") or u"")
            out.append(u"╔═" + ttl + u"═" * max(0, tw - 1 - len(ttl)) + u"╗")
            body = [(u"", line(heads))] if heads else []
            body.append((u"", u" " + u"─" * (tw - 2)))
            body += [(k or u"", line(c)) for k, c in trows] or [(u"", _(u" (nic do pokazania)"))]
            for i in range(H - len(out) - 1):
                k, l = body[i] if i < len(body) else (u"", u"")
                out.append(u"║" + l[:tw].ljust(tw) + u"║")
                if k:
                    self.spans.append((len(out) - 1, 1, l[:tw], k))
            fh = (u"═ " + _(u"strzałki/PgUp/PgDn przewijają   Esc wraca") + u" ")[:tw] if self.tab_focus else u""
            out.append(u"╚" + fh + u"═" * (tw - len(fh)) + u"╝")
        self.msg_rows = [mfirst + i + 1 for i in range(len(mlines))] if self.msg else []
        focus = (first + (idx - self.top) + 1, 1, lbw - 1) if rows and not self.tab_focus else None
        return out, focus

    def row_text(self, n, chk, iw):
        nd = self.nodes[n]
        if nd["kids"]:
            exp = u"- " if n in self.expanded else u"+ "
        else:
            exp = u"  "
        m = self.mark(n, chk)
        prefix = u" " + u"  " * nd["depth"] + exp + (m + u" " if m else u"")
        name = n if nd["depth"] == 0 else n.rsplit("/", 1)[1]
        size = used_text(nd["used"])
        right = (u"zvol " + size).strip() if nd["type"] == "volume" else size
        if self.cols:
            right = u"%9s %9s" % (size, used_text(nd.get("avail")))
        avail = iw - len(prefix) - (len(right) + 2 if right else 1)
        if len(name) > avail:
            name = name[:max(1, avail - 1)] + u"…"
        left = prefix + name
        return (left.ljust(iw - len(right) - 1) + right + u" ") if right else left

    def render(self):
        if self.wide:
            return self.render_wide()
        w, iw = self.w, self.w - 2
        rows, chk = self.rows(), self.checked_map()
        mlines = [u" " + l for l in wrap(self.msg, iw - 2)] if self.msg else [u""]
        # Legenda zawijana: po angielsku jest dłuższa niż okno (linie ciała są obcinane do iw).
        legend = _(self.spec.get("legend") or u"") or (_(u" · = sama gałąź (nic do wybrania)") if self.single
                                                       else _(u" [x] kopiowane z potomnymi, także przyszłymi   [-] tylko obecne albo część   [.] nie, coś pod nim tak   [ ] nie"))
        llines = [u" " + l for l in wrap_legend(legend, iw - 2)] or [u""]
        if self.cols:
            # nagłówek kolumn w miejscu legendy (legenda idzie na dół, z prawdziwą ścieżką)
            hdr = u"%9s %9s" % (u"USED", u"AVAIL")
            llines = [u"".ljust(iw - len(hdr) - 1) + hdr]
        if self.flat:
            # waskie okno nie ma panelu ani zakladki: zdanie o potomnych i naglowek kolumn
            fnw, fcw = self.flat_cols(iw - 1)
            llines = ([u" " + l for l in wrap_legend(_(self.spec["legend"]), iw - 2)] if self.spec.get("legend") else []) + \
                [self.flat_row(self.flat["heads"][0], self.flat["heads"][1:], fnw, fcw)]
        lh = self.list_height(len(mlines) + len(llines) - 1)
        if self.fit:
            lh = min(lh, max(3, len(rows)))
        idx = rows.index(self.cur) if self.cur in rows else 0
        self.top = max(0, min(self.top, len(rows) - lh))
        if idx < self.top:
            self.top = idx
        elif idx >= self.top + lh:
            self.top = idx - lh + 1
        # "legend" w SPEC: okno odzysku (tui/restore.sh) nic nie kopiuje -- odtwarza.
        body = list(llines)
        if self.show_mode:
            body.append(_(u" Tryb: całe drzewo datasetów atomowo") if self.recursion == "atomic"
                        else _(u" Tryb: każdy dataset osobno"))  # klawisz S tylko na ramce (E88)
        body.append(_(u" ↑ więcej") if self.top > 0 else u"")
        first = len(body)
        for n in rows[self.top:self.top + lh]:
            body.append(self.flat_row(n, self.nodes[n]["cells"], fnw, fcw) if self.flat else self.row_text(n, chk, iw))
        body += [u""] * (first + lh - len(body))
        body.append(_(u" ↓ więcej") if self.top + lh < len(rows) else u"")
        nexc = sum(1 for r in self.roots for e in self.excl.get(r, []) if e not in self.hide)
        auto = any(e in self.hide for r in self.roots for e in self.excl.get(r, []))
        if self.flat:
            body.append(u" %d / %d" % ((rows.index(self.cur) if self.cur in rows else 0) + 1, len(rows)))
        elif self.single and self.cursor_line:
            body.append(u" " + self.cursor_line.replace(u"{cur}", self.cur or u"-"))
        elif self.single:
            body.append(_(u" Kursor: %s") % (self.cur or u"-"))
        else:
            body.append(_(u" Wybrane miejsca: %d   pominięte: %d%s") % (
                len(self.roots), nexc, _(u"   (cel kopii pominięty automatycznie)") if auto else u""))
        mfirst = len(body)
        body += mlines
        title = u" %s " % (self.spec.get("title") or _(u"Wybór datasetów"))
        if len(title) > w - 4:
            title = title[:max(1, w - 6)] + u"… "
        hint = (_(u"Enter wybiera  Esc wraca") if self.flat else
                _(u"Enter wybiera  →/+ rozwija  ←/- zwija  Esc wraca") if self.single else
                _(u"Spacja zaznacza  →/+ rozwija  ←/- zwija  Enter dalej  Esc wraca") + (_(u"  S tryb") if self.show_mode else u""))
        top = u"┌─" + title + u"─" * max(0, w - 3 - len(title)) + u"┐"
        bot = u"└─ " + hint[:w - 6] + u" " + u"─" * max(0, w - 5 - len(hint[:w - 6])) + u"┘"
        out = [top] + [u"│" + l[:iw].ljust(iw) + u"│" for l in body] + [bot]
        self.msg_rows = [mfirst + i + 1 for i in range(len(mlines))] if self.msg else []
        focus = (first + (idx - self.top) + 1, 1, w - 1) if rows else None
        return out, focus


WIDE = 110       # od tylu kolumn terminala okno w układzie F2 (U156); węższe -- dotychczasowe

KEYNAMES = {"\t": "tab", " ": "space", "\n": "enter", "\r": "enter", "\x1b": "esc", "\x7f": "bs", "\x08": "bs"}

# Home/End z PuTTY (i tmuxa) przy TERM=xterm: terminal wysyła ESC [ 1 ~ / ESC [ 4 ~, a opis
# terminala xterm zna tylko ESC O H / ESC O F -- curses oddaje wtedy GOŁY Esc i resztę jako
# znaki, więc Home/End działały jak Wstecz (kampania 2026-10-22, drzewo w kreatorze). Po gołym
# Esc dobieramy resztę ciągu sami, jak zfs-tui.py.
ESCSEQ = {"[A": "up", "[B": "down", "[C": "right", "[D": "left", "OA": "up", "OB": "down", "OC": "right", "OD": "left",
          "[H": "home", "OH": "home", "[1~": "home", "[7~": "home", "[F": "end", "OF": "end", "[4~": "end", "[8~": "end",
          "[5~": "pgup", "[6~": "pgdn", "[3~": "del", "[2~": "ins"}


def esc_tail(scr):
    """Po gołym Esc: '' = prawdziwy Esc, nazwa klawisza, albo None (nieznany ciąg -- pomiń)."""
    import curses
    import time
    seq = ""
    scr.nodelay(True)
    try:
        t0 = time.time()
        while time.time() - t0 < 0.05 and len(seq) < 6:
            try:
                c = scr.get_wch()
            except curses.error:
                time.sleep(0.005)
                continue
            if not isinstance(c, str):
                break
            seq += c
            if seq in ESCSEQ or seq[0] not in "[O" or seq.endswith("~") or (len(seq) == 2 and seq[1].isalpha()):
                break
    finally:
        scr.nodelay(False)
    if not seq:
        return ""
    if seq[0] not in "[O":          # Esc, a zaraz po nim zwykły znak: oddaj znak, zgłoś Esc
        for ch in reversed(seq):
            try:
                curses.ungetch(ord(ch))
            except (curses.error, OverflowError):
                pass
        return ""
    return ESCSEQ.get(seq)


def run_curses(t):
    import curses
    import locale
    locale.setlocale(locale.LC_ALL, "")

    def main(scr):
        try:
            curses.curs_set(0)
        except curses.error:
            pass
        curses.set_escdelay(25) if hasattr(curses, "set_escdelay") else None
        if curses.has_colors():
            curses.start_color()
            curses.init_pair(1, curses.COLOR_WHITE, curses.COLOR_BLUE)
            curses.init_pair(2, curses.COLOR_BLACK, curses.COLOR_CYAN)
            curses.init_pair(3, curses.COLOR_YELLOW, curses.COLOR_BLUE)
            # układ F2 (U156): tło terminala, jak zfs-tui.py; kolory słów z prawego panelu
            try:
                curses.use_default_colors()
                bg = -1
            except curses.error:
                bg = curses.COLOR_BLACK
            curses.init_pair(4, curses.COLOR_GREEN, bg)
            curses.init_pair(5, curses.COLOR_YELLOW, bg)
            curses.init_pair(6, curses.COLOR_WHITE, bg)
        scr.keypad(True)
        km = {curses.KEY_UP: "up", curses.KEY_DOWN: "down", curses.KEY_LEFT: "left", curses.KEY_RIGHT: "right",
              curses.KEY_PPAGE: "pgup", curses.KEY_NPAGE: "pgdn", curses.KEY_ENTER: "enter", 10: "enter", 13: "enter",
              curses.KEY_HOME: "home", curses.KEY_END: "end", curses.KEY_IC: "ins", 27: "esc", 32: "space"}
        while t.done is None:
            h, wd = scr.getmaxyx()
            t.resize(wd, h)
            lines, focus = t.render()
            scr.erase()
            col = curses.has_colors()
            base = curses.color_pair(1) if col and not t.wide else curses.A_NORMAL
            y0 = 0 if t.wide else max(0, (h - len(lines)) // 2)
            x0 = 0 if t.wide else max(0, (wd - len(lines[0])) // 2)
            for y, l in enumerate(lines):
                if y0 + y >= h:
                    break
                try:
                    scr.addstr(y0 + y, x0, l[:wd - x0 - 1], base)
                except curses.error:
                    pass
            if focus and y0 + focus[0] < h:
                fy, a, b = focus
                try:
                    scr.addstr(y0 + fy, x0 + a, lines[fy][a:b][:wd - x0 - a - 1],
                               curses.A_REVERSE if t.wide else
                               (curses.color_pair(2) if col else curses.A_REVERSE) | curses.A_BOLD)
                except curses.error:
                    pass
            for sy, sx, st, sk in (t.spans if t.wide else []):
                attr = {"h": curses.A_BOLD, "g": curses.color_pair(4) if col else curses.A_BOLD,
                        "w": curses.color_pair(5) if col else curses.A_BOLD}.get(sk, curses.A_NORMAL)
                try:
                    scr.addstr(y0 + sy, x0 + sx, st[:max(0, wd - x0 - sx - 1)], attr)
                except curses.error:
                    pass
            for my in t.msg_rows:
                if y0 + my < h:
                    try:
                        scr.addstr(y0 + my, x0 + 1, (lines[my][1:-1] if not t.wide else lines[my][1:t.lbw_inner()])[:wd - x0 - 2],
                                   (curses.color_pair(5 if t.wide else 3) if col else curses.A_BOLD))
                    except curses.error:
                        pass
            scr.refresh()
            if t.pending():            # migawki czytane dopiero, gdy kursor stanal (0,2 s)
                scr.timeout(200)
                try:
                    ch = scr.get_wch()
                except curses.error:
                    t.fetch()
                    continue
                finally:
                    scr.timeout(-1)
            else:
                ch = scr.get_wch()
            if isinstance(ch, str):
                k = KEYNAMES.get(ch, ch)
                if k == "esc":
                    k = esc_tail(scr)
                    k = "esc" if k == "" else (k or "")
            else:
                k = km.get(ch, "")
            if k:
                t.key(k)
    curses.wrapper(main)


def main(argv):
    ap = argparse.ArgumentParser()
    ap.add_argument("--spec", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--keys", default=None, help="bez terminala: klawisze po przecinku, potem wydruk ekranu")
    ap.add_argument("--width", type=int, default=80)
    ap.add_argument("--height", type=int, default=24)
    a = ap.parse_args(argv)
    with open(a.spec, encoding="utf-8") as f:
        t = Tree(json.load(f))
    if a.keys is not None:
        t.resize(a.width, a.height)
        for k in [x for x in a.keys.split(",") if x != ""]:
            if t.done:
                break
            t.key({"comma": ","}.get(k, k))
        if t.pending():
            t.fetch()
        lines, focus = t.render()
        msgs = t.shown + ([t.msg] if t.msg else [])
        txt = "\n".join(lines) + "\n" + "".join("MSG: %s\n" % m for m in msgs)
        sys.stdout.buffer.write(txt.encode("utf-8"))
        sys.stdout.flush()
    else:
        run_curses(t)
    with open(a.out, "w", encoding="utf-8") as f:
        json.dump(t.result(), f, ensure_ascii=False)
    return 0 if t.done in ("next", "new") else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
