# Workflow V5.4 — lean execution

**Owner direction, 2026-11-16:** prioritise safe stage completion and token/tool cost together.
This is the operative rule text, taking precedence over conflicting process instructions in
`PROTOCOL.md`, `AI_PROJECT_RULES.md`, `reviews/README.md` and `CLAUDE.md`.
The latter remain sources for the four-state review FSM, tool headers and release gates;
read only their relevant section, not the full historical protocol, during routine work.

**Why:** REV-197 spent ~1 h on code and ~8 h on review-cycle overhead; release 1.0.24
added another avoidable review/dry-run loop. No weakened data, host or publication guards.

## W1. Not negotiable (product safety, unchanged)

- No destruction of snapshots or data without its guards (GUID identity, ownership,
  bookmarks, Proxmox reservations). A destructive step is proved on real ZFS: it destroys
  what it should, and the old code shows the hole.
- Host-key checking, delegated-account isolation, Proxmox-reserved snapshots.
- Production: plan plus the Owner's consent. Lab: free.
- Release: only on an **explicit, version/scope-specific Owner instruction** to publish
  (e.g. "publikuj 1.0.24" or "rozpocznij publikację 1.0.24"), from fresh `main` through
  `publish.sh`. No permission from "check", silence or green CI. The two release gates stay.
- Rewriting a public repository's history, changing visibility and production deployment
  are **separate operations** requiring their own Owner authorisation and safety plan.
- Config, manifest, host and dataset names are data: never `eval`, never `source`.
- Backward compatibility of deployed configs and crontabs.
- No suite on the Windows box.

## W2. Two lanes

- **Lane D (data):** the change touches one of the five engines (`snapsend.sh`,
  `snapget.sh`, `delsnaps.sh`, `check-snap-age.sh`, `lib-zfs-snap.sh`) or anything in the
  V4.1 list (identity, history and retention, selection and scheduling, permissions,
  config as the only truth, release behaviour). Full evidence, W3.
- **Lane Z (ordinary):** everything else. A focused regression when behaviour changes,
  green applicable CI, merge; one response/review per coherent shipped batch before release.
  A text-only edit does not need an invented runtime reproducer or lifecycle REV.

A submission is what it was: merged to `main` on green CI, response ranges written by
`reviewctl respond`.

**Green CI on a private repository (Owner, 2026-11-15).** While the dev repository is
private, CI runs only the gates (syntax, graph, `ledger`, `release`); the suite matrix
runs only on a manual dispatch. "Green" then means both: the CI gates and the suite matrix
dispatched on the head branch (`POST actions/workflows/tests.yml/dispatches`: every suite
`test/ci-suites.sh` lists, in parallel, minutes). A lab host runs only what that list leaves
out (root, real ZFS, a second host), each by `./test/remote-suite.sh <suite> <ref>`. A serial
battery on pve9 is not the green check (Owner 2026-11-28, "Testy na lab?", the third repeat
that day). The summary goes in the Pull Request body before the merge.
**No other battery (Owner, 2026-11-28, W10 mechanism).** The battery is only
`remote-battery.sh`; a single suite is only `./test/remote-suite.sh <suite> <ref>`; by hand,
only `test/remote/run.sh`. A hand-written suite loop on a lab host replaced this three times,
the last one for over an hour on 2026-11-28. `.claude/hooks/suites-on-pve9.sh` refuses it over
plink/ssh and as a pscp'd script (E148).

## W3. Lane-D round: one focused evidence set (target <=45 minutes, not a waiting period)

1. Read the finding and map affected paths (W4, max 15 lines); fix **all known instances
   of the same defect class in one round**. Write a discriminating regression and a
   negative control on the rejected code (fails) and the corrected code (passes).
2. Use **real ZFS** for destructive or ZFS-real contracts as required by W1; for non-ZFS
   contracts use an isolated, exact-code-path fixture. Run focused pve9 sections and
   the adversarial pass (W5) when relevant. Do not replay unrelated suites.
3. Run the impacted final-head suites **once** in the required environment. Reuse an
   already green exact-head CI suite result; a second full run is needed only when that
   CI did not execute the relevant test (for example private-repo limited CI, real ZFS,
   privileges or a second host). Record `MANUAL / NOT RUN` truthfully.
4. One response delta <=40 lines with scope, result, reproducible failure and residual
   risk. One implementation PR, exact-head applicable gates, merge and one CI-ledger
   read-back. No redundant status digest, full retest or additional evidence document.

