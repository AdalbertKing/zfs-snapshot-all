# AI project rules

> **REFERENCE ONLY since Workflow V6 (Owner, 2026-11-28). The procedure is
> `docs/project/WORKFLOW.md`, one text for both agents and the Owner. Do not read this file
> for rules.** What it says about roles, escalation, branches, merging, green, evidence and
> release is history where WORKFLOW.md says otherwise, and it says otherwise on: what green is
> (S6), who merges (S3), approval being final (S5), and when the Owner is asked (S8).


This repository is the single source of truth for work performed by human maintainers and AI agents.
Chat transcripts, local notes, and unpushed files are not project state.

## Roles

- **Owner:** decides product direction, operational risk acceptance, delivery mode, and whether a change may be deployed.
- **Implementer (Claude by default):** analyzes accepted findings, changes code, adds tests, and supplies evidence.
- **Reviewer (ChatGPT by default):** inspects design and diffs, publishes findings, verifies evidence, and decides whether a finding is approved/closed. The reviewer does not implement production fixes unless the owner explicitly asks.

The roles may be swapped for a specific task only when the owner says so explicitly.

For detailed review ownership, state derivation and transitions, `docs/project/PROTOCOL.md` (REVIEW PROTOCOL V4, published by PR #1195; until 2026-11-13 this line said "V3: V2.2 plus its V3 amendments") is authoritative.

## AI-to-AI disagreement and Owner escalation

Claude and the Reviewer are expected to resolve ordinary technical disagreements directly through the durable review artifacts before involving the Owner.

A temporary disagreement is not an Owner decision and must not be surfaced to the Owner merely because the agents initially reached different conclusions.

Before escalation, both sides must:

1. state the disputed claim precisely;
2. provide repository evidence, tests, code, documentation, live/operational evidence or a reproducible counterexample where applicable;
3. answer the other side's strongest technical argument;
4. attempt to derive the answer from existing architecture, safety rules, accepted project goals and observable behavior.

If evidence resolves the dispute, record the consensus in the existing REV/response/closure path and continue. Do not create a new REV solely because a discussion occurred.

Escalation to the Owner is allowed only for a genuinely irreducible Owner choice such as product/architecture direction between technically valid alternatives, priority/scope, accepted risk, intentional compatibility break, defer-versus-fix, or release/deployment timing.

Unresolved Owner choices are recorded concisely in `docs/project/OWNER-DECISIONS.md`. That file is an escalation queue, not review workflow state and never competes with the ledger derived by `./test/reviewctl.sh --derive SHA`.

Do not escalate synchronization failures, wording disagreements, bookkeeping errors, or questions that can be decided by code/tests/evidence.

## Minimal-change / higher-layer-first rule

Implementation speed is valuable, but changes must preserve already-stabilized lower layers whenever the requested behavior can be implemented safely above them.

Before modifying a stable or frozen component, the implementer must briefly identify:

1. the contract that actually needs to change;
2. the higher layers that depend on that contract;
3. whether the requested behavior can be implemented at a higher layer without changing lower-layer semantics;
4. the smallest boundary that must be opened if a lower-layer change is genuinely necessary.

Prefer the highest layer that can correctly own the behavior. A lower-layer change is justified when the behavior originates there or cannot be exposed safely from above, but the change should remain as narrow as possible.

Do not combine a required change with opportunistic refactoring, cleanup, API redesign, renaming, or adjacent modernization. Such work requires a separate justification and reviewable delivery unless it is demonstrably necessary for the requested change.

When a frozen component must be reopened, preserve its existing behavioral contracts unless the Owner explicitly accepts a contract change. Tests must cover the changed boundary and dependency-driven consequences rather than merely proving the local implementation.

Observability features such as progress, status, metrics, or diagnostics should preferentially expose information from the existing execution path without changing the semantics of that path. In particular, adding transfer progress must not become an implicit redesign of snapshot selection, send/receive behavior, retention, SSH, or error handling.

This rule is not a presumption against implementation initiative. Its purpose is to keep implementation fast while making architectural blast radius explicit before code is changed.

## Git workflow

Normal workflow:

1. Use a branch and Pull Request rather than committing directly to `main`.
2. One problem or review per branch and Pull Request.
3. One commit must contain one logical change. Do not combine an implementation, unrelated cleanup, fixture refresh, and documentation rewrite in one commit.
4. An implementation is merged into dev `main` on green (W2: the exact-head CI gates plus the pve9 battery with rc 0); that merge is the submission, and the reviewer must inspect it. The reviewer's verdict gates **publication**: `release/publish.sh --push` refuses while any REV is `OPEN` or `IMPLEMENTED`, unless the owner names it (PROTOCOL V3.13, owner decision 2026-11-07).
5. Production should normally use a stable release tag or pinned commit. `main` is ordinarily development state, not an automatic release channel.
6. Never rewrite published history or force-push a shared branch without the owner's explicit instruction.

Recommended branch names:

- review publication: `review/REV-YYYYMMDD-NNN-short-title`
- implementation: `fix/REV-YYYYMMDD-NNN-short-title`
- maintenance not originating from a review: `maintenance/short-title`

### Owner-approved branch-protected mode

Active from **2026-08-14**. The Owner explicitly revoked the temporary direct-main
exception and approved both the transactional review publication core and GitHub
branch protection for `main`.

The normal workflow above is mandatory:

- every implementation, review publication and protocol change uses a short-lived
  branch and Pull Request;
- `main` advances only after the required graph/protocol verification succeeds;
- approval and closure remain two separate publication boundaries;
- ordinary work must not use administrator bypass, force-push or direct-main;
- auto-merge may be used after required checks and review conditions pass;
- phone operation is supported by automation around branches/PRs, not by weakening
  the canonical-state gate.

### Publication completion — no PR-as-handoff

A branch or Pull Request is transport WIP, not the published review state. This
remains true when the PR is green, mergeable, or waiting only for a merge click.

A role-owned review transition is complete only after the publisher performs a
fresh read of canonical `main` and verifies all three facts:

1. the PR was merged and `main` advanced to a commit carrying the intended
   role-owned artifact;
2. the artifacts are present on that same published state (the ledger and the
   routing view are not committed; they are derived from it);
3. `./test/reviewctl.sh --derive origin/main` shows a ledger row that names the
   expected state and next owner.

Until then, the only truthful status is `PR open — not published, no handoff
yet`. The publisher must not report `published`, `submitted`, `routed`, or
`handed off`, and the next actor is not required to inspect role branches or
unmerged PRs. After required checks and review conditions pass, the publisher of
a reviewer-owned artifact must complete merge/auto-merge when authorised or
report the concrete merge blocker. For implementation code the required review
follows the merge (owner decision, PROTOCOL V3.13): the merge is the submission, and
the reviewer's verdict gates publication through `release/publish.sh --push`.

The GitHub branch-protection setting may lag this rule briefly while a signed-in
settings session is arranged. That is a deployment gap, not an extension of the
old exception: agents must follow branch/PR publication immediately.

Historical note: direct-main was temporarily authorised from 2026-07-29 through
2026-08-14 because four live test servers pulled `main` hourly and the Owner
operated the agents remotely from a smartphone. It was revoked after REV-120/121
proved that post-push CI can diagnose an inconsistent review transition but cannot
prevent its publication. The transition decision is recorded in
`docs/project/OWNER-DECISIONS.md`.

## Review artifacts and workflow state

Durable review communication lives under `docs/internal/reviews/`.

The authoritative specification is `docs/project/PROTOCOL.md` (V4).

Canonical new artifacts:

- Reviewer finding/evidence: `docs/internal/reviews/REV-YYYYMMDD-NNN.md`
- Implementer response/evidence: `docs/internal/reviews/responses/REV-YYYYMMDD-NNN.md`
- Reviewer closure fact: `docs/internal/reviews/closures/REV-YYYYMMDD-NNN.md`
- Current workflow state view: the ledger derived with `./test/reviewctl.sh --derive SHA` (not a committed file)

New V2 artifact filenames carry no descriptive suffixes. A duplicate REV identity is a hard error even if filenames differ.

The implementer must not edit the reviewer's finding prose. Disagreement is recorded in the existing response file, with technical evidence. The reviewer must not silently rewrite the implementer's response.

Exactly four V2 workflow states exist:

- `OPEN`
- `IMPLEMENTED`
- `APPROVED`
- `CLOSED`

They are derived from canonical machine facts in the role-owned artifacts. Nobody manually assigns state in the derived ledger.

The only rejection transition is `IMPLEMENTED -> OPEN`. A genuinely new finding after approval receives a new REV; clarification or a second implementation attempt does not.

Terms such as `ACCEPTED`, `DISPUTED`, `NEEDS-DISCUSSION`, `DEFERRED` and `REJECTED` may be retained as evidence or resolution metadata but are not parallel workflow states.

Agents never write or commit `REVIEW_LEDGER.md` or `OPEN-THREADS.md`; there is no committed file to edit. The state is derived (`./test/reviewctl.sh --derive SHA`, `--threads` for the routing view), and `--generate` only writes an uncommitted local copy.

Only the reviewer approves/closes a technical finding. Only the owner accepts operational risk or changes priority.

The normal mandatory pre-stage verification command is:

`./test/impact.sh --verify`

Protocol verification is included in that gate; normal operation must not depend on remembering a separate second verification command. It runs on the test host (via `./test/ship.sh`) or in CI, not on the Windows box (Test discipline below).

## Required evidence

Every implementation delivery must state:

- review and finding IDs addressed;
- root cause;
- files changed;
- tests added or changed;
- exact commands run and their results;
- manual obligations reported by `test/impact.sh`;
- known limitations and remaining risks.

A statement such as "tests pass" without commands and results is insufficient.

## Test discipline

Before declaring work complete:

Owner, 2026-11-07 (fast mode): run only what is required, and no suite on the Windows box.

1. `./test/impact.sh` for the actual diff runs on the test host (pve9 clone; in CI only on a manual dispatch), never on the
   Windows box (`.claude/hooks/suites-on-pve9.sh` refuses a direct call there). Its suite list says
   **what `./test/remote-battery.sh <head> origin/main` on pve9 must show green** (CI runs only
   the gates while the repository is private, `docs/project/WORKFLOW.md` W2); it is not a list
   to run suite by suite.
2. By hand, on pve9, after pushing the branch (`./test/remote-suite.sh <suite> origin/<branch>`): only the
   suite you edited or whose subject you changed, plus its negative control. That control is
   the new test run against the old code: a throwaway branch that reverts only the fix, run
   with `./test/remote-suite.sh <suite> origin/<branch>-negctl`. The new case must fail. The parent's
   own suite is not a negative control. Nothing else.
3. Root/ZFS/remote obligations the graph names: run on a lab host when the change touches them;
   otherwise record them as not run.
4. `./test/impact.sh --verify` runs in CI (the `graph` job) and in `./test/ship.sh` on pve9, once per
   batch, just before the PR. The gate before a stage is the exact-head CI gates, read once, plus
   the pve9 battery with rc 0 (W2). The suite matrix in CI runs only on a manual dispatch.
5. Record any unperformed manual obligation explicitly; never imply that a green local suite covers remote SSH, delegated accounts, destructive force-full paths, or live cron installation.
6. Do not use `--bless` merely to make golden tests pass. A fixture change must be reviewed as an intentional behavior change.

## Safety boundaries

- Treat pairing packages, INI files, manifests, dataset names, hostnames, and remote output as untrusted data unless the code proves otherwise.
- Data files must be parsed as data, not executed with `source`, `eval`, or an equivalent mechanism.
- Destructive ZFS operations require explicit scope, dry-run evidence where available, and a throwaway target for tests.
- Security checks must fail closed with a clear diagnostic. Do not silently fall back to a less secure behavior.
- Do not remove compatibility or safety guards as incidental cleanup.

## Documentation

Documentation is part of the contract. Any change to flags, defaults, configuration fields, deployment behavior, delegated permissions, or operational safety must update the relevant documentation and tests in the same delivery unit.
