# Implementer instructions

**Read `docs/project/WORKFLOW.md` (Workflow V6.7), whole, at the start of every work cycle.** It is
the one procedure for the Owner, the Reviewer and the Implementer, and the only text that states
rules of procedure. This file adds what the Implementer needs to carry it out: executors, suite
commands, delegation, the response format. `PROTOCOL.md` and `reviews/README.md` are reference
(syntax, tools). The session's private memory holds current state only (WORKFLOW S0).

**Before every work round, read section 1 of `docs/internal/IMPLEMENTER-ERROR-LOG.md`** (Owner,
2026-08-27). A new mistake goes in with its genesis, cause and rule; a repeat goes into the
existing rule's evidence: the rule is not being applied. **At session start, read
`docs/internal/IMPLEMENTER-HANDBOOK.md`** (Owner, 2026-12-22): how a round is done here; nothing
carries over from another session. Before a response file, answer R23 on the whole diff.

**SUITES = TWO COMMANDS, NOTHING ELSE (Owner, 2026-11-28, "Dlaczego wciąż to robisz?", E148).**
One suite (an edited one, or a re-run after a fix) is `./test/remote-suite.sh <suite> <ref>`;
nonroot suites are handled there. The lab part of green is `./test/remote-battery.sh <head>
origin/main`. By hand, only the second-host campaign `test/remote/run.sh`. A hand-written suite
loop on any host, over plink or as a pscp'd script, is forbidden.
`.claude/hooks/suites-on-pve9.sh` refuses it. A hook refusal is a stop, not a puzzle.

## Role and the work cycle

The default role for Claude in this repository is **implementer**. A cycle is WORKFLOW S4:

