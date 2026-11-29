#!/usr/bin/env python3
"""P2 GUI regressions (lab pve10 2026-11-27, UWAGI section 9).

#38  idle F2 reads the runs (idle_tick); controls: F3 reads nothing, an open window reads nothing.
#34  a flex column cut before a column was dropped gets the freed room back ("lokalna-hdd…").
#41  F2 drops Time/Data before it cuts What; What stays at 80 inner columns.
S10  F6: a replica run shows the bytes the engine measured (control: none -> "-").
S9   F1 help: a wrapped tail hangs at the description column.
S7   the job panel says "reading" before job-stats arrives (control: after it, "no runs").
#39  snapshot-only runs fold like prune (control: a copy does not).
#36  a prune job shows a target only (control: a pull keeps its source).
#35  wrap keeps a phrase after a 3-space gap, a (bracket) and "15 min" whole.
S8   the F key bar at 100 columns keeps a space between keys.

Imports the shipped TUI and replaces only refresh_bg. Nothing is executed. Prints one line
per check: "ok <name>" or "bad <name> <detail>"."""
import importlib.util
import sys
import time


def load(path):
    spec = importlib.util.spec_from_file_location("tui_under_test", path)
    m = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(m)
    return m


def check(name, cond, detail=""):
    print(("ok %s" % name) if cond else ("bad %s %s" % (name, detail)))


def tf(m, *a, **k):
    """table_fit; a release without drop_first/tuple flex counts as a failed check."""
    try:
        return m.table_fit(*a, **k)
    except TypeError as e:
        return "error: %s" % e, ["error: %s" % e] * 4


def snapshot(m):
    d = m.Data()
    d.status = {"relations": []}
    d.jobs = {"host": "t", "jobs": []}
    d.monitors = {"monitors": []}
    d.progress = {"transfers": []}
    d.replicas = {"replicas": []}
    d.stats = {}
    return d


