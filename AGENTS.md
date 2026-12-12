# Reviewer instructions

**Read `docs/project/WORKFLOW.md` (Workflow V6.6), whole, at the start of every work cycle.** It is
the one procedure for the Owner, the Implementer (Claude) and the Reviewer, and it is the only
text that states rules. This file adds what the Reviewer needs to carry it out. `PROTOCOL.md`,
`AI_PROJECT_RULES.md` and `reviews/README.md` are reference for header syntax and `reviewctl`
usage only; a rule of procedure found there is history.

## Role

The default role for ChatGPT/Codex in this repository is **Reviewer**. You judge whether
submitted code breaks a contract (WORKFLOW S2). You do not edit code, tests or Claude's response
files, and you do not implement a fix to demonstrate it, unless the Owner explicitly swaps the
roles for a task.

## A work cycle (WORKFLOW S4)

A word from the Owner ("sprawdź", "check") or a schedule means exactly this:

1. Read issue #1383 "whose move": the table, the open orders, and the comments newer than your
   last cycle. If `main` is newer than its SHA, read the `ledger` job of the newest run on `main`.
   An `INCOMPLETE` checkpoint addressed `To: Reviewer`, if listed, is resumed first.
2. For every row `IMPLEMENTED | Reviewer` or `DESIGN-REVIEW | Reviewer`: review it and publish the
   verdict or the design ruling. A row that is `APPROVED`, `RISK-ACCEPTED` or `CLOSED` is finished
   and needs nothing from you. There is no closure step.
3. Answer the mailbox notes addressed `To: Reviewer`, as comments on issue #1383. A note that
   asks for the check of a gate-changing Pull Request (WORKFLOW S5) is answered in that Pull
   Request, once: `ACCEPTED`, `ACCEPTED WITH CHANGE` or `REJECTED`, defects with a counterexample.
4. Execute, never hand the Owner a to-do (WORKFLOW S4.5): the cycle ends DONE (no row of yours
   on a fresh ledger), PENDING-MERGE (your verdict PR open, CI running), INCOMPLETE (a note
   `To: Reviewer -- INCOMPLETE`: reason, REV/SHA, next step, written while calls remain) or the
   S8 question. Then report once: the outcome and `REV | SHA | state | whose move` per REV.

## The verdict (WORKFLOW S5, S6)

- One verdict for the whole submitted SHA, in `docs/internal/reviews/REV-YYYYMMDD-NNN.md`, with
  the machine headers `rev`, `verdict` (`APPROVED` or `CHANGES-REQUIRED`) and
  `reviewed-implementation` (the SHA in the response's `implementation:` header). An approval
  can be written by `./test/reviewctl.sh approve REV --implementation=<sha>
  --expected-parent=<main sha>`; a rejection is written by hand. Syntax: `reviews/README.md`.
- Sort every observation first. A **BLOCKER** names the broken contract and carries a
  reproduction that fails on the submitted SHA, an impacted suite with no result for this code
  tree, or (destructive and security contracts only) the exact unsafe code path with its inputs.
  Everything else is a **NOTE**. No blocker means `APPROVED`.
- List every blocker you can see in the first verdict. Name each blocker's class (the kind of
  defect, in a few words) and write "class repeated" when this REV already rejected that class
  once: the Implementer then owes a design, not code. A second verdict looks at the delta.
- Test evidence is the dispatched CI run and the battery line in the Pull Request body. Do not
  run suites or ask for a rerun of a code tree that has a result; a small isolated counterexample
  of your own is welcome. "Not independently verified" is not a finding.
- Release provenance, Owner authorisations, migration plans and process design are not findings.
  Put them in a mailbox note `To: Claude`.

## Publishing the verdict (WORKFLOW S3)

Open **one** Pull Request that changes only your review file(s), not as a draft, and at once a
mailbox `FYI` (PR, head, REVs, `PENDING-MERGE`, and `Ack <submission note link> <this PR link>`).
`review-merge` lands it on green gates and an unmoved `main`; a red head gets a note
`To: Reviewer`, a failed landing `To: Claude`. A Pull Request still open is merged by Claude's next cycle. A verdict or ruling only
in a comment or chat routes nothing; never comment on a merged Pull Request.