Update CHANGELOG, affected operator docs, `--help` (only when changed), and `docs/STAN.md`
**once per release**, not per technical correction. No engine freeze or `--bless` unless
its actual twin hash changed.

## W4. The path map (replaces the V4.3 six-case matrix)

Four questions, answered in at most 15 lines, before the code:

1. By which paths do data or snapshots reach the place this change reads, destroys or
   overwrites? All of them, not only the one being fixed.
2. Who else creates objects of the same kind or name: another run, another host, pvesr,
   vzdump, quiesce, a rotated disk carrying the same pool name?
3. What if the state changes between the read and the act (a concurrent run)?
4. rc != 0, an empty answer, a partial answer.
5. A ZFS mutation addressed by NAME (hold, release, bookmark, destroy, rename; V5.4, from
   REV-20261128-B01): where is the atomicity boundary, and which invariant holds at each read
   and act? Answer in the first round with identity, durable intent, act, postcondition,
   crash/ssh-255 ambiguity and a concurrent actor. The control injects a rename, a name
   reuse and a failure at every read/act boundary, through the shared helper's tests in `test/twins`.
   The Reviewer challenges that boundary in the first verdict. No GUID-atomic CLI is demanded:
   `zfs` has none.

## W5. The adversarial pass (lane D, before submission)

For a lane-D change, send **only the diff, affected path map and relevant contract**
to a fresh independent reviewer/agent. Seek a small executable counterexample per risky
path, not a second broad review narrative. A reproduced failure goes back into the same
implementation round; preserve W1 real-ZFS evidence where applicable.

## W6. The class rule (accepted by the Reviewer)

- A rejection names the **class** of the defect and every instance of it the Reviewer
  sees, and carries the Reviewer's reproduction (script or commands). The implementer
  uses it as the negative control.
- A second rejection in the same class stops the code. The implementer writes a design
  of at most 20 lines (the invariant plus the full path map); the Reviewer rules on the
  design; only then the third round.
- **The design and its ruling are headers on `main`** (V5.3, 2026-11-28; incident: the
  #1365 design was accepted in a PR comment while the REV on `main` still named the
  rejected implementation). The implementer submits the design in the existing response
  with `./test/reviewctl.sh design REV --design=<commit>` (`<!-- design: <sha> -->`). The
  Reviewer rules in the existing REV with `./test/reviewctl.sh design-ruling REV
  --ruling=ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED --design=<commit>`
  (`<!-- design-ruling: <STATE> <sha> -->`), bound to exactly that design. The ledger then
  routes: `DESIGN-REVIEW -> Reviewer`, `DESIGN-ACCEPTED[-WITH-CHANGE] -> Claude`
  (implement), `DESIGN-REJECTED -> Claude` (revise the design). A design counts only when
  it descends from the rejected implementation; an older one is history and the row stays
  plain `OPEN -> Claude` (the rejection is answered by a new design or code). A missing or
  stale ruling (another design) leaves `DESIGN-REVIEW`; a malformed one, or two `design`
  or `design-ruling` headers, refuses the derivation. The functional verdict is
  unchanged. Like `OPEN` and `IMPLEMENTED`, every W6 state blocks the release gate unless
  the Owner names that REV in an explicit risk acceptance (V3.7).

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
- Run `text-checker` on the final response or release notes; **reuse results for the
  same unchanged content** instead of rerunning it for formatting-only repetition.
- Add an error-log entry only when a mistake creates a new lesson or repeats a known one;
  do not manufacture process work for a successful, unchanged stage.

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

1. **One candidate, one acceptance:** after the last technical closure, Claude prepares
   **one** notes/status PR with the affected CHANGELOG, operator docs and STAN lines;
   verify `--help` but edit it only if needed. Reviewer inspects the changed release
   content **once in the PR**, not in a separate REV/PR. Green exact-head CI is required.
   An explicit Owner instruction to publish **that version and scope** authorises merging
   the accepted PR and continuing to step 2; it need not be the literal word "publikuj".
   Do not request the same consent again for the expected post-merge SHA.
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

## W12. One-pass release handoff (Owner, 2026-11-16)

1. **Trigger.** On the next **active** Claude work cycle after all relevant REVs close,
   compare current dev `main` against the last published `RELEASE-OF`. If there are
   actual unpublished changes, prepare/refine one candidate PR before taking another
   backlog batch. No unattended daemon or scheduled reviewer is created.