def main():
    m = load(sys.argv[1])

    # --- #38 idle tick
    m.collect = lambda _r, _f, only=None: snapshot(m)
    ui = m.UI("/tmp", {}, m.Chars(True), 1700000000, None)
    while getattr(ui, "_bg", None) is not None or getattr(ui, "_bgslow", None) is not None:
        ui.poll_bg(); ui.poll_slow(); time.sleep(0.02)
    asked = []
    ui.refresh_bg = lambda only=None, quiet=False: asked.append(only)
    ui.screen, ui.window = "zadania", None
    if not hasattr(ui, "idle_tick"):
        ui.idle_tick = lambda: None     # the release has no idle read: the checks below fail
    ui.idle_tick()
    check("idle-f2-reads-runs", asked and "stats" in (asked[-1] or ()), "asked=%r" % asked)
    del asked[:]
    ui.screen = "relacje"
    ui.idle_tick()
    check("idle-f3-reads-nothing", not asked, "asked=%r" % asked)
    ui.screen, ui.window = "zadania", ("help", {})
    ui.idle_tick()
    check("idle-window-reads-nothing", not asked, "asked=%r" % asked)

    # --- #34 / #41 table_fit
    ch = m.Chars(True)
    heads = ["When", "Relation", "What", "Result", "Time", "Data"]
    rows = [["2026.11.27 18:32", "lokalna-hdd-lab", "local prune hourly: lab", "OK x72", "1 s", "-"],
            ["2026.11.27 18:21", "pve9b", "local prune hourly: 2 datasets", "OK 2/2", "2 s", "-"]]
    hdr, lines = tf(m, heads, rows, 68, ch, prio=[0, 1, 3, 2, 5, 4], flex=(2, 1), drop_first=True)
    check("f2-relation-whole", "lokalna-hdd-lab" in lines[0], "line=%r" % lines[0])
    check("f2-what-before-time", "What" in hdr and "Time" not in hdr, "hdr=%r" % hdr)
    hdr, lines = tf(m, heads, rows, 80, ch, prio=[0, 1, 3, 2, 5, 4], flex=(2, 1), drop_first=True)
    check("f2-what-whole-at-80", "local prune hourly: 2 datasets" in lines[1], "line=%r" % lines[1])
    # control: a single flex (F3 shape) still gets its room back after a drop
    h3 = ["Relation", "Datasets", "Direction", "State", "Copies"]
    r3 = [["pve11", "1 dataset, 2 copies", "pve10 <-> pve11", "running", "up to date"]]
    hdr, lines = tf(m, h3, r3, 56, ch, prio=[0, 4, 3, 2, 1], flex=2)
    check("f3-direction-whole", "pve10 <-> pve11" in lines[0], "hdr=%r line=%r" % (hdr, lines[0]))

    # --- #35 wrap
    w = m.wrap("warning after 90m, critical after 150m   checks every 15 min", 50)
    check("wrap-phrase-whole", "checks every 15 min" in w, "got=%r" % w)
    w = m.wrap("successful runs: 72, since 2026.11.24 19:32 (this = the last)", 50)
    check("wrap-bracket-whole", any("(this = the last)" in x for x in w), "got=%r" % w)
    w = m.wrap("a b c d e f g h 15 min", 16)
    check("wrap-number-unit", not any(x.endswith("15") for x in w), "got=%r" % w)
    w = m.wrap("/very/long/path/without/spaces", 12)
    check("wrap-hard-cut-kept", w[0] == "/very/long/p", "got=%r" % w)
    check("wrap-no-trailing-space", all(x == x.rstrip() or not x.strip() for x in
                                         m.wrap("up to date   critical after 150m", 24)), "")

    # --- #36 a source-side prune of a pull relation has no source
    pj = {"section_kind": "prune", "direction": "pull", "scope": "u@h:hdd/ct", "other_end": "u@h:hdd/ct"}
    check("prune-has-target-only", m.job_src_dst(pj) == ("-", "u@h:hdd/ct"), "got=%r" % (m.job_src_dst(pj),))
    dj = {"section_kind": "dataset", "direction": "pull", "scope": "hdd/ct", "other_end": "u@h:hdd/ct"}
    check("pull-keeps-source", m.job_src_dst(dj) == ("u@h:hdd/ct", "hdd/ct"), "got=%r" % (m.job_src_dst(dj),))

    # --- #39 snapshot runs fold like prune; a copy does not
    rf = getattr(m, "run_folds", None) or (lambda it: m.run_is_prune(it))
    check("fold-local-snapshot", rf({"job": {"direction": "snapshot", "section_kind": "dataset"}, "task": "local snapshot"}), "")
    check("fold-remote-snapshot", rf({"job": {"direction": "snaponly", "section_kind": "snaponly"}, "task": "remote snapshot"}), "")
    check("copy-not-folded", not rf({"job": {"direction": "pull", "section_kind": "dataset"}, "task": "pull"}), "")

    # --- S7 before job-stats arrives the job panel says "reading", not "no runs"
    jrow = {"job": {"direction": "pull", "section_kind": "dataset", "scope": "hdd/ct", "other_end": "u@h:hdd/ct",
                    "schedule": "56 * * * *"}, "dir": "pull", "clabel": "x", "srow": None, "srows": []}
    d0 = snapshot(m); d0.stats = None
    p0 = m.job_panel_pairs(jrow, d0, 1700000000, ch)
    txt = " ".join(u"%s" % (v,) for _k, v in p0)
    check("panel-reading-before-stats", u"no runs" not in txt and u"brak przebiegów" not in txt, "pairs=%r" % txt[-160:])
    d1 = snapshot(m); d1.stats = {"jobs": [], "window_days": 7}
    p1 = m.job_panel_pairs(jrow, d1, 1700000000, ch)
    txt = " ".join(u"%s" % (v,) for _k, v in p1)
    check("panel-no-runs-after-stats", u"no runs" in txt or u"brak przebiegów" in txt, "pairs=%r" % txt[-160:])

    # --- S9 F1 help: the tail of a wrapped entry hangs at the description column and flows on
    hl = m.wrap_hanging(['  F2  Runs       job runs on one timeline, newest first: above the "now" line',
                         '                 upcoming ones (6 h), below it finished ones from 72 h (result, error).'], 76)
    check("help-hang-description", len(hl) > 1 and hl[1].startswith(" " * 17 + "line upcoming"), "got=%r" % hl)

    # --- S10 a replica run without its own snapshots shows the bytes the engine measured
    st0 = 1764268820  # 2025-11-27T18:40:20Z
    xrow = {"past": True, "at": st0 + 80, "start": st0, "end": st0 + 80, "label": "replica copy (r1)"}
    d2 = snapshot(m)
    d2.stats = {"xfers": [{"time": "2025-11-27T18:41:29Z", "bytes": 1000, "job": "h replica copy (r1)"},
                          {"time": "2025-11-27T18:41:33Z", "bytes": 24, "job": "h replica copy (r1)"},
                          {"time": "2025-11-27T18:41:35Z", "bytes": 7, "job": "h replica copy (other)"}], "snaps": []}
    got = m.replica_run_bytes(xrow, {"prefix": "-", "source": "hdd/backups"}, d2)
    check("replica-bytes-from-xfers", got == 1024, "got=%r" % got)
    d2.stats = {"xfers": [], "snaps": []}
    got = m.replica_run_bytes(xrow, {"prefix": "-", "source": "hdd/backups"}, d2)
    check("replica-no-xfers-dash", got is None, "got=%r" % got)

    # --- #40 F2 (Site-X 2026-11-26): one send line "(lp+ld)" for two datasets, source prunes "(lp)", "(ld)"
    pl = ['9 * * * * /r/zfs-job.sh "pve lsrc_hourly snapshot (lp+ld)" -- /r/zfs-snapshot-all.sh -r "rpool/data" "hdd/data" automated_hourly',
          '10 * * * * /r/zfs-job.sh "pve lsrc_hourly prune (lp)" -- /r/delsnaps.sh "rpool/data" "automated" -H24',
          '9 * * * * /r/zfs-job.sh "pve lsrc_hourly prune (ld)" -- /r/delsnaps.sh "hdd/data" "automated" -H24',
          '9 * * * * /r/zfs-job.sh "pve lsrc_hourly prune (ld)" -- /r/delsnaps.sh "rpool/data2" "automated" -H24']
    pj = {"section_kind": "dataset", "retain": "-H24", "tier": "lsrc_hourly", "scope": "rpool/data", "cron_lines": pl}
    got = m.own_inline_prunes(pj)
    check("merged-tag-own-prune", got == [pl[1]], "got=%r" % got)
    # control: the other dataset of the same tag, and a longer path with the same prefix, are not this job's
    got = m.own_inline_prunes(dict(pj, scope="hdd/data"))
    check("merged-tag-scope-only", got == [pl[2]], "got=%r" % got)

    # --- S8 key bar
    line, _marks = m.key_bar_parts("relacje", 100, m.screen_actions("relacje"))
    check("keybar-100-spaced", "2" not in line.split()[0] if line.split() else False, "line=%r" % line)


if __name__ == "__main__":
    main()
