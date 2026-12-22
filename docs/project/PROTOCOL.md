# PROTOCOL V4.4 -- reference: REV files, headers, derivation, release gates

> Reference only. The procedure is `docs/project/WORKFLOW.md` (V6.7); a rule of procedure is never
> stated here. History: `docs/archive/PROTOCOL-HISTORY.md`.

## Generated views (V4.4)

The ledger and the routing view are not committed. The state at a commit is
`./test/reviewctl.sh --derive SHA` (`--threads` for the routing view); `--verify` checks that the
artifacts derive cleanly; `--generate` writes an uncommitted local copy. The state is computed from
one pinned Git SHA, using that SHA's own generator and artifact set. `release/publish.sh --push`
derives the candidate's ledger for both release gates. A generator error fails closed. On the
Windows workstation a derivation takes minutes; `./test/remote-suite.sh derive REF` runs it on the
test host.

## Response headers are written by a tool (V4.5)

`./test/reviewctl.sh respond REV --implementation=REF --base=REF` writes
`<!-- response-status: IMPLEMENTED -->`, `<!-- implementation: <sha> -->`, `<!-- base: <sha> -->`
and `<!-- submitted: <base> <implementation> -->` from resolved Git refs. It checks that the base
is an ancestor of the implementation, keeps the previous pair as a `submitted:` line on a
resubmission (idempotently), and touches no other role's artifact.

## Gate files (V4.6)

Everything that can change a release gate's decision: `release/review-gate.sh`,
`release/coverage-gate.sh`, `release/coverage-preflight.sh`, `release/publish.sh`,
`release/publish-via-pve9.sh`, package resolution (`release/package-list.sh`), the scrub
(`release/scrub.sed`) and its applier (`release/scrub-file.sh`), and the tooling that derives
review state (`test/reviewctl.sh`). A change to any of them needs the Reviewer check of
WORKFLOW S5.

# Principle 4 -- Canonical artifacts and filenames

```text
docs/internal/reviews/REV-YYYYMMDD-NNN.md
docs/internal/reviews/responses/REV-YYYYMMDD-NNN.md
docs/internal/reviews/closures/REV-YYYYMMDD-NNN.md     # legacy, older REVs only
```

No descriptive suffixes; the descriptive title is the H1 inside the file. A duplicate `rev:`
identity is a hard error even if filenames differ. Exactly one response file exists per REV.
A batch submission uses the id `REV-YYYYMMDD-BNN`.

---

# Principle 5 -- Machine facts, not prose parsing

The generator never decides state from Polish or English sentences. It consumes canonical fields.

## Reviewer file

```text
<!-- rev: REV-20260807-064 -->
<!-- verdict: CHANGES-REQUIRED -->
<!-- reviewed-implementation: - -->
<!-- supersedes: - -->
```

Allowed verdicts: `CHANGES-REQUIRED`, `APPROVED`. `reviewed-implementation` names the exact
implementation SHA the verdict was issued for.

A design ruling is one more header, `<!-- design-ruling: ACCEPTED|ACCEPTED-WITH-CHANGE|REJECTED <design sha> -->`,
written by `./test/reviewctl.sh design-ruling REV --ruling=STATE --design=REF`.

## Implementer response

```text
<!-- rev: REV-20260807-064 -->
<!-- response-status: IMPLEMENTED -->
<!-- implementation: <full sha> -->
<!-- base: <full sha> -->
<!-- submitted: <base> <implementation> -->
```

The implementation SHA, not prose, is the submission fact. `base` is the commit the reviewed diff
starts from; each earlier range stays as its own `submitted:` line. `response-status` values such
as `DISPUTED` or `NEEDS-OWNER` are evidence, not states.

- `<!-- submission: batch -->` marks a batch submission: merged work that no REV covers, under the
  id `REV-YYYYMMDD-BNN`. `reviewctl` accepts such a response without a review artifact, and only
  with that header; `implementation:` names the merged `main` commit and `base:` the last released
  `main`. It is written by `./test/reviewctl.sh respond REV --batch --implementation=REF
  --base=REF`, never by hand; a later `respond` without `--batch` keeps it.
- `<!-- design: <sha> -->` is written by `./test/reviewctl.sh design REV --design=REF`. It counts
  only when it descends from the rejected implementation.

## Owner acceptance of a residual

`docs/project/OWNER-DECISIONS.md` may hold one line per REV:
`<!-- risk-accepted: REV-YYYYMMDD-NNN <40-hex implementation sha> -->`. It counts only when the
Reviewer's `CHANGES-REQUIRED` is on exactly that SHA.

## Closure artifact (legacy)

```text
<!-- rev: REV-20260807-064 -->
<!-- closed-by: <approval-commit-sha> -->
```

Older REVs carry one; it derives `CLOSED`. A closure is valid only on top of an `APPROVED`
verdict for the submitted implementation, otherwise the derivation reports an error.

## Writing the lifecycle facts -- `approve` and `close`