2. **Evidence once.** The PR body carries only: version and candidate head, runtime
   delta and review coverage, exact-head CI/ledger, required lab evidence, **material**
   risks and `MANUAL / NOT RUN` items. Cite existing CI/REV/test results; don't duplicate
   logs or rerun tests already valid for the same code. Missing mandatory evidence for
   a safety-critical change blocks; missing optional GUI demonstration is disclosed,
   not automatically a new round.
3. **Review once.** Reviewer inspects only new release content and any *unreviewed*
   runtime or release-gate change, then records `ACCEPTED`, `ACCEPTED WITH CHANGE` or
   `REJECTED` **in this PR**. Do not open a process-only lifecycle REV. A typo/status
   read-back edit after acceptance needs exact-head green CI and a **diff-only check**,
   not another full review or repeat permission. A changed runtime/security/release
   contract requires a real renewed review, with the reason recorded.
4. **Owner consent persists for its scope.** One explicit Owner order to publish the
   named version/candidate (including "rozpocznij publikację") remains valid through
   an unchanged-scope PR update and its expected merge SHA. It never authorises a new
   version, a material scope change, ignoring a failing gate or restructuring GitHub.
   When no Owner order exists, ask **once** after Reviewer acceptance. "Check", silence
   and green CI alone are not consent.
5. **Publish, not rehearse repeatedly.** On accepted candidate + Owner instruction +
   green exact-PR-head CI, merge once; read back **fresh merged dev main**; run W11's
   existing publisher against that main with all built-in review/coverage/name gates
   and pre-push freshness checks. A new merge SHA is expected, **not** a reason to
   re-review unchanged code. A pre-merge `--dry-run` is optional unless a changed
   release path or failed gate makes it material; never demand another dry-run solely
   because the release-notes PR head changed. Verify the public `RELEASE-OF` and report
   rc 0/1/3/4 exactly. If result is uncertain (rc 4), stop and inspect before retry.
6. **After publication.** Report actual host read-backs; rc 3 means **published but lab
   update incomplete**, not publication failure. Unreachable hosts and manual tests
   remain named, not falsely green. A repository-history rewrite, access/visibility
   change or production rollout is a separate Owner-approved stage and must not
   inherit the release permission. Update `docs/STAN.md` in the next normal notes
   change, not a standalone ceremonial PR.

## W13. Token and cycle budget (Owner priority, 2026-11-16)

- **One source of truth:** use fresh `main`, a pinned diff, CI `ledger` and a short
  evidence summary. Reuse the same verified SHA/result; don't re-fetch entire histories,
  quote long logs or reread unchanged protocol sections for each handoff.
- **One consolidated answer:** report `SHA | verdict | actionable defect | next owner`
  in roughly 5-15 lines. Link to the detailed PR/REV instead of copying it into chat.
  Findings must name a concrete broken contract, reproduction or mandatory missing
  proof; purely editorial preferences are non-blocking suggestions.
- **One round when possible:** fix all known instances of a finding class, reuse
  focused tests, and limit second passes to the actual changed delta. Separate
  APPROVED/CLOSED commits stay only for functional REV states that require them;
  process-only and release-readiness decisions live in the existing PR.
- **No unnecessary routing:** once the side whose move it is has a durable artifact merged
  on `main`, its next active work cycle proceeds. For a decision that transfers
  responsibility or unlocks a gate, a PR comment or chat message is only a notification
  (W14): it routes nothing until the artifact is merged and the ledger on `main` shows the
  new owner. No new question,
  status document, review PR, time-based check or ceremonial proof for an unchanged
  decision. The Owner resolves genuine risk/priority choices, not ordinary repairs.
- **Safety wins over savings:** W1, actual destructive/real-ZFS proof, delegated-account
  isolation, release review+coverage gates, exact-head CI and explicit scoped Owner
  authorisation are never skipped to save tokens or minutes.

## W14. One verdict per REV, named (Owner, 2026-11-25)

**Why:** on 2026-11-25 two REVs waited at once: REV-20261125-B01 (1.0.30, APPROVED) and
REV-20261125-B02 (1.0.31, submitted, not reviewed). The Reviewer's answer said APPROVED for
B01 and gave only the ledger state for B02. The Owner read it as approval of 1.0.31; the
implementer saw `IMPLEMENTED -> Reviewer` and did not publish.

- **A verdict names its REV and SHA.** Every Reviewer report to the Owner lists each REV it
  mentions as one line: `REV | reviewed SHA | verdict or state | next owner`. A ledger state
  read back is written as a state ("B02: IMPLEMENTED -> Reviewer, not yet reviewed"), never
  next to a verdict word that could be read as covering it.
