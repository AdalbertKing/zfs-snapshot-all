#!/usr/bin/env python3
"""F2 with a run in progress stays live (lab pve10 2026-11-25: a 300 MB replica copy went
through with Data "0B" -- F2 read progress only on Ctrl-R).

prz_live() is true on F2 without a window when a row is running; false with no running row,
on another screen, or with a window open. prz_live_tick() asks for progress only, quietly,
and adds the run statistics once per PRZ_STATS_S.
Imports the shipped TUI and replaces only refresh_bg. Prints "ok <name>" / "bad <name> ...".
"""
import importlib.util
import sys
import time


def load(path):
    spec = importlib.util.spec_from_file_location("tui_under_test", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def main():
    m = load(sys.argv[1])
    ui = m.UI.__new__(m.UI)          # no collector: only the two methods under test
    calls = []
    ui.refresh_bg = lambda only=None, quiet=False: calls.append((tuple(only or ()), quiet))

    def check(name, cond, detail=""):
        print(("ok %s" % name) if cond else ("bad %s %s" % (name, detail)))

    running = {"kind": "run", "past": True, "start": 1, "end": None, "rc": -1}
    done = {"kind": "run", "past": True, "start": 1, "end": 5, "rc": 0}
    ui.screen, ui.window = "zadania", None
    ui.runrows = [{"kind": "now"}, running, done]
    check("live-with-running-row", ui.prz_live())
    ui.runrows = [{"kind": "now"}, done]
    check("control-no-running-row", not ui.prz_live())
    ui.runrows = [{"kind": "now"}, running]
    ui.screen = "relacje"
    check("control-other-screen", not ui.prz_live())
    ui.screen, ui.window = "zadania", ("output", {})
    check("control-window-open", not ui.prz_live())
    ui.window = None

    ui._prz_stats_at = 0
    ui.prz_live_tick()
    ui.prz_live_tick()
    check("first-tick-progress-and-stats-then-progress-only",
          calls == [(("progress", "stats"), True), (("progress",), True)], "calls=%r" % calls)
    ui._prz_stats_at = time.time() - m.PRZ_STATS_S - 1
    calls[:] = []
    ui.prz_live_tick()
    check("stats-again-after-PRZ_STATS_S", calls == [(("progress", "stats"), True)], "calls=%r" % calls)


if __name__ == "__main__":
    main()