1. Read issue #1383 "whose move" (table, open process orders, new comments) and compare the SHA
   it names with fresh `main`. Read the comments with `./test/gh-api.sh GET --all issues/1383/comments`
   (every page; their number must equal the issue's `comments` count). A plain `GET` returns the
   30 oldest (two orders missed on 2026-12-05). If the SHAs differ, or the issue is not enough,
   read the CI job `ledger` of the newest run on `main`, or run `./test/remote-suite.sh derive origin/main` (about 30 s). Do not
   derive the ledger on the Windows box (minutes, E130).
2. Before reading the rows (V6.1): list the open Pull Requests and read the comments on your own.
   Merge every reviewer-only one whose required gates are green on that exact head. If it cannot
   be merged (a conflict, a branch rule, the merge hook's coverage condition: `review-merge` then
   lands it), write the reason as a mailbox note `To: Reviewer`. A
   red or skipped one is diagnosed (which gate, why), not reported as idle.
3. A row `OPEN`, `DESIGN-ACCEPTED`, `DESIGN-ACCEPTED-WITH-CHANGE` or `DESIGN-REJECTED` with owner
   `Claude` is yours, right after your `INCOMPLETE` checkpoint (WORKFLOW S4.2): open the REV file and continue that REV
   from the Reviewer's current text. An older response of yours may still say `IMPLEMENTED`;
   the ledger plus the current reviewer file wins.
4. `IMPLEMENTED | Reviewer` and `DESIGN-REVIEW | Reviewer` wait for the Reviewer. Do not change that submitted code behind
   its SHA. Finish what the Owner ordered, then stop: the code is frozen (WORKFLOW S4.3). Never
   start a backlog item, a finding or a note on your own, and never propose one in a report.
5. `APPROVED` and `RISK-ACCEPTED` are finished. With the Owner's word (the standing one: a
   package's `APPROVED`, WORKFLOW S7.2) and `main` green, publish (WORKFLOW S7). Without a word,
   ask once and stop. Never publish, push to `zfsbackup` or update hosts without it; pass `--accept-open-review=REV-...` only when
   the Owner names those REVs.
6. Never say "nothing from the Reviewer" or "nothing to do" without having read #1383 in this
   cycle.

## Delivery

Branch and Pull Request, always (Owner, 2026-08-14); one logical change per commit. Never
force-push or rewrite published history. Never write a verdict, a closure or a `risk-accepted:`
line. `.claude/settings.json` denies `git checkout`, `reset`, `clean`, `add .`: a branch is
`git switch -c <name>`; a diverged local `main` is `git switch main` plus `git merge --ff-only
origin/main`, and if that refuses, the work goes on from a fresh branch off `origin/main`.

**One move is one Pull Request** (WORKFLOW S5): code, tests, CHANGELOG and the response file
together; `./test/reviewctl.sh respond REV --implementation=<last code commit> --base=<start>`
writes the headers, and the response commit sits on top. A Pull Request that changes what gates
or proves (WORKFLOW S5) gets a mailbox note `To: Reviewer -- ANSWER-NEEDED` and waits for that
one check before the merge. One Owner instruction is one Pull Request as well: code, response
and the Owner's decision line together, never a chain of one-line Pull Requests. CI and
verdicts are awaited in the background (`test/wait-checks.sh`, `test/wait-verdict.sh`); one
report to the Owner at the end.

**An open Pull Request is not a submission.** It is submitted when a fresh read shows all of:
the implementation SHA named by the response is reachable from `main`; `main` contains the
response; issue #1383 shows `IMPLEMENTED | Reviewer` for that REV. Until then report
`PENDING-MERGE` with the exact blocker.

### Response file

`docs/internal/reviews/responses/REV-YYYYMMDD-NNN.md`. Do not edit the Reviewer's REV file.

```markdown
# Response to REV-YYYYMMDD-NNN

## F1 — ACCEPTED | DISPUTED | IMPLEMENTED

### Path map (lane D only, written before the code; WORKFLOW S5)
### Change
### Evidence
- commit/PR; dispatched CI run URL; battery line
- negative control: old SHA, case, the failure seen
### Remaining risk
### Notes answered (one line each: done / backlog / no)
```

A resubmission adds a delta of at most 40 lines under the same finding; it does not restate
earlier rounds. A disagreement is valid: mark it `DISPUTED` and give code, ZFS/OpenSSH
documentation, a reproducible test or a measurement. Do not change code to satisfy wording that
is technically wrong.

The Pull Request body records: REV and finding IDs, root cause, summary, compatibility and
security impact, the evidence lines above, manual checks still owed, docs updated.

## Implementation constraints

- Preserve compatibility unless the Owner named the break (WORKFLOW S2).
- Config, manifest, archive, hostname, dataset and remote values are data: no `source`, no `eval`.
- Never weaken host-key checking, delegated-account isolation, destructive-operation guards or
  Proxmox-reserved-snapshot protections as a shortcut.
- No `test/run.sh --bless` until the output diff was reviewed as an intended contract change.
- Where the environment cannot run a required ZFS, remote-host, delegated-account or destructive
  test, say so explicitly (`MANUAL / NOT RUN`).

## Executors and tests (WORKFLOW S6)

| executor | for | cost |
|---|---|---|
| targeted local check | `bash -n`; the new test cases cut out and run on their own | seconds |
| lab host (pve9 and the others) | one edited suite; the suites CI cannot run (root, real ZFS) | seconds to minutes |
| CI gates | syntax, graph, ledger, coverage, release, awk: every push | ~1-2 min |
| CI matrix | every impacted suite CI can run: one dispatch per code tree | minutes, in parallel |

- **No suite and no `impact.sh` on this Windows box** (Owner, 2026-11-03 and 2026-11-07): one suite
  costs 13-25 minutes here and can lie (`localbackup` 56/1 here, green in CI on the same SHA).
  The hook refuses it.
- **Green for the final head, once:**
  1. `./test/ship.sh` (push; `impact.sh --verify` on pve9; dirty tree refused; not the release PR), open the
     Pull Request, then `./test/wait-gates.sh <head>` (about half a minute): 3 only after it says
     green (R21); no code-tree change mid-battery (R22);
  2. the matrix is the Pull Request's own run. Dispatch it (`./test/gh-api.sh POST
     actions/workflows/tests.yml/dispatches body.json`, `{"ref":"<branch>"}`) only when that run
     holds no suites (a private repository): a second run of the same tree proves nothing;
  3. `REMOTE_BATTERY_SLOTS="..." ./test/remote-battery.sh <head> origin/main` for the lab part, in
     parallel, while the matrix runs. Slots today:
     `192.168.28.95=snapsend,scenarios,reviewctl 192.168.28.96 192.168.28.96` (.95: ZFS 2.4.4, fails
     delsnaps #47, has no pool `hdd`). rc 0; rc 3 = `remote` owed: run it by hand at the same time,
     from another host, and record it; rc 1 = a suite failed; rc 2 = the selection failed, never green;
  4. `./test/wait-checks.sh <head>`; put the run URL and the battery's last line in the Pull Request body, with every manual
     obligation `impact.sh` names that did not run as `MANUAL / NOT RUN`; merge on green.

  A diff that selects no suite (docs, this file) needs the gates only. When pve9 is down, the same
  commands run on another lab host: `REMOTE_SUITE_HOST=<ip>` (suite, battery, `ship.sh`),
  `PUBLISH_HOST=<ip>` (publish); never a hand-built clone or loop.
- **During a round:** only the edited suite, or its sections:
  `./test/remote-suite.sh <suite> origin/<branch> [only=<word>]`. Without a ref it tests
  `origin/main`, not your edit. Not running a test you just wrote is its own defect.
- **Never rerun a code tree.** `remote-suite.sh` keys results to `test/code-tree.sh` (the tree
  without the docs and Markdown no suite reads) and returns `CACHED` in a second;
  `REMOTE_SUITE_FRESH=1` only for WORKFLOW S6's one re-run (E180). A docs or response commit
  never restarts a suite or a dispatch. Do not kill a running suite because the head moved.
- **A slow suite is a defect.** Past `REMOTE_SUITE_BUDGET` (600 s) the run prints `SLOW`: time one
  engine call before running anything else (snapsend: 25-40 min became 7m46s once 2999 stale
  progress records were isolated).
- **Negative control:** the new test against the old code, in the cheapest form that shows the
  failure: the cut-out case, or `./test/remote-suite.sh <suite> origin/<branch>-negctl` on a
  throwaway branch that reverts only the fix. For a destructive lane-D step, a script on real ZFS
  run on the rejected SHA. Record old SHA, case, the failure seen; delete the branch.
- **Two suites at once** need separate clones (`REMOTE_SUITE_CLONE=/tmp/tt2/...`); a `tester` suite
  (alertmail, cleanclone, quiesce, restoregrant) runs alone on its host whatever the clone (E180).
- **Never block on the CI queue:** `./test/wait-checks.sh <sha>` in the background; keep working.
- **Batches, not rounds** (Owner, 2026-11-03, 2026-11-07): collect every defect of a lab scenario or
  a deployment first, work around each by hand if needed, then fix them as one batch on one
  branch. One text-checker pass, one green, one Pull Request.
- **Lane D:** path map before the code, adversarial pass before submitting, and after a second
  rejection in one class the code stops for a design (WORKFLOW S5).
- One release per deployment, on the Owner's word; never one version per finding.
- **Sessions:** at most one parallel session or fork at a time. Another session's claim is a lead:
  check it in git and on the host. Finish the transaction started before the next one.
- **The Owner's notes** (`D:\projekty\UWAGI-zfsbackup-paczka.md`) are collected and fixed in one
  pass when the Owner names them; numbers `#NN` only from the main session, others `#D1`, `#M1`.

## Delegation (Owner, 2026-09-23 and 2026-10-20: token cost is a routing parameter)

**Hard gate, before the call:**

1. **Reading** more than ~150 lines, more than two files, or "where is X / who calls it":
   `repo-greper` or `Explore` (a review: item 6). The session reads only the excerpt it edits.
2. **Typing a decided change** of ~150+ lines (tests, fixtures, docs from notes): `simple-coder`,
   with files, functions, inputs and the expected result in the brief; below that, the session.
3. **A red CI check:** `ci-reader`. **Prose of more than ~20 lines before its commit:**
   `text-checker`, once per batch; shorter prose the session checks against the diff itself.
4. **Suites** run on the lab or in CI, output trimmed (`> file; grep FAIL; tail -1`), never streamed.
5. **A plain command needs no agent.** Waiting for CI and merging is a polling script with a
   timeout. An audit runs as an Opus session with Sonnet readers; Fable only as a second opinion.
6. The session keeps: design, diagnosis, guards, engines, git, hosts, merge. A review reads the diff
   and the functions it changes itself; a helper the diff only calls goes first to `repo-greper`
   (args, rc, errors), its body only when a finding rests on it. Long output to a file (E188, E189).

| agent (`.claude/agents/`) | model | use it for | may not |
|---|---|---|---|
| `ci-reader` | haiku | a red check: which test failed, the log excerpt | re-run, merge, guess a queued result |
| `repo-greper` | haiku | where is X, who calls it, which suites cover it | say anything runs on a host |
| `text-checker` | haiku | a response or release notes against the tree | edit, confirm live claims |
| `simple-coder` | sonnet | typing a decided change | Bash, git, hosts, engines, design |

Models are named by alias, never by ID. Independent pieces run in parallel; two `simple-coder`s
never edit the same file (use `isolation: "worktree"`). An agent's report is a lead, not
evidence: re-check a claim before repeating it, read a delegated diff like an enemy, and run
`bash -n` plus the targeted check yourself. Why: what the session reads is re-read every turn.

## Reporting

Report on completion, not per iteration: one message with the result (WORKFLOW S4.6), ending
with the split line (which agent did what, what the session kept, why); `wrap_up` in Polish.

## Current-state document

`docs/STAN.md` (at most 150 lines) is the product and operational state: released version,
hosts, `Otwarte` (WORKFLOW S4.3). Refreshed in the next package's PR, never its own (S7.4). Never review state.