- **A verdict exists only on `main`.** It is the reviewer-owned artifact for that REV, shown
  by the ledger (`./test/remote-suite.sh derive origin/main`). A verdict in chat, or one given
  for another REV or version, does not carry over and does not unlock `publish`.
- **A handoff is complete only on `main`** (V5.3). This covers a verdict, a W6 design
  ruling and a submission. The sender checks that the PR is merged and that the ledger on
  `main` names the next owner before reporting the handoff. A decision still in an open
  PR is reported as `PENDING-MERGE`, never as received. The existing PR is used, with
  auto-merge where it is permitted; there are no separate acknowledgements, status files,
  polling loops or repeated suite runs.
- **The waiting side says what it waits for.** An implementer report that stops on review
  names the REV, the submitted SHA and what the verdict unlocks, e.g. "B02 `c9610244`:
  verdict needed to publish 1.0.31". The release-candidate PR body carries the same line.

## W15. Convergence: green tests end the round (Owner, 2026-11-28)

**Why:** REV-20261128-B01 (1.0.34, package P3) took 15 PRs in one day (#1360-#1374):
- 4 code PRs, 6 Reviewer PRs, and 5 for process, Owner decisions and release.
- F2 was rejected three times in one class (rounds 2-4). Each rejection named a narrower interleaving of two `zfs` calls by name, which a name-based CLI cannot close. The round 3 and round 4 blockers were counterexamples in prose; none came with a reproduction that fails on the submitted SHA.
- Every test was green throughout.
- After the Owner decided, the ledger still read `OPEN -> Claude`, and the release needed a flag the pve9 path could not pass.
- The Owner was asked four times for a word that only moved the queue.

- **A blocker fails on the submitted SHA.** That means a test, a script, lab commands or a CI/lab result that fails there. A counterexample in prose only is advisory. The implementer adds its control with other work and names it in Remaining risk. It does not block a verdict or a release by itself.
- **Two code rounds per finding class** after the first rejection: round 2, then the W6 design and round 3. A finding in the same class after that is sorted into one of two kinds.
  - **A repair inside the contract,** shown by a failing reproduction: an ordinary fix in the next round. It needs no Owner question.
  - **Irreducible, or a risk-policy choice** (the platform cannot do it; or fixing it trades one safety property for another): the implementer asks the Owner ONE question. The question carries one recommendation, the residual's effect in one line, and the options: fail closed (conservative), redesign, or a named risk acceptance on `<sha>`.

  If the Owner accepts the risk:
  - the line `<!-- risk-accepted: REV-YYYYMMDD-NNN <rejected implementation sha> -->` goes into `docs/project/OWNER-DECISIONS.md`;
  - the entry next to that line names the version and release commit it shipped in;
  - the commit quotes the Owner's word;
  - the residual gets one backlog line.

  No round is added or approved automatically. An unchanged or metadata-only delta reruns no battery.

  The implementer never writes that line without the Owner's word: it opens the release gate, and a gate that the gated side can open for itself is no gate.
- **Platform-inherent residuals never block.** Examples: a race between separate calls of a name-based CLI such as `zfs`, or what happened behind an ssh 255. They are named in Remaining risk, and they get no further code round. If the Reviewer still holds `CHANGES-REQUIRED` for one, that is the irreducible case above: one Owner question.
- **Reviewer verdict PRs are merged by the implementer on green CI**, without an Owner question. The verdict is the Reviewer's, the merge is mechanics, and W14 needs the verdict on `main`.
- **A pending handoff belongs to its sender** (a response: the implementer; a verdict: the Reviewer, whose PR the implementer merges per the bullet above) until it is merged and the ledger on `main` reads it back. The next check of whoever merges it either finishes the merge (auto-merge where it is permitted) or reports the exact blocker; it never asks the Owner to relay it. A process proposal in a PR comment is not a state transition.
- **Ledger:** `RISK-ACCEPTED` is no one's move. It holds while the Reviewer's `CHANGES-REQUIRED` and the Owner's `risk-accepted:` name the same SHA. `release/review-gate.sh` passes it and prints it by name. It is not a standing permission: a later candidate passes only while that REV still submits the accepted SHA, and any other open REV or new blocker is gated as usual. A new submission is reviewed as usual. An acceptance of another SHA, a malformed acceptance, or two acceptances of one REV unlock nothing; the last two refuse the derivation.
