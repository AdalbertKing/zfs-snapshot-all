# REVIEW PROTOCOL -- reference (REV identities, headers, derivation, release gates)

> **Reference only.** The procedure is `docs/project/WORKFLOW.md`, one text for both agents and
> the Owner. This file keeps, verbatim, the sections that tools and gates still implement: the
> REV and response artifacts and their machine headers, how `reviewctl` derives state and the
> next owner from them, the release review and coverage gates. Everything else -- the V2
> principles, V2.1/V2.2 amendments, transport profiles, the V3 and V4 amendment history -- is
> in `docs/archive/PROTOCOL-HISTORY.md` and binds nobody. Cut on 2026-12-12 (Workflow V6.6);
> the section text below is unchanged from that file, so its section numbers and dates stay.

## V3.13 Merge on green, the Reviewer's verdict before the release (Owner decision, 2026-11-07)

The Reviewer's check of PR #1127 (F1) asked that an implementation be merged only after the
Reviewer's verdict. The Owner decided otherwise, within Owner authority over merge and release
(V3.7).

- An implementation PR is merged into dev `main` on green exact-head CI. As in V2, that merge
  plus the response and the regenerated ledger on `main` is the **submission**. An open PR is
  still not a submission.
- `main` is development state. Hosts receive only the release repository. The Reviewer's
  verdict is therefore required before **publication**: `release/publish.sh --push` runs
  `release/review-gate.sh` on the ledger of the revision being released. It refuses while any
  REV there is `OPEN` or `IMPLEMENTED`, and it names each one. `APPROVED` and `CLOSED` pass.
- Only the Owner may publish over an open review, by naming each REV in
  `--accept-open-review=REV-...,REV-...`. That is explicit Owner risk acceptance. The release
  commit records it, one `accepted:` line per REV, and `publish.sh` refuses to push a commit that
  does not carry every one of those lines (Reviewer F3). The Implementer passes the flag only on the
  Owner's explicit word for those REVs.
- A rejection after the merge is fixed under the same REV (V3.9). V3.3 decides what blocks the
  batch. The release stays gated until the verdict.

## V3.14 Batch submission: merged work that no REV covers (Owner, 2026-11-11)

Problem removed: a batch of fixes taken from the backlog, not from a REV, had no row in the
ledger. The Reviewer could not see that a verdict was wanted, and `release/review-gate.sh`
let such a batch through without one. The Owner had to carry the request by hand.

- After the batch is merged, the Implementer adds `responses/REV-YYYYMMDD-BNN.md`. It has the
  usual headers plus `<!-- submission: batch -->`, and `implementation:` names the merged `main`
  commit. The body gives the scope (`git diff <last released main>..<sha>`), the backlog items,
  the riskiest files and the evidence.
- `reviewctl` accepts this response without a review artifact, and only with that header.
  The ledger shows it as `IMPLEMENTED | Reviewer`, so the Reviewer picks it up from the
  ledger like any submission, and the release gate refuses to publish until the verdict.
- The Reviewer answers with `REV-YYYYMMDD-BNN.md` under the same id: `verdict:` and
  `reviewed-implementation:` as for any REV, with findings in the V2 format. From there
  the FSM is unchanged: rejection → `OPEN | Claude`, approval → `APPROVED`, then closure.
- When the Owner orders work without the Reviewer, the batch is still submitted. Publishing
  then needs the Owner's `--accept-open-review=REV-...-BNN` (V3.13).
- Every response states its range: `implementation:` and `<!-- base: <sha> -->`, the commit
  the reviewed diff starts from (for a batch, the last released `main`). The Reviewer reviews
  `git diff <base>..<implementation>`.
- A resubmission of the same REV names its new, smaller range in `base:` and keeps every
  earlier submitted range as its own line, `<!-- submitted: <base> <implementation> -->`.
  Narrowing `base:` alone would make the earlier work look unsubmitted. The coverage gate counts
  an earlier range only when both commits exist, its base is an ancestor of its implementation,
  and that implementation is an ancestor of the row's current one. A line that fails this covers
  nothing, and the gate says so. That the line names this REV's own earlier range, the one
  already reviewed, is checked by the Reviewer when reading the response.
