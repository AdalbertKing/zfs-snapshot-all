# Review files -- reference

> Reference only. The procedure is `docs/project/WORKFLOW.md` (V6.7); a rule of procedure is never
> stated here. Headers and state derivation: `docs/project/PROTOCOL.md` (Principles 4-7).
> History: `docs/archive/PROTOCOL-HISTORY.md`.

## Artifact layout

```text
docs/internal/reviews/
├── README.md
├── REV-YYYYMMDD-NNN.md              # Reviewer: findings + machine headers
├── responses/
│   └── REV-YYYYMMDD-NNN.md          # Implementer: response; exactly one per REV
└── closures/
    └── REV-YYYYMMDD-NNN.md          # legacy closure fact of older REVs
```

There is no committed ledger. The ledger is derived by `./test/reviewctl.sh --derive SHA` and CI
writes it into issue #1383 on every change of `main`. Filenames carry no descriptive suffixes;
a batch uses `REV-YYYYMMDD-BNN`.

## Machine headers of a REV file

Defined in `docs/project/PROTOCOL.md`, Principle 5:

```text
<!-- rev: REV-YYYYMMDD-NNN -->
<!-- verdict: APPROVED | CHANGES-REQUIRED -->
<!-- reviewed-implementation: <full sha of the reviewed submission> -->
```

## Finding template

```markdown
## F1 -- BLOCKER | NOTE -- <title>

- Class: <the kind of defect, a few words>
- Broken contract: <which contract, where it is stated>
- Reproduction: <fails on the submitted SHA: test, script, lab commands or CI result; for a
  destructive or security contract, the exact unsafe code path with its inputs>
- Required outcome: <what must hold afterwards>
```

A NOTE needs only the title and one paragraph.