```text
./test/reviewctl.sh approve REV --implementation=FULL_SHA  --expected-parent=FULL_SHA
./test/reviewctl.sh close   REV --approval-commit=FULL_SHA --expected-parent=FULL_SHA
```

Only the `=` form is accepted. Two operations, never one: `approve` refuses `--approval-commit`
and `close` refuses `--implementation`. `close` requires an approval commit on the publication ref
whose review file says `APPROVED`. `--expected-parent` must equal the publication ref's current
tip, otherwise the request loses. Every write is a transaction: snapshot, mutate, regenerate,
verify, restore every byte on failure; the index is never touched.

---

# Principle 6 -- Deterministic state derivation

`test/reviewctl.sh` derives the state in this order:

1. `CLOSED`: a closure artifact exists and the verdict is `APPROVED` on the submitted
   implementation (a closure without it is `INVALID`, an error).
2. `APPROVED`: verdict `APPROVED` and `reviewed-implementation` equals the response
   `implementation`. An approval naming another SHA derives `IMPLEMENTED`.
3. When the verdict is on exactly the submitted implementation (a rejection):
   - `RISK-ACCEPTED` if `OWNER-DECISIONS.md` carries the `risk-accepted:` line for that SHA;
   - else, with a `design:` commit that descends from the rejected implementation: `DESIGN-REVIEW`
     until the ruling names exactly that commit, then `DESIGN-ACCEPTED`,
     `DESIGN-ACCEPTED-WITH-CHANGE` or `DESIGN-REJECTED` by the ruling;
   - else `OPEN`.
4. `IMPLEMENTED`: an implementation SHA exists that has no verdict for that same SHA (a rejection
   of an older SHA does not reopen a newer submission).
5. `OPEN`: everything else (a new review with no implementation yet).

```text
Claude submits sha1      implementation = sha1, reviewed = -     => IMPLEMENTED
Reviewer rejects sha1    verdict CHANGES-REQUIRED, reviewed = sha1 => OPEN
Claude submits sha2      same response file, implementation = sha2 => IMPLEMENTED
Reviewer approves sha2   verdict APPROVED, reviewed = sha2         => APPROVED
```

`APPROVED` and `RISK-ACCEPTED` are terminal: next owner `-`, no closure step. `CLOSED` is a legacy
terminal state of older REVs.

---

# Principle 7 -- Deterministic next owner

The ledger derives exactly one next owner per state (`owner_of` in `test/reviewctl.sh`):

```text
OPEN                                                    -> Claude
DESIGN-ACCEPTED, DESIGN-ACCEPTED-WITH-CHANGE,
  DESIGN-REJECTED                                       -> Claude
IMPLEMENTED                                             -> Reviewer
DESIGN-REVIEW                                           -> Reviewer
APPROVED, RISK-ACCEPTED, CLOSED                         -> -
```

Rows with missing or duplicated ownership are invalid.

---

# Principle 13 -- Derived transitions

```text
OPEN -> IMPLEMENTED
IMPLEMENTED -> APPROVED
IMPLEMENTED -> OPEN                                   (rejection)
IMPLEMENTED -> RISK-ACCEPTED                          (rejection plus the Owner's line)
IMPLEMENTED -> DESIGN-REVIEW -> DESIGN-ACCEPTED | DESIGN-ACCEPTED-WITH-CHANGE | DESIGN-REJECTED
DESIGN-* -> IMPLEMENTED                               (a new implementation SHA)
APPROVED -> CLOSED                                    (legacy closure artifact)
```

A source-artifact edit that derives an invalid state is reported by `--verify`. Historical repair
is an auditable forward commit.

---

## Release tools

- `release/review-gate.sh`: on the candidate's derived ledger, a REV in `APPROVED`, `CLOSED` or
  `RISK-ACCEPTED` passes; any other state is named and blocks.
- `release/coverage-gate.sh`: compares the run-time package of the PUBLISHED release
  (`RELEASE-OF` on the release repository's `origin/main`) with the candidate. Each shipped file
  that changed, was newly shipped or stopped being shipped must be covered by a submitted range
  (`<base>..<implementation>` that changed that file; a `submitted:` line counts only when both
  commits exist, its base is an ancestor of its implementation, and that is an ancestor of the
  row's current one). A file's state is its mode and the hash of its bytes after the scrub.
  Docs, Markdown and repository metadata are not compared.
- `release/publish-via-pve9.sh`: rc 0 = published and lab hosts updated; rc 1 = not published;
  rc 3 = published, a lab host not proven updated (named); rc 4 = unknown, read the release `main`
  by hand before any retry.
- `release/coverage-preflight.sh . origin/main`: rc 1 = submit first what it names (for merged
  parallel packages: a batch, no code, published release..`main`).
- `--accept-open-review=REV-...,REV-...` (on `publish.sh`): only when the Owner names those REVs;
  the release commit records one `accepted:` line per REV.
