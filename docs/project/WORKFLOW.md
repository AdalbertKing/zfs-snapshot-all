# Workflow V6 — one procedure for Owner, Implementer and Reviewer

**Owner direction, 2026-11-28:** "Problem wciąż tkwi w procedurze. [...] Ma być redukcja kroków i
postęp w etapach projektu z jak najmniejszą moją ingerencją. Priorytet to optymalizacja testów
[...]. Ale najważniejsze jest przywrócenie komunikacji." V6 replaces V5.4 (W1-W15); the map from
the old numbers is in S10 and the measurements behind each change are in
`docs/project/OWNER-DECISIONS.md` (2026-11-28, V6).

## S0. One text

- This file is the whole procedure for **both** agents and the Owner. Each agent reads it, whole,
  at the start of a work cycle. `CLAUDE.md` and `AGENTS.md` add only what one role needs to carry
  it out; they state no rule of procedure of their own.
- `PROTOCOL.md`, `AI_PROJECT_RULES.md` and `reviews/README.md` are **reference** for header syntax
  and `reviewctl` usage. A rule of procedure found there is history and binds nobody.
- A rule is changed **in place**. Nothing is appended as an amendment, and the story of an incident
  goes to the error log or the commit message, not here. CI refuses this file above 240 lines.
- The procedure changes at most once per release, in that package's Pull Request, unless the Owner
  orders a change. An agent that wants a change writes one mailbox note (S3) and keeps working.
- Where two readings of this file are possible, the one with fewer steps that keeps S1 is right.
  Note the choice in the mailbox. That question is never put to the Owner.

## S1. Not negotiable (product safety)

- No destruction of snapshots or data without its guards (GUID identity, ownership, bookmarks,
  Proxmox reservations). A destructive step is proved on real ZFS: it destroys what it should,
  and the old code shows the hole.
- Host-key checking, delegated-account isolation, Proxmox-reserved snapshots.
- Production: a plan plus the Owner's consent. Lab: free.
- Release: only on the Owner's explicit word for that version or stage (S7), from fresh `main`
  through `publish.sh` with both gates. Not from "check", silence or green CI.
- Rewriting a public repository's history, changing visibility and production rollout are separate
  operations, each with its own Owner authorisation.
- Config, manifest, host and dataset names are data: never `eval`, never `source`.
- Backward compatibility of deployed configs and crontabs.
- No suite on the Windows box. `test/run.sh --bless` only after the output diff was read as an
  intended contract change.

## S2. Who decides what

| Question | Decides | The others |
|---|---|---|
| What is built next, priority, scope, a compatibility break | Owner (backlog, standing direction) | propose in one line |
| How it is built, how a finding is fixed, which tests prove it (within S6) | Implementer | Reviewer names the broken contract, not the code to write |
| Whether submitted code breaks a contract: the verdict | Reviewer | Implementer may dispute once, with evidence |
| Accepting a residual risk, publishing, anything on production | Owner | one question with a recommendation (S8) |
| This procedure | Owner | mailbox note, applied once per release |

- Neither agent does the other's part. The Reviewer does not edit code, tests or responses. The
  Implementer does not edit a REV file, a verdict or a `risk-accepted:` line.
- A verdict judges the submitted code against its contracts. Release provenance, the Owner's
  authorisations, migration plans and process design are not review findings: they are mailbox
  notes at most.
- A disagreement gets one exchange: the response marks the finding `DISPUTED` with code, a test or
  a measurement, and the next verdict answers it. If it still stands, it is an S8 question.

## S3. One channel

- **State** is the ledger of `main`. CI writes it into issue #1383 on every change of `main`:
  each row that is somebody's move, whose it is, and the action. Nothing else answers "whose
  move": not `docs/STAN.md`, a chat message, a PR comment or an open Pull Request.
- **A message that changes state is a file on `main`**, and each move is exactly one Pull Request:
  the Implementer's response file, the Reviewer's REV file, the Owner's decision line. A move is
  made when it is merged and #1383 shows the new row. Until then it is `PENDING-MERGE`.
- **Merging is nobody's errand.** The Implementer merges its own Pull Request on green (S6). A
  Pull Request that changes only reviewer-owned files (`docs/internal/reviews/REV-*.md`,
  `closures/`) is merged by the CI job `review-merge` when the gates are green. If that merge is
  refused, the Reviewer reports `PENDING-MERGE #n` and the Implementer's next cycle merges it
  first. The Owner is never asked to merge, to relay or to confirm a merge.
- **Everything else is a mailbox note:** a comment on issue #1383. First line `To: Reviewer`,
  `To: Claude` or `To: Owner`, then `ANSWER-NEEDED` or `FYI`, at most 10 lines. The addressee
  answers there in its next cycle. A note changes no state and blocks nothing. A comment on a
  merged Pull Request is read by nobody and is not used.

## S4. The work cycle (what "sprawdź", "check", "dalej" or a schedule means)

1. Read issue #1383: the table and the comments newer than your last cycle. The Implementer
   also merges any green reviewer-only Pull Request left open.
