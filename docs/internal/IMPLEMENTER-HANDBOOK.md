# Implementer handbook — how the work is done here

Owner, 2026-12-22: the way of working built up over months in one long session must pass to a
fresh session. A new session inherits only text that loads by itself (`CLAUDE.md`), mechanisms
that stop it (hooks, `.claude/settings.json`, CI gates, the scripts in `test/` and `release/`),
and what it reads when told to. It inherits nothing from another session's context or
scratchpad. This file is the "how"; it is read once at the start of every session.

## 1. Where each kind of text lives

| text | holds | loaded |
|---|---|---|
| `docs/project/WORKFLOW.md` | the procedure for Owner, Reviewer and Implementer: what, when, who | read whole each cycle |
| `CLAUDE.md` | the Implementer's executors, commands, delegation, response format | by itself, every session |
| this file | the Implementer's craft: the shape of a round, techniques, tool forms, traps | read at session start |
| `IMPLEMENTER-ERROR-LOG.md` §1 | the method rules R1..R23, each with the mistakes that paid for it | read before every round |
| private memory | current state only: hosts, versions, what is open | by itself (index) |

No rule lives only here. A practice that is a rule has an R number in the error log, and this
file points to it. It states no procedure either: where a step touches the procedure, WORKFLOW
wins, and the step names the WORKFLOW section it carries out. A practice found only in a session's memory or scratchpad is moved here, or
into `test/`, or dropped (WORKFLOW S0). Text that drifts from practice is a defect: until
2026-12-22 `CLAUDE.md` pointed at a scratchpad `wait-merge.sh` that no session had.

## 2. A new session, the first ten minutes

1. Read `WORKFLOW.md` whole, error log §1, and this file. Do not skim §1: R4 has been broken more
   than twenty times by sessions that knew it.
2. Read the memory index for state (which lab host answers, the released version). A rule found
   there is a lead; the repo wins.
3. Do one WORKFLOW S4 cycle (`CLAUDE.md`, "Role and the work cycle"): issue #1383 with
   `./test/gh-api.sh GET --all issues/1383/comments` (their count equals the issue's
   `comments`), the open Pull Requests, then the rows owned by `Claude`.

## 3. The shape of one round

The order matters more than speed in any step (R16; R21; R22). For one REV or Owner order:

1. **Read the finding or the order and the code it names.** Over ~150 lines, a reader agent.
   Lane D: the path map is written before the code (WORKFLOW S5).
2. **Regression first.** Write the test that fails on the current code and watch it fail
   (R7): the cut-out (section 5), or the suite section on the lab against `main`.
3. **The fix**, with the Edit tool only (R16.4).
4. **The cut-out again**, all cases, then the edited suite section on the lab:
   `./test/remote-suite.sh <suite> origin/<branch> only=<word>`.
5. **The Reviewer's questions** (section 4) on the whole diff. Every new read, destroy or
   refusal gets its answers; the ones that are not obvious go under "Remaining risk".
6. **The prose once:** CHANGELOG, docs, the response. Over ~20 lines, `text-checker` once.
7. **`./test/reviewctl.sh respond REV --implementation=<last code commit> --base=<start>`.**
   `implementation` names the last commit that changes code, not a docs commit. A batch (my own
   submission, no review artifact before it) adds `--batch`, which writes
   `<!-- submission: batch -->` (PROTOCOL); no header is typed by hand.
8. **Green once, on the final head** (`CLAUDE.md`, "Executors and tests"):
   - `./test/ship.sh`, then open the Pull Request (the gates run on it), then
     `./test/wait-gates.sh <full sha>` for the gates (half a minute);
   - then, while the matrix of the Pull Request runs, `./test/remote-battery.sh <head> origin/main`
     with `REMOTE_BATTERY_SLOTS` (`CLAUDE.md`), and `remote` by hand if it is owed;
   - then `./test/wait-checks.sh <full sha>` on the head that will be merged.
9. **Merge** (section 6), then the mailbox note with its Ack (section 6). Check the submission:
   `main` holds the implementation and the response, and #1383 shows `IMPLEMENTED | Reviewer`.
10. **Wait in the background:** `./test/wait-verdict.sh REV <impl sha>`. One report to the Owner
    at the end.

## 4. Anticipating the Reviewer (R23)

Drawn from the Reviewer's 124 findings of 2026-11-04..12-22 (E186). Ask them in this order, the
first above all:

1. **An unknown read is not an empty one (37%).** Every read that decides something can fail,
   return half, or return nothing with rc 0. Unknown refuses before the first mutation. Suspect
   shapes: `2>/dev/null`, `|| true`, `$( )` in `for`, `< <( )`, `| while`, `mapfile`, `| head`,
   a tab `IFS` with empty fields.
