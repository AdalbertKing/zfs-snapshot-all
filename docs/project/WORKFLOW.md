# Workflow V6.7 — one procedure for Owner, Implementer and Reviewer

## S0. One text

- This file is the whole procedure for **both** agents and the Owner. Each agent reads it, whole,
  at the start of a work cycle. `CLAUDE.md` and `AGENTS.md` add only how one role carries it out
  (commands, tools, delegation, its own sessions). History: `OWNER-DECISIONS.md`.
- `PROTOCOL.md` (headers, `reviewctl`, derivation, release tools and their exit codes) and
  `reviews/README.md` (file layout, finding template) are **reference**: syntax only, a rule of
  procedure found there is history (`docs/archive/PROTOCOL-HISTORY.md`). Product conventions and
  canon: `docs/CONVENTIONS.md`; the Implementer's method rules: `IMPLEMENTER-ERROR-LOG.md` §1.
- An agent's private memory holds current state only (hosts, versions, access). A rule found only
  there is written here, or in a file this one names, or dropped.
- A rule is changed **in place**. Nothing is appended as an amendment, and the story of an incident
  goes to the error log or the commit message, not here. CI refuses this file above 240 lines.
- The procedure changes at most once per release, in one Pull Request, unless the Owner orders it.
  A wanted change is one note `To: Claude` (S3), put to the Owner as one S8 question. Of two
  readings, the one with fewer steps that keeps S1 is right (noted in the mailbox, never asked).
- Terms: **ledger** = the review states `test/reviewctl.sh` derives from `main`; **mailbox** = the
  comments of issue #1383 (S3); **package** = one batch under one REV (S5); **code tree**: S6.

## S1. Not negotiable (product safety)

- No destruction of snapshots or data without its guards (GUID identity, ownership, bookmarks,
  Proxmox reservations). A destructive step is proved on real ZFS: it destroys what it should,
  and the old code shows the hole.
- Host-key checking, delegated-account isolation, Proxmox-reserved snapshots.
- Production: a plan plus the Owner's consent; hosts reached over VPN carry the Owner's standing
  consent for the changes a named package needs (2026-12-10, standing), never for a test with a lasting
  effect (error log R17). Lab: free, except what `.claude/settings.json` denies on every host
  (`crontab`, `zpool`, `zfs destroy`, also over ssh/plink). A change reaches every cluster host.
- Release: only on the Owner's explicit word for that version or stage (S7), from fresh `main`
  through `publish.sh` with its gates. Not from "check", silence or green CI.
- Rewriting public history, changing visibility, production rollout: each its own Owner word.
- Config, manifest, host and dataset names are data: never `eval`, never `source`.
- Backward compatibility of deployed configs and crontabs.
- No suite on the Windows box. `test/run.sh --bless` only after its diff was read as intended.

## S2. Who decides what

| Question | Decides | The others |
|---|---|---|
| What is built, priority, scope, a compatibility break | Owner, by naming the item (S4.3) | one line on the list, no question |
| How it is built, how a finding is fixed, which tests prove it (within S6) | Implementer | Reviewer names the broken contract, not the code to write |
| Whether submitted code breaks a contract: the verdict | Reviewer | Implementer may dispute once, with evidence |
| Accepting a residual risk, publishing, anything on production | Owner | one question with a recommendation (S8) |
| This procedure | Owner | mailbox note, applied once per release |

- Neither agent does the other's part. The Reviewer does not edit code, tests or responses. The
  Implementer does not edit a REV file, a verdict or a `risk-accepted:` line.
- **Contracts** a verdict judges against: S1, `docs/CONVENTIONS.md`, the design document the REV
  names, documented behaviour (`docs/en/REFERENCE.md`, `COMMANDS.md`). Release provenance, Owner
  authorisations, migration plans and process design are no findings: mailbox notes at most. The
  default fix is the smallest change that keeps the contracts, at the layer that owns the behaviour.