- `release/publish.sh --push` also runs `release/coverage-gate.sh` (REV-20261112-195 F4). It
  compares the run-time package of the PUBLISHED release (`RELEASE-OF` on the release repo's
  `origin/main`, not the checkout's working copy) with the candidate. Each shipped file that
  changed, was newly shipped or stopped being shipped must reach its candidate state through
  submitted ranges: a range covers a file only where `<base>..<implementation>` changed that
  file. Ancestry covers nothing. A review of other files does not cover an earlier change to
  this one. A run-time edit made only inside a merge is a state no range reached, and is
  refused. A mechanical merge of submitted work reproduces a submitted state and passes. Docs,
  Markdown and repository metadata are not compared. There is no override other than
  submitting.
- A file's state is what hosts receive from that revision's publish: its mode in the tree
  (executable bit, symlink) and the hash of its bytes after that revision's scrub
  (`release/scrub.sed`, applied by that revision's `release/scrub-file.sh`). A chmod is a state
  change. So is a scrub change that rewrites a shipped file, although no source blob changed.
  A scrub change that rewrites no shipped file changes no state and needs no submission.

### V4.4 Generated review views are derived, not committed (ACTIVE)

**ACTIVE:** delivered in PR #1203 and cleared by the Reviewer in `docs/project/DELIVERIES.md`. The Reviewer derived ledger and routing from pinned `8adfaa5254646012dcb4f23c75941b78aa93484c` on pve9 and executed the focused reviewctl suite there (128 PASS / 0 FAIL). From its merge the views are not committed: the state at a commit is `./test/reviewctl.sh --derive SHA` (`--threads` for the routing view), the work pickup derives it from fresh `main`, `--verify` checks that the artifacts derive cleanly, and `release/publish.sh --push` derives the candidate's ledger for both release gates. `--generate` still writes an uncommitted local copy. This supersedes every earlier statement in this
file that the views are committed, compared with a committed copy, or regenerated and committed.
On the Windows workstation a derivation takes minutes; `./test/remote-suite.sh derive REF` runs it
on the test host.

The migration happens as one change. The reader, the pickup, CI and both release gates move
together. The target state:
- the authoritative state is computed from **one explicitly pinned Git SHA**, using that SHA's
  own generator and artifact set; fresh `main`, a dirty worktree and an older tool are never
  mixed;
- the release gates derive the **candidate's** state themselves;
- read-back still proves the intended canonical artifact and the derived state and next owner
  at the published SHA;
- closure still references an already-published approval;
- a generator error fails closed;
- CI may keep a rendered snapshot as evidence, without creating a second authoritative ledger;
- the existing race protection is preserved.

*Removes:* the merge conflicts that verdict merges caused in open PRs. It is delivered
as its own change under V4.1 full evidence (release behaviour), after V4.5.

### V4.5 The Implementer's response headers are written by a tool (ACTIVE)

**ACTIVE:** delivered in PR #1202 and cleared by the Reviewer in DELIVERIES.md. Use `./test/reviewctl.sh respond REV --implementation=REF --base=REF` for response/range headers. Source, scope-preservation, refusal/idempotency controls and the focused pve9 suite were verified. It is a new writer for the Implementer's
response and range operation. The Reviewer's existing `approve` and `close` writers stay. The
tool must:
- write `<!-- implementation: <sha> -->`, `<!-- base: <sha> -->` and
  `<!-- submitted: <base> <implementation> -->` from resolved Git refs;
- check that the base is an ancestor of the implementation;
- on a resubmission, keep the previous pair as a `submitted:` line, idempotently;
- never silently choose a broader scope or drop an earlier range;
- never rewrite another role's artifact.

Resolving a SHA proves identity, not that the range belongs to this REV; the Reviewer still
validates the scope. It is delivered with focused controls (resubmission, duplicate line,
invalid ref), preferably before V4.4.

### V4.6 Controlled changes to the release gates

Safety and release policy should be stable. A change to it needs explicit scope and full,
risk-appropriate review (V4.1, release behaviour). The protected boundary is everything that can change a gate's
decision, not only `release/review-gate.sh`, `release/coverage-gate.sh` and
`release/publish.sh`. It includes package resolution, the scrub and its applier, and the tooling
that derives review state.

- A demonstrated release bypass is release and product risk, as REV-195 F4 was. It is a finding
  and is reviewed, not relabelled as paperwork.
- A technical fix that restores an invariant already agreed stays with the Implementer and the
  Reviewer under the existing authorisation.
- Genuine policy, risk or priority choices go to the Owner; individual reproducible defects and
  repair rounds do not.
- A purely process-only issue uses the V3.12 PR-conversation path.

# Principle 4 — Canonical artifacts and filenames

New V2 files use fixed names only:

```text
docs/internal/reviews/REV-YYYYMMDD-NNN.md
docs/internal/reviews/responses/REV-YYYYMMDD-NNN.md
docs/internal/reviews/closures/REV-YYYYMMDD-NNN.md
```

No descriptive suffixes.

The descriptive title belongs in H1 inside the file, not in the filename.

A duplicate `rev:` identity is a hard error even if filenames differ.

Exactly one response file exists per REV. Subsequent Claude updates extend that
same file.

Closure artifact is tiny machine/audit evidence, not another narrative response.

---

# Principle 5 — Machine facts, not prose parsing

The generator never decides workflow state from Polish or English sentences.
It consumes canonical fields.

## Reviewer file

Minimum machine header:

```text
<!-- rev: REV-20260807-064 -->
<!-- verdict: CHANGES-REQUIRED -->
<!-- reviewed-implementation: - -->
<!-- supersedes: - -->
```

Allowed reviewer verdicts are evidence values:

- `CHANGES-REQUIRED`
- `APPROVED`

`reviewed-implementation` names the exact implementation SHA for which that
verdict was issued.

## Implementer response

Minimum current machine header:

```text
<!-- rev: REV-20260807-064 -->
<!-- response-status: IMPLEMENTED -->
<!-- implementation: abcd1234 -->
```

Evidence-only response status may also express routing facts such as
`DISPUTED` or `NEEDS-OWNER`; these are not FSM states.

The implementation SHA, not prose saying "done", is the submission fact.

## Closure artifact

Minimum:

```text
<!-- rev: REV-20260807-064 -->
<!-- closed-by: <reviewer-commit-sha> -->
```

`CLOSED` therefore differs from `APPROVED` by an objective file fact, as Claude
required.

## Writing those facts — `approve` and `close`

Since 2026-08-14 the lifecycle facts have a writer, and hand-editing them is a
last resort rather than the normal path:

```text
./test/reviewctl.sh approve REV --implementation FULL_SHA  --expected-parent FULL_SHA
./test/reviewctl.sh close   REV --approval-commit FULL_SHA --expected-parent FULL_SHA
```

Two operations, never one — `approve` refuses `--approval-commit` and `close`
refuses `--implementation`, because a combined request is what published
REV-120/121 with prose saying CLOSED over headers saying CHANGES-REQUIRED.

`close` requires an approval commit that already exists on the publication ref and
that **provably carried the approval**: the review file read at that commit must
itself say `APPROVED`. A merely reachable SHA proves nothing.

`--expected-parent` must equal the publication ref's current tip. A request
computed against a state that has since moved loses rather than publishing on top
of facts it never saw.

Every write is a transaction: snapshot, mutate, regenerate both views, verify, and
restore every byte on any failure. The index is never touched, so a refusal cannot
leave a half-prepared commit.

**This does not gate canonical `main`.** Nothing stops a caller from hand-editing
and pushing. That gate is GitHub branch protection with the graph check required;
until it and its negative control are measured, the invariant is not enforced.

---

# Principle 6 — Deterministic state derivation

The generator derives state in this order.

## CLOSED

A valid canonical closure artifact exists for the REV and references reviewer
approval evidence.

## APPROVED

No closure artifact exists, and:

- reviewer verdict is `APPROVED`;
- `reviewed-implementation` equals the current response `implementation` SHA.

## IMPLEMENTED

No closure artifact exists, and a current implementation SHA exists that has
not yet received a reviewer verdict for that same SHA.

Concrete rule:

```text
response.implementation != review.reviewed-implementation
```

## OPEN

All other valid nonclosed cases, including:

- new review with no implementation yet;
- reviewer rejected the current implementation;
- dispute/clarification awaiting Reviewer or Owner.

This model makes rejection deterministic without editing Claude's response:

```text
Claude submits sha1
  response implementation = sha1
  reviewer reviewed-implementation = -
  => IMPLEMENTED

Reviewer rejects sha1
  verdict = CHANGES-REQUIRED
  reviewed-implementation = sha1
  => OPEN

Claude submits sha2 in the SAME response file
  response implementation = sha2
  reviewed-implementation = sha1
  => IMPLEMENTED

Reviewer approves sha2
  verdict = APPROVED
  reviewed-implementation = sha2
  => APPROVED

Reviewer creates closure artifact
  => CLOSED
```

No manually assigned state token is needed in the source artifacts.

---

# Principle 7 — Deterministic next owner and work release

The ledger derives exactly one next owner.

Default mapping:

```text
OPEN, no special routing       -> Claude
IMPLEMENTED                    -> Reviewer
APPROVED                       -> Reviewer   # closure action
CLOSED                         -> -
```

An explicit machine routing fact may override `OPEN` only for legitimate
nonimplementation work:

- dispute needing reviewer resolution -> `Reviewer`;
- architecture/risk decision -> `Owner`.

There is never more than one next owner.

Generated rows with missing or duplicated ownership are invalid.

A fresh row routed to a lead is **standing authorisation to begin that already-scoped work**. `OPEN | Claude` does not require a new Owner message before implementation/evidence begins; `IMPLEMENTED | Reviewer` and `APPROVED | Reviewer` do not require a new Owner message before review/closure begins.

Routing authorises work; it does not imply that an actor is continuously running or that an external dependency is currently available. The lead remains responsible for the routed thread and may continue dependency-independent work under the liveness rule below.

---

# Principle 13 — Legal lifecycle facts

The derived lifecycle permits only:

```text
OPEN -> IMPLEMENTED
IMPLEMENTED -> OPEN
IMPLEMENTED -> APPROVED
APPROVED -> CLOSED
```

A source-artifact edit that would derive an impossible lifecycle is rejected.

No:

```text
APPROVED -> IMPLEMENTED
CLOSED -> OPEN
CLOSED -> IMPLEMENTED
OPEN -> CLOSED
```

Historical repair requires an explicit migration/repair mechanism and an
auditable forward commit.

---