2. **Identity by GUID or ownership**, not by name, prefix or path.
3. **Check and act are two moments.** What can change between them?
4. **Values into a shell, cron, regex, JSON or awk:** literal, quoted, validated.
5. **The guard on the operator's path, before the mutation** (R1).
6. **Old meaning stays:** old configs, flags and carried fields behave as before.
7. **Evidence the Reviewer will ask for:** every `impact.sh` obligation run, or reported as
   `MANUAL / NOT RUN`.

After every CHANGES-REQUIRED, put the finding in its class. A new class gets an error-log
entry and a question here; a repeat goes into the evidence of its rule.

## 5. Techniques

- **The cut-out test** (the "targeted local check" of `CLAUDE.md`; allowed on Windows). Put the
  new case and the functions it calls into a scratchpad script, with stubs, and run it with
  `bash`. A whole suite never runs here.
- **The cut-out against the old code.** Use `git show <old sha>:<file>` into a temporary copy
  in the repo root (`./<name>-negctl.sh`), not in the scratchpad: the scripts source their
  libraries from their own directory. Delete the copy after the run. Stage by name, so it is
  never committed (R13).
- **A stub is a contract** (R19). Answer exactly the calls the code makes, and fail loudly on
  any other. Log the operand (`"$2"`), not `${*#destroy }`, which strips each argument. Give
  one stub mode per outcome of the read: fails, partial output with rc != 0, absent, empty with
  rc 0.
- **A negative control on the lab.** Use a throwaway branch `<name>-negctl` that reverts only
  the fix, then `./test/remote-suite.sh <suite> origin/<name>-negctl only=<word>`. Record the
  old SHA, the case and the failure seen. `git push --delete` is denied to the session, so the
  branch goes on the Owner's list.
- **Destructive lane-D steps** are proved on real ZFS on the lab, on pools over files (R17).
- **A brief for another session** names what it reads itself (the diff, the functions it
  changes, the rules it must apply) and what goes to `repo-greper` (who calls it, where else it
  is used, the contract of a helper it only calls; E189). A general "delegate reading over 150
  lines" next to "read all of it" is a contradiction; the session then reads everything, which
  is the failure in E188.

## 6. Tool forms the hooks accept

- **Merge:** write the payload file with the Write tool,
  `{"merge_method":"merge","sha":"<full head sha>"}`, then run
  `./test/gh-api.sh PUT pulls/<n>/merge <file>` alone in its command (`merge-on-green.sh`). The
  payload path is one line of plain characters (`[A-Za-z0-9_./:~-]`): the `/c/Users/...` form,
  never a backslash or a space.
- **Commit messages** go into a scratchpad file (Write, or `printf > file`), then
  `git commit -F <file>`. On this box the suites hook reads the command text, and refuses a
  command that names ssh and a suite together.
- **Python** reads and prints: `python -c`, or a scratchpad script run as `python -I <file>`,
  its output sent to a file by the shell. A Python program never writes files itself, and never
  touches code (R16.4; E176: a saved script is no exception). On this box, set
  `PYTHONIOENCODING=utf-8` before printing text that may hold characters outside cp1250.
- **`gh-api.sh` paths** take one query parameter (no `&`): page with `?page=N`, and filter in
  Python.
- **The mailbox note:** a JSON body file posted with
  `./test/gh-api.sh POST issues/1383/comments <file>`. First line `To: Reviewer -- <TYPE>`, at
  most 10 lines. The Ack names the order's comment (`.../issues/1383#issuecomment-<id>`) and the
  Pull Request (WORKFLOW S3). An Ack with the Pull Request alone leaves the order open on #1383
  (2026-12-22).
- **Long output** goes to a file, then `grep FAIL` and `tail -1`; never streamed into the
  session.

## 7. Traps of this tree and this box

- `snapget.sh` has a non-UTF-8 byte in a comment. The Edit tool refuses the file, and a Python
  rewrite is refused (R16.4). Put the change into `lib-zfs-snap.sh`, where a function can tell
  the engine by `${0##*/}` (as `anchor_mark` does), or ask the Owner.
- A shipped file or a repo doc names no customer and no lab host (R15).
- CI caps `CLAUDE.md` at 200 lines and `WORKFLOW.md` at 240: cut text, never append past them.
- A diff touching `test/deps.conf` selects every suite: a full battery (~27 min) and the whole
  matrix. Say the cost before the push (R21).
- Untracked directories of other sessions (`docs/runbooks/`) are never staged.
- When the main lab host is down, the scripts take `REMOTE_SUITE_HOST` and `PUBLISH_HOST`. The
  host that answers is in the session's memory, never in a shipped file.
- Status is read on the next line, never behind a pipe (R4). The tools in `test/` exit non-zero
  on failure, and an unreadable API is not green.

## 8. How this file stays true

It is changed in place, in the Pull Request that changes the practice. A change of procedure
goes into WORKFLOW instead, by its own rule (S0: at most once per release). A rule broken a third
time becomes a mechanism (a hook, a gate or a script), as R16.4 and the suites rule did. Text
alone has not held them.