- **One writer:** a package's code is written by one Implementer session. Any other session
  reports (one line on the Owner's list, S4.3) and commits nothing to that package.
- A disagreement gets one exchange: a response (`reviewctl respond`) marks the finding `DISPUTED`
  with code, a test or a measurement; the next verdict answers it; still standing, it goes to S8.

## S3. One channel

- **State** is the ledger of `main`, which CI writes into issue #1383 on every change of `main`
  (row, whose move, action, submitted SHA); nothing else answers "whose move". It names the `main`
  SHA it came from; if `main` differs, read the newest `ledger` job on `main`, say it was stale.
- **A message that changes state is a file on `main`**, and each move is exactly one Pull Request:
  the Implementer's response file, the Reviewer's REV file, the Owner's decision line. A move is
  made when it is merged and #1383 shows the new row. Until then it is `PENDING-MERGE`.
- **Merging is nobody's errand.** The Implementer merges its own Pull Request on green (S6). One
  changing only reviewer-owned files (`docs/internal/reviews/REV-*.md`, `closures/`) is landed by
  the CI job `review-merge` (on any gate result): green lands the tested tree on the tested `main`
  or nothing; a red head gets one note `To: Reviewer`, a failed landing or issue refresh one `To:
  Claude` (once per PR and head). Nobody asks the Owner to merge or relay. `main` requires the
  checks of its ruleset (`GET rules/branches/main`); coverage is deliberately not one (2026-12-10).
- **Everything else is a mailbox note:** a comment on issue #1383 whose first line is
  `To: Reviewer|Claude|Owner -- ANSWER-NEEDED|FYI|INCOMPLETE`, at most 10 lines in all, answered
  there in the addressee's next cycle. A note changes no state and blocks nothing. A comment on a
  merged Pull Request is read by nobody. A submission merged for review gets one `To: Reviewer --
  ANSWER-NEEDED` note (REV, SHA); its verdict PR's note acknowledges it. An `ANSWER-NEEDED` or
  `INCOMPLETE` note stays an open order until a later note of a trusted account has the line
  `Ack <order link> <Pull Request link>`; one whose REV is since `APPROVED` or `RISK-ACCEPTED` is
  acked by the next cycle of either side, with the verdict's Pull Request as the link.
- **Stall watchdog** (hourly, and dispatched by the Implementer's cycle; S9): a move or open
  `ANSWER-NEEDED` order without progress for 2 h: two `STALL` notes, then one to the Owner.

## S4. The work cycle (what "sprawdź", "check", "dalej" or a schedule means)

1. Fetch `main`; read #1383 (table, SHA check of S3, open orders, **every page** of comments with
   `./test/gh-api.sh GET --all`, their number equal to the issue's `comments`), the
   `OWNER-DECISIONS.md` entries newer than your last cycle, then every open Pull Request: merge each
   reviewer-only one green on that head, diagnose a red or skipped one. Then the rows.
2. Resume first an `INCOMPLETE` checkpoint addressed to you: by its SHA, on its branch or PR (never
   a second one), reusing its evidence. Then every row of yours, oldest first, to the end of the move
   (merged, read back in #1383). **Before work on a REV**, write its checkpoint: `To: <you> --
   INCOMPLETE`, line 2 `<REV> <sha8> <phase>: <next step>`; edit it only on a phase change or stop.
3. No row of yours:
   - **Implementer:** finish what the Owner ordered, then **stop: the code is frozen.** Work
     starts only from an item the Owner named, a reproduced blocker (`OPEN -> Claude`), or a failure
     on a host in use. Anything else found, by whomever, is one line on the Owner's list
     (`docs/STAN.md`, section `Otwarte`): not fixed, not asked about, no package. Backlogs are
     lists, not orders. An unmerged verdict authorises no release.
   - **Reviewer:** nothing to review; say so with the `main` SHA read.
4. Answer the mailbox notes addressed to you.
5. A cycle **executes**; it ends in exactly one of: **DONE**, a fresh ledger shows no row of
   yours; **PENDING-MERGE**, your move's PR open with CI running (the next cycle finishes it; no
   second PR or verdict); **INCOMPLETE**, stopped before the move ends (budget, a limit, a failed
   tool): the checkpoint (S4.2) updated with the reason; or the one S8 question. Only GitHub shows
   the end (ledger, PR, Ack, CI), never a scheduler's "completed"; no Owner to-do.
   **Budget:** calls kept for the write and its read-back.
6. Report once, at the end: `System: Workflow V6.7 + PROTOCOL V4.4`, the outcome, one line per REV
   touched (`REV | SHA | state | whose move`, copied from its #1383 row read after your last merge,
   never from memory), evidence links, then `Owner: nothing needed` or the S8 question; no proposals.

## S5. A package: at most two moves when it is right

A package is one coherent batch of work with one REV (`REV-YYYYMMDD-Bnn`). Lane **D** (data) is a
change to an engine (`snapsend.sh`, `snapget.sh`, `delsnaps.sh`, `check-snap-age.sh`,
`lib-zfs-snap.sh`) or to identity, history and retention, selection and scheduling, permissions,
config as the only truth, or release behaviour; everything else is lane **Z**. Docs, this procedure
or the test tooling is no package: one Pull Request, merged on green, no REV. If it changes what
gates or proves (`reviewctl`, release gates, `tests.yml`, suite selection, the result cache, hooks,
permissions), it waits for one focused Reviewer check, asked by a mailbox note and answered in the
Pull Request; a gate or safety defect found there blocks the merge.

1. **Submit (Implementer), one Pull Request:** code, tests, CHANGELOG and the response file
   together. `reviewctl respond --implementation=<last code commit> --base=<start>` writes the
   headers (never by hand); the response commit sits on top. The merge is the submission
   (`IMPLEMENTED -> Reviewer`). Per finding or group: change, evidence (S6), remaining risk (naming
   a hole closes nothing: fixed, or one line on the Owner's list); a resubmission adds ≤ 40 lines.
2. **Verdict (Reviewer), one Pull Request, one verdict for the whole submitted SHA:** `APPROVED`
   or `CHANGES-REQUIRED` in the REV file. It lists every blocker known at that time.
   - A **BLOCKER** names the broken contract and carries a reproduction that fails on the
     submitted SHA (a test, a script, lab commands, a CI result), or names an impacted suite with
     no result for this code tree (S6). Where running it would be unsafe (a destructive or security
     contract), the exact code path with its inputs is enough. A Reviewer that cannot execute
     writes it runnable as is; the Implementer runs it first and answers one that passes on the
     submitted SHA `DISPUTED`, with its output. A preventable loss of recovery state is a
     blocker; an unavoidable platform race is not.
   - A **NOTE** is anything else: a counterexample in prose, wording, style, a suggestion. Notes
     never change the verdict. The Implementer answers each in one line (done, backlog, or no),
     in its next response or, after an approval, in one mailbox note.
   - Each blocker names its **class** (the kind of defect, in a few words). A blocker in a class
     this REV already rejected once says "class repeated": that is what stops the code below.
   - A verdict without a blocker is `APPROVED`. **`APPROVED` ends the thread**; there is no
     closure step. `RISK-ACCEPTED` ends it too.
3. **If rejected (Implementer), one Pull Request:** the fix for the whole **class** of each
   blocker, the Reviewer's reproduction kept as the regression, the response delta. Then step 2 on
   the delta: a new blocker in untouched code needs a failing reproduction, marked missed before.

**Convergence.** A class rejected once gets one fix round. Rejected again ("class repeated"), the
code stops: the Implementer submits a design of at most 20 lines (invariant plus path map) with
`reviewctl design REV --design=<commit>`, the Reviewer rules with `reviewctl design-ruling REV
--ruling=ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED --design=<commit>`, and one more code round follows
the accepted design. After that, in the same class, a repair inside the contract with a failing
reproduction is an ordinary fix; a residual the platform cannot close (two calls of a name-based
CLI such as `zfs`, an ssh 255) or a trade of one safety property for another is **one** S8
question; acceptance is the line `<!-- risk-accepted: REV-... <sha> -->` in `OWNER-DECISIONS.md`,
on the Owner's word only, plus one backlog line. A reproduced S1 violation is fixed, never risked.

**Lane D, before the code.** The response carries a path map of at most 15 lines:
(1) every path by which data or snapshots reach what the change reads, destroys or overwrites;
(2) who else creates objects of that kind or name (another run or host, pvesr, vzdump, quiesce,
a rotated disk with the same pool name); (3) what if the state changes between the read and the
act; (4) rc != 0, an empty answer, a partial answer; (5) for a ZFS mutation addressed by name, the
atomicity boundary: identity, durable intent, act, postcondition, crash and ssh-255 ambiguity;
(6) a destructive step on one link: the other link sharing its pairing survives it. Before
submitting, a fresh-context agent gets only the diff, the path map and the contract, and looks for
a small executable counterexample per risky path. The Reviewer challenges the boundary in the
**first** verdict.

## S6. Tests: one definition of green

Evidence belongs to a **code tree**, not to a commit: the tree without the docs and Markdown
that no suite reads (`test/code-tree.sh`; a docs path the graph maps to a suite counts as code).
A suite result for a code tree is produced once, at release too; the gates rerun on every push.

**Green for a Pull Request head** is both of:

1. the CI gates: every job a push starts (syntax, graph, ledger, coverage, release, awk;
   `review-merge` does not wait for coverage: a verdict never waits on an implementer's gap);
2. every suite `test/impact.sh` selects for `origin/main...<head>`, run once on the final code tree:
   - those CI can run: the matrix of `tests.yml` on the Pull Request (its `pull_request` run, or
     a dispatch on the head branch), impacted suites only (all when the graph or the CI
     plumbing changed); its summary names candidate, base, code tree, what ran, what the lab owes;
   - those it cannot (root, real ZFS): `./test/remote-battery.sh <head> origin/main` (rc 0; rc 3
     = `remote` owed: run `test/remote/run.sh` by hand, its result line in the PR body);
   - a diff that selects no suite is green on the gates alone: no dispatch, no battery.

- **During a round:** the cut-out case first, then only the edited sections (`remote-suite.sh
  <suite> <ref> only=<word>`); the whole selection once, on the final head. A failure the diff does
  not reach is settled by that run, never by a rerun. `SLOW` (over 600 s) is a defect to measure.
- **Negative control:** the new test against the old code, in the cheapest form that shows the
  failure; one line: old SHA, case, the failure seen. Lane D destructive steps: on real ZFS.
- **Evidence is what the tools print:** the run URL and the battery's last line (candidate and
  base named) in the Pull Request body, plus the negative-control line. A failed selection is never
  "nothing owed" (the lab then runs `--all`). What did not run is `MANUAL / NOT RUN` with the reason.
- **The Reviewer** reads that evidence; it runs no suite and asks for no rerun, but may run a small
  isolated counterexample. "Not independently verified" is not a finding. Missing evidence blocks
  only as a named impacted suite with no result, or a named `MANUAL / NOT RUN` item S1 requires.
- **GUI:** the screens a change affects are proved live (tmux on a lab collector, the operator's
  path, as an indecisive admin); a stubbed screen proves nothing; approved packages are not re-walked.
- **Zero failures.** A known failure is fixed in the package or expected-fail with a backlog number.
- A job that died **before any test ran** (image pull, network: its log shows it) is re-run once,
  named in one PR line. So is a lab run spoiled by another run on the same host, the overlap named
  (Owner 2026-12-16). Failing again, or after a test started for any other reason, it is red.
  Suites that run as the lab user `tester` run one at a time per host.

## S7. Release

1. A release carries the approved packages since the last published release. Its CHANGELOG,
   operator docs (`docs/pl` and `docs/en` together) and `docs/STAN.md` lines ride in the package
   Pull Request, under its verdict. The release Pull Request only moves `[Unreleased]` under the
   version heading and adds the Owner's word line: no second review; a later wording fix is docs.
2. **The Owner's word** names a version ("publikuj 1.0.35") or a stage, may be given in advance and
   holds, for an unchanged scope, until used or revoked; quoted in `OWNER-DECISIONS.md`. **Standing
   word** (2026-12-09, confirmed 2026-12-10, 2026-12-12): a package's `APPROVED` is the word for its
   version; it resumes no paused scheduled task of either agent. Without a word: ask once, stop.
3. With the word, every REV in the range `APPROVED`, `RISK-ACCEPTED` or (older) `CLOSED`, and
   `main` green (after a `review-merge` landing: `main`'s tree is the tree that job's run tested,
   never a newer unrelated `main`): `release/coverage-preflight.sh . origin/main` before the
   release PR, then `release/publish-via-pve9.sh` (review and coverage gates, name scrub,
   freshness; exit codes: `PROTOCOL.md`). Public is only `zfsbackup`; no other public link unasked.
4. Lab hosts update at once; production follows its update cron. The host read-back goes into
   `docs/STAN.md` with the next package.

## S8. Questions to the Owner

Only these: the publish word (once per version or stage); an action on production; a risk
acceptance or a dispute left after S2/S5; a change of priority, scope or compatibility; the
collected procedure notes, at most once per release. A question is one message: the decision
needed, **one** recommendation, the options, and what happens meanwhile. It never stops other
work. Routing, merges, repairs, test selection and readings of this file are never asked. To the
Owner: Polish, "ty", plain words, few things at once, a fact with its source and the unverified
said so; a brake ("stop", "hamuj") stops the work; a wall is said at once (known, unknown, two ways).

## S9. Keeping it this way

- A written rule broken twice becomes a mechanism that refuses the wrong action in seconds: a
  hook in `.claude/hooks/`, a preflight in the tool, a CI check. It gets a regression test.
- In force: ledger, issue writer, watchdog (`test/reviewctl.sh`, `test/ledger-issue.sh`,
  `test/review-watchdog.sh`, `ledger-issue.yml`), `test/review-merge.sh`, `test/ci-suites.sh`, the
  lab battery, `test/code-tree.sh`, release gates, the line cap, and the suites and merge-on-green
  hooks (local Claude sessions only; elsewhere their rule binds as text, CI as the backstop).
