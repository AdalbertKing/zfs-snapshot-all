# B36 F5 design: coverage is a positive advisory, silence proves nothing (REV-20261219-B36, class repeated)

**Invariant.** `coverage` is an early, positive conflict advisory. A row it prints is a found relation, and the wizard refuses it. An empty answer never proves that no relation of this host makes the snapshots. The GUI makes no categorical "sprawdzone" claim. It says only "nie wykryto w odczytanych konfiguracjach", and only after rc 0. Any read it could not finish is rc 3, never 0. The engine gates (`local-backup` plan and install) are unchanged.

**Path map (every reader and writer of what changes).**
1. `cmd_coverage` (zfs-backup.sh), discovery: unchanged from F4. Additions:
   - an account whose crontab holds a managed block (`# BEGIN zfs-backup-managed`) but no `# Source:` is a gap (the Reviewer's third case), via `cron_read` of that account;
   - a named or resolved config that is not a regular file (`-f`) is a gap, as missing and unreadable already are.
2. `cmd_coverage`, read: each config is copied once with `cat --` into the command's own temp file. A failed copy is a gap. A probe `grep -c` of the header pattern on the copy that ends rc ≥ 2 is a gap. The scan runs on the copy, so a read after the check cannot differ.
3. `cmd_coverage`, rc: rows go to a temp file, then `awk` dedup. A failed scan or a failed `awk` is rc 3. rc 0 only when `miss[]` is empty and every step returned 0. Rows found are printed on rc 3 too.
4. `config_section_overlap` and `section_field`: untouched (the engine gate uses them).
5. `cover_ok` (tui/new-relation.sh): any row refuses (window, tree again), as now. `COVER_OK=1` only on rc 0 with no rows.
6. `step_chain` #243 text when `COVER_OK=1`: "W odczytanych konfiguracjach tego hosta nie wykryto relacji, która je robi." The pvesr / other-host line follows. Otherwise the neutral sentence from before B36.
7. `step_datasets`: it saves `B_ROOT`, `B_EXCL`, `B_CLOSED` and `RECURSION` before `basket_step`. When a retry after a refusal ends in Back or Esc, it restores them, so a rejected choice never stays on the card (initial run and edit card alike).
8. Tests, one matrix: the Reviewer's 14 isolated cases kept as the `localbackup` regression (directory as config, grep rc 2, block without `# Source:`, plus the 11 that pass). In `tui`: reject then cancel (initial and edit card), reject then correct, partial positive, no claim from an incomplete answer, an empty valid host. F4 cases, the #243/#244 texts and the dedup stay. Negative control on 5f9b8a68.
