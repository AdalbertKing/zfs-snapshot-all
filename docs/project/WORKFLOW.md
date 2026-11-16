# Workflow V5

Status: **proposed by the Owner's instruction of 2026-11-13; active for the implementer
from the merge of this file; W6 was accepted by the Reviewer in
[PR #1216](https://github.com/AdalbertKing/zfs-snapshot-all/pull/1216#issuecomment-6853698121) and is active.** Where this file and `PROTOCOL.md`, `AI_PROJECT_RULES.md`,
`reviews/README.md` or `CLAUDE.md` disagree, this file wins. Everything it does not
mention stays as those files say.

Why: REV-197 took about 1 h of code and about 8 h of cycle, and was rejected four times
for the same class of defect. Measured on 16 sampled reviews: 0 of 39 product defects
were first found by a suite or CI; 33 were found by the Reviewer, 23 of them with a small
isolated reproduction of one path. Measured on the error log (E1-E131): the status
digest caused 14 recorded mistakes and the engine freeze 2; neither has a recorded catch
of a product defect.

## W1. Not negotiable (product safety, unchanged)

- No destruction of snapshots or data without its guards (GUID identity, ownership,
  bookmarks, Proxmox reservations). A destructive step is proved on real ZFS: it destroys
  what it should, and the old code shows the hole.
- Host-key checking, delegated-account isolation, Proxmox-reserved snapshots.
- Production: plan plus the Owner's consent. Lab: free.
- Release: only on the Owner's "publikuj", from a fresh `main`, through `publish.sh`.
  `release/review-gate.sh` and `release/coverage-gate.sh` are unchanged.
- Config, manifest, host and dataset names are data: never `eval`, never `source`.
- Backward compatibility of deployed configs and crontabs.
- No suite on the Windows box.

## W2. Two lanes

- **Lane D (data):** the change touches one of the five engines (`snapsend.sh`,
  `snapget.sh`, `delsnaps.sh`, `check-snap-age.sh`, `lib-zfs-snap.sh`) or anything in the
  V4.1 list (identity, history and retention, selection and scheduling, permissions,
  config as the only truth, release behaviour). Full evidence, W3.
- **Lane Z (ordinary):** everything else. Regression case, green CI, merge. One response
  per batch, reviewed before the release (the coverage gate requires it).

A submission is what it was: merged to `main` on green CI, response ranges written by
`reviewctl respond`.

**Green CI on a private repository (Owner, 2026-11-15).** While the dev repository is
private, CI runs only the gates (syntax, graph, `ledger`, `release`); the suite matrix
runs only on a manual dispatch. "Green" then means both: the CI gates and
`./test/remote-battery.sh <head> origin/main` on pve9 with rc 0 (also the answer when the
change impacts no suite). rc 3 means every suite
that ran passed but `remote` (second host) is still owed: run it by hand and record it
in the Pull Request. rc 2 means the selection itself failed (REV-20261116-199) and is
never green. The summary goes in the Pull Request body before the merge.

## W3. A lane-D round: eight steps, budget 45 minutes from verdict to merge

| min | step |
|---|---|
| 0-5 | 1. Read the verdict. Write the **path map** (W4) into the response, before code. |
| 5-25 | 2. Code plus the regression case in the suite. 3. A **reproduction script on real ZFS**, run on the rejected SHA (fails) and on the new one (passes). That is the negative control. |
| 25-35 | 4. The touched suite sections on pve9 (`only=<word>`). 5. In parallel, the **adversarial pass** (W5). |
| 35-45 | 6. The whole suite once, on the final head (second clone, alongside CI). 7. The response: a delta of at most 40 lines. 8. PR, green CI, merge; read the ledger from the CI job `ledger`. |

Once per batch, before the release, not per round: CHANGELOG, `docs/pl`, `docs/en`,
`--help`, `docs/STAN.md`.

Nothing else is owed per round. In particular there is no status digest, no engine
re-freeze, no freeze entry, and no `--bless` unless a twin's hash changed.

## W4. The path map (replaces the V4.3 six-case matrix)

Four questions, answered in at most 15 lines, before the code:

1. By which paths do data or snapshots reach the place this change reads, destroys or
   overwrites? All of them, not only the one being fixed.
2. Who else creates objects of the same kind or name: another run, another host, pvesr,
   vzdump, quiesce, a rotated disk carrying the same pool name?
3. What if the state changes between the read and the act (a concurrent run)?
4. rc != 0, an empty answer, a partial answer.

## W5. The adversarial pass (lane D, before submission)

An agent with a fresh context gets the diff and the path map and none of the author's
reasoning. Its job is to write, for every path in the map, a small reproduction (a stub
plus the real function cut out of the engine, or real ZFS on pve9), not an opinion. A
reproduction that fails sends the round back to step 2. This moves the method that found
most defects to the implementer's side of the boundary.

## W6. The class rule (accepted by the Reviewer)

- A rejection names the **class** of the defect and every instance of it the Reviewer
  sees, and carries the Reviewer's reproduction (script or commands). The implementer
  uses it as the negative control.
- A second rejection in the same class stops the code. The implementer writes a design
  of at most 20 lines (the invariant plus the full path map); the Reviewer rules on the
  design; only then the third round.

## W7. Green means zero failures

A known failure is either fixed in the current batch or marked expected-fail with a
backlog number and counted apart. A run with `FAIL>0` on `main` is red and needs no
explaining. (Open: the pair "P -R -e over scaffolding" in `test/snapsend` still fails on
every run; it is the first to be fixed or marked.)

## W8. What was removed, and what holds its place

| removed | what it was for | what enforces that now |
|---|---|---|
| PROJECT_STATUS digest (`status-covers-digest`, `--refresh-status`, obligation `project-status`) | the status text follows the code | `docs/STAN.md`, at most 150 lines, refreshed once per release |
| ENGINE-FREEZE (`frozen:` markers, `--refreeze`, the `twin:` line) | no silent engine change | `release/coverage-gate.sh` requires submitted coverage, without override; `release/review-gate.sh` separately requires the review verdict, with the existing named Owner risk-acceptance exception |
| the `file:line` in a twins `direction:` reason | a checkable reason | one sentence; the hash check and sections A-M of `test/twins` are unchanged |
| two ledger read-backs per round through pve9 | whose move | CI job `ledger` on every push and PR |
| `gate-runner` agent | explaining a gate's drift report | the gate's own output |

## W9. Documents

- This file is the rule text. `PROTOCOL.md` stays as the definition of the states, the
  headers and the release gates, and as history.
- `docs/STAN.md` is the current state. `docs/PROJECT_STATUS.md` is frozen at 2026-11-13
  and kept as history.
- `text-checker` runs on the response and on release notes.
- The error log gets an entry when a mistake produces a new rule or repeats an old one.

## W10. A rule broken twice becomes a mechanism (Owner, 2026-11-13)

A rule kept only as text (CLAUDE.md, memory, this file) is not applied reliably in a long
session. When the implementer breaks the same written rule a second time, the next change
is a mechanism that refuses the wrong action: a hook in `.claude/hooks/` or a preflight
check in the tool itself, failing in seconds. The mechanism gets a regression test.
Evidence: no-suites-on-Windows was broken as text (E120b, 2026-11-05) and then given the
hook `suites-on-pve9.sh`, which refuses `test/*/run.sh` and `test/impact.sh` here; what the
hook does not match was broken again (E130, a whole `reviewctl --derive`, 2026-11-12). The
stale release checkout (1.0.21) is now refused by `publish.sh --push` before the gates.

## W11. Release path (Owner, 2026-11-13)

1. **Before Owner approval:** Claude prepares the release-notes PR after the last
   review closure, as W12 specifies. That PR includes CHANGELOG, `docs/pl`,
   `docs/en`, `--help` and `docs/STAN.md` (state before the host read-back);
   run `text-checker` on the release text. The Reviewer checks the candidate on
   the PR. Neither opening nor reviewing that PR authorises publication.
   Only after the Owner explicitly says **"publikuj"** for that candidate may
   Claude merge an approved notes PR on green exact-head CI and execute step 2.
2. Merge on green, then `release/publish-via-pve9.sh`: pve9 runs `publish.sh --push` with
   every gate into a staging repository (about 50 s; the name list goes over stdin and is
   deleted there), this PC fetches the commit as a bundle, checks it is one commit on top of
   the published main with the right `RELEASE-OF`, and pushes. `--dry-run` stops before the
   push. A checkout behind its origin is refused by `publish.sh` itself. Only the current
   dev `main` is published: it is read from GitHub before the stage and again right before the
   push (REV-20261113-B01). The outcome is read back from the release repository, not taken from
   the push's exit code: rc 0 = published, lab hosts at it; rc 1 = not published; rc 3 = published, a lab host failed or could not
   be proven updated (named); rc 4 = unknown -- check the release main by hand before any retry.
   pve9 stages with `publish.sh --local-stage`: every gate, push only into its own bare repo.
3. Lab hosts update at once (`update-control.sh --self-update`); production follows its
   update cron (default :15). The host read-back goes into `docs/STAN.md` with the next
   release's notes PR, not in a PR of its own.
4. pve9 holds no GitHub credentials and keeps no copy of the private name list (Owner,
   2026-11-13: "z PC"); only the push runs here. Running `publish.sh` here directly still
   works but costs 10+ minutes.

## W12. Automatic release-candidate handoff after the last REV (Owner, 2026-11-15)

**Goal:** the Owner must not route routine work between Claude and the Reviewer.
Preparing a release candidate is automatic **in the next active Claude work
cycle**, not an unattended background daemon. Publication is never automatic.

1. **Trigger.** After a review closure is merged and read back on canonical
   `main`, Claude's normal work pickup checks the fresh derived review ledger
   (CI `ledger` or `reviewctl --derive origin/main`), the last published
   `zfsbackup/main` and its `RELEASE-OF`, plus the runtime delta and review
   coverage for `last RELEASE-OF..main`. A release candidate is due only if
   there are actual unpublished changes. Do **not** wait for another Owner
   request. This handoff takes precedence over picking the next backlog batch.
2. **Blockers.** If any REV is `OPEN`, `IMPLEMENTED` or `APPROVED`, or the
   coverage gate lacks a submitted range, do not call the candidate ready.
   Finish the role-owned review work first (or route it to the Reviewer).
   Never treat green CI as proof that privileged/lab/second-host/manual checks ran;
   enumerate missing material evidence and any host deployment unknowns.
3. **Claude prepares, does not publish.** Create or refresh **one** release
   preparation PR for the next version, with W11 release notes/status and a
   short readiness report: candidate SHA, last release SHA, submitted-review
   coverage, CI run and statuses, targeted lab evidence, unresolved risks and
   explicit **READY FOR REVIEW** or **BLOCKED**. Refresh on a moving `main`;
   do not open duplicate PRs or create empty releases. Run permitted preflight
   checks (including dry-run where safe); no `--push`, host self-update,
   production deploy or publication as part of candidate preparation.
4. **Reviewer checks the candidate** in that PR, on its exact SHA, and
   records **ACCEPTED**, **ACCEPTED WITH CHANGE**, or **REJECTED**, with the
   reason and remaining evidence gaps. This is a release-readiness check; do
   not open a redundant lifecycle REV for process-only notes. A real uncovered
   runtime/safety defect is filed and fixed under the existing review protocol;
   then return to step 1.
5. **Owner is asked only for the final decision.** After Reviewer acceptance
   and a fresh valid gate check, Claude presents the release SHA, changes,
   material risks and one question: **"Publikować to wydanie?"**. Silence,
   "check", a green CI run, a closed REV and an approved candidate PR are
   **not** permission to publish.
6. **Only "publikuj" authorises W11.2–W11.4.** Claude then rechecks fresh
   `main`, exact-head CI, both release gates and the candidate before
   performing the established publication path. A moved SHA invalidates the
   old approval and must return to Reviewer. Any Owner release exception must
   still be explicit and named under PROTOCOL V3.13.
7. **If no Claude agent/session is running, no agent starts itself.** The
   obligation remains durable in this workflow and in `CLAUDE.md`: the next
   Claude work cycle must pick it up automatically. This rule does not enable
   periodic ChatGPT review, create a second task ledger, or imply continuous
   autonomous execution.

The Owner's standing instruction here is **prepare and seek review without
another prompt; never release without an explicit "publikuj"**.