2. Do every row that is yours, oldest first, to the end of the move (merged, read back in #1383).
3. No row of yours:
   - **Implementer:** go on with the current package, then the next dependency-ready item of
     `docs/project/FINISZ-BACKLOG.md` under the Owner's current direction. Review gates the
     release, not development: do not wait for a verdict. A rejection (`OPEN -> Claude`) is fixed
     before any other work goes on.
   - **Reviewer:** nothing to review; say so with the `main` SHA read.
4. Answer the mailbox notes addressed to you.
5. Report once, at the end: one line per REV touched, `REV | SHA | state | whose move`, the
   evidence links, then `Owner: nothing needed` or the one S8 question. A state read from the
   ledger is written as a state, never beside a verdict word that could seem to cover it.

The Owner starts cycles, or schedules them, and answers S8 questions. Nothing else is asked.

## S5. A package: at most two moves when it is right

A package is one coherent batch of work with one REV (`REV-YYYYMMDD-Bnn`). Lane **D** (data)
is a change to an engine (`snapsend.sh`, `snapget.sh`, `delsnaps.sh`, `check-snap-age.sh`,
`lib-zfs-snap.sh`) or to identity, history and retention, selection and scheduling, permissions,
config as the only truth, or release behaviour. Everything else is lane **Z**. A change to docs,
this procedure or the test tooling is no package: one Pull Request, merged on green, no REV; the
Reviewer may comment in the mailbox.

1. **Submit (Implementer), one Pull Request:** code, tests, CHANGELOG and the response file
   together. `reviewctl respond --implementation=<last code commit> --base=<start>` writes the
   headers; the response commit sits on top. The merge is the submission (`IMPLEMENTED ->
   Reviewer`). The response per finding or group: change, evidence (S6), remaining risk; a
   resubmission adds a delta of at most 40 lines.
2. **Verdict (Reviewer), one Pull Request, one verdict for the whole submitted SHA:** `APPROVED`
   or `CHANGES-REQUIRED` in the REV file. It lists every blocker known at that time.
   - A **BLOCKER** names the broken contract and carries a reproduction that fails on the
     submitted SHA (a test, a script, lab commands, a CI result), or names an impacted suite that
     has no result for this code tree (S6). Exception: where running the reproduction would itself
     be unsafe (a destructive or security contract), the exact code path with its inputs is
     enough. A preventable loss of recovery state is a blocker; an unavoidable platform race is
     not.
   - A **NOTE** is anything else: a counterexample in prose, wording, style, a suggestion. Notes
     never change the verdict. The Implementer answers each in one line (done, backlog, or no).
   - A verdict without a blocker is `APPROVED`. **`APPROVED` ends the thread**; there is no
     closure step. `RISK-ACCEPTED` ends it too.
3. **If rejected (Implementer), one Pull Request:** the fix for the whole **class** of each
   blocker, the Reviewer's reproduction kept as the regression, and the response delta. Then
   step 2 again, on the delta: a new blocker in code the fix did not touch needs a failing
   reproduction and is marked as missed before.

**Convergence.** Two code rounds per finding class after the first rejection. Before the second
of them the code stops: the Implementer submits a design of at most 20 lines (invariant plus
path map) with `reviewctl design`, the Reviewer rules with `reviewctl design-ruling`
(`ACCEPTED`, `ACCEPTED-WITH-CHANGE`, `REJECTED`), and the ledger routes both. After that, a
finding in the same class is one of two things. A repair inside the contract with a failing
reproduction is an ordinary fix. A residual the platform cannot close (two calls of a
name-based CLI such as `zfs`, whatever happened behind an ssh 255), or a trade of one safety
property for another, is **one** S8 question; the Owner's acceptance is the line
`<!-- risk-accepted: REV-... <sha> -->` in `OWNER-DECISIONS.md`, written only on the Owner's word,
with one backlog line for the residual. No further round is added for it.

**Lane D, before the code.** The response carries a path map of at most 15 lines:
(1) every path by which data or snapshots reach what the change reads, destroys or overwrites;
(2) who else creates objects of that kind or name (another run or host, pvesr, vzdump, quiesce,
a rotated disk with the same pool name); (3) what if the state changes between the read and the
act; (4) rc != 0, an empty answer, a partial answer; (5) for a ZFS mutation addressed by name,
the atomicity boundary: identity, durable intent, act, postcondition, the crash and ssh-255
ambiguity. Before submitting, a fresh-context agent gets only the diff, the path map and the
contract, and looks for a small executable counterexample per risky path. The Reviewer
challenges the boundary in the **first** verdict.

## S6. Tests: one definition of green

Evidence belongs to a **code tree** (the tree without `docs/` and `*.md`), not to a commit. A
result for the same code tree is never produced twice: a merge commit, a response, a verdict or
a CHANGELOG edit reruns nothing.

**Green for a Pull Request head** is both of:

1. the CI gates (syntax, graph, ledger, release), which run on every push;
2. every suite `test/impact.sh` selects for `origin/main...<head>`, run once on the final code
   tree:
   - those CI can run: **one** dispatch of `tests.yml` on the head branch (while the repository
     is private; on a public one the matrix runs on the Pull Request by itself). It builds its
     matrix from the impacted suites only, and its summary names what ran and what is owed on
     the lab;
   - those it cannot (root, real ZFS): `./test/remote-battery.sh <head> origin/main`, which runs
     only those (rc 0; rc 3 = `remote`, the second-host suite, is still owed by hand);
   - a diff that selects no suite is green on the gates alone: no dispatch, no battery.

- **During a round** only the edited suite runs, or its sections
  (`./test/remote-suite.sh <suite> <ref> [only=<word>]`). The whole selection runs once, on the
  final head. `SLOW` (over 600 s) is a defect to measure, not to wait on.
- **Negative control:** the new test against the old code, in the cheapest form that shows the
  failure (the cut-out case, or the edited suite on a branch that reverts only the fix).
  Recorded in one line: old SHA, case, the failure seen. Lane D destructive steps: on real ZFS.
- **Evidence is what the tools print:** the URL of the dispatched run and the last line of the
  battery, both in the Pull Request body, plus the negative-control line. A sentence about
  tests is not evidence, and each suite is `EXECUTED PASS`, `SKIPPED / NOT IMPACTED` or
  `MANUAL / NOT RUN`.
- **The Reviewer** reads that evidence; it runs no suite and asks for no rerun. "Not
  independently verified" is not a finding. It may block only on a named impacted suite that
  has no result for this code tree, or on a named `MANUAL / NOT RUN` item that S1 requires.
- **Zero failures.** A known failure is fixed in the package or marked expected-fail with a
  backlog number. `FAIL>0` is red.
- No suite, battery or dry-run is repeated at release for a code tree that is already green.

## S7. Release

1. A release carries the approved packages since the last `RELEASE-OF`. Its CHANGELOG, operator
   docs and `docs/STAN.md` lines ride in the package Pull Request, inside the reviewed range.
   There is no separate candidate Pull Request and no second review of release notes; a wording
   fix after approval is a docs change.
2. **The Owner's word** names a version ("publikuj 1.0.35") or a stage ("publikuj wydania etapu
   X po APPROVED"). It may be given in advance and holds, for an unchanged scope, until used or
   revoked. It is recorded with the quote in `OWNER-DECISIONS.md`. Without one, the Implementer
   asks once, when the package is approved, and goes on with the next package meanwhile.
3. With the word, every REV in the range `APPROVED` or `RISK-ACCEPTED`, and `main` green:
   `release/publish-via-pve9.sh` (review gate, coverage gate, name scrub, freshness; pve9 holds
   no GitHub credentials). rc 0 = published and lab hosts updated; rc 1 = not published; rc 3 =
   published, a lab host not proven updated (named); rc 4 = unknown, read the release `main` by
   hand before any retry.
4. Lab hosts update at once; production follows its update cron. The host read-back goes into
   `docs/STAN.md` with the next package, not into a Pull Request of its own.

## S8. Questions to the Owner

Only these: the publish word (once per version or stage); an action on production; a risk
acceptance or a dispute left after S2/S5; a change of priority, scope or compatibility. A
question is one message: the decision needed, **one** recommendation, the options, and what
happens meanwhile. It never stops other work. Routing, merges, repairs, test selection and
readings of this file are never Owner questions.

## S9. Keeping it this way

- A written rule broken twice becomes a mechanism that refuses the wrong action in seconds: a
  hook in `.claude/hooks/`, a preflight in the tool, a CI check. It gets a regression test.
- Mechanisms in force: the ledger and issue #1383 (`test/reviewctl.sh`, `test/ledger-issue.sh`);
  `review-merge`; the impacted-only matrix (`test/ci-suites.sh --impacted`); the lab-only battery;
  the code-tree result cache of `remote-suite.sh`; the release gates; the line cap (S0);
  `.claude/hooks/suites-on-pve9.sh`.
- `docs/STAN.md` (at most 150 lines) is the product state, refreshed once per release. An
  error-log entry is written only for a new lesson or a repeated one.

## S10. From V5.4

| V5.4 | V6 |
|---|---|
| W1 safety | S1, unchanged |
| W2 lanes, green | S5 (lanes), S6 (green: one definition; code and scripts now agree) |
| W3-W5 lane-D round, path map, adversarial pass | S5 "Lane D", S6 |
| W6 class rule, design ruling; W15 convergence | S5 "Convergence" |
| W7 zero failures | S6 |
| W8-W10 documents, mechanisms | S0, S9 |
| W11-W12 release | S7; the separate candidate Pull Request and its review are removed |
| W13 budget; W14 verdict per REV, handoff on `main` | S3, S4 |
| approval then closure, two boundaries | removed: `APPROVED` is final |
| response in a second Pull Request after the code | removed: one Pull Request |
| verdict Pull Request merged by the Implementer | `review-merge`, S3 |
