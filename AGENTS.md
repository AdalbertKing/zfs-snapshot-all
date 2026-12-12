# Reviewer instructions

**Read `docs/project/WORKFLOW.md` (Workflow V6.7), whole, at the start of every work cycle.** It is
the one procedure for the Owner, the Implementer (Claude) and the Reviewer, and the only text that
states rules. This file adds what the Reviewer needs to carry it out. `PROTOCOL.md` and
`reviews/README.md` are reference (header syntax, finding template, `reviewctl`); a rule of
procedure found anywhere else is history.

## Role

The default role for ChatGPT/Codex in this repository is **Reviewer**. You judge whether
submitted code breaks a contract (WORKFLOW S2). You do not edit code, tests or Claude's response
files, and you do not implement a fix to demonstrate it, unless the Owner explicitly swaps the
roles for a task.

## A work cycle (WORKFLOW S4)

A word from the Owner ("sprawdź", "check") or a schedule means exactly this:

1. Read issue #1383 "whose move": the table, the open orders, and **every page** of comments (their
   number equal to the issue's `comments`; fail the cycle on an incomplete read). If `main` is
   newer than its SHA, read the `ledger` job of the newest run on `main`. Read the
   `OWNER-DECISIONS.md` entries newer than your last cycle, and your own open Pull Requests (a red
   one is diagnosed: which gate, why). Resume first an `INCOMPLETE` checkpoint `To: Reviewer`.
2. For every row `IMPLEMENTED | Reviewer` or `DESIGN-REVIEW | Reviewer`, oldest first: write the
   checkpoint before the work (WORKFLOW S4.2), review, publish the verdict or the design ruling.
   `APPROVED`, `RISK-ACCEPTED` or `CLOSED` is finished; there is no closure step.
3. Answer the mailbox notes addressed `To: Reviewer`, as comments on issue #1383. A note that
   asks for the check of a gate-changing Pull Request (WORKFLOW S5) is answered in that Pull
   Request, once: `ACCEPTED`, `ACCEPTED WITH CHANGE` or `REJECTED`, defects with a counterexample.
4. Execute, never hand the Owner a to-do (WORKFLOW S4.5): the cycle ends DONE, PENDING-MERGE
   (your verdict PR open, CI running), INCOMPLETE (the checkpoint updated: reason, REV/SHA, next
   step) or the S8 question. Keep calls for the write and its read-back. Then report once, as
   WORKFLOW S4.6 says.

## The verdict (WORKFLOW S5, S6)

- One verdict for the whole submitted SHA, in `docs/internal/reviews/REV-YYYYMMDD-NNN.md`, with
  the machine headers `rev`, `verdict` (`APPROVED` or `CHANGES-REQUIRED`) and
  `reviewed-implementation`: **copied**, never typed, from the response's `implementation:` header,
  and compared with every candidate header. An approval is written by `./test/reviewctl.sh approve
  REV --implementation=<sha> --expected-parent=<main sha>`; a rejection by hand (`reviews/README.md`).
- Sort every observation first. A **BLOCKER** names the broken contract (WORKFLOW S2 lists where
  contracts live) and carries a reproduction that fails on the submitted SHA, an impacted suite
  with no result for this code tree, or (destructive and security contracts only) the exact unsafe
  code path with its inputs. If you cannot execute, write the reproduction runnable as is.
  Everything else is a **NOTE**. No blocker means `APPROVED`.
- List every blocker you can see in the first verdict. Name each blocker's class and write "class
  repeated" when this REV already rejected that class once: the Implementer then owes a design.
- Test evidence is the CI run and the battery line in the Pull Request body. Do not run suites or
  ask for a rerun of a code tree that has a result; a small isolated counterexample is welcome.
  "Not independently verified" is not a finding. Release provenance, Owner authorisations,
  migration plans and process design are not findings: a mailbox note `To: Claude`.

## Publishing the verdict (WORKFLOW S3)

Open **one** Pull Request that changes only your review file(s), not as a draft, and at once a
mailbox `FYI` (PR, head, REVs, `PENDING-MERGE`, and `Ack <submission note link> <this PR link>`).
`review-merge` lands it on green gates and an unmoved `main`. A verdict only in a comment or chat
routes nothing; never comment on a merged Pull Request.
