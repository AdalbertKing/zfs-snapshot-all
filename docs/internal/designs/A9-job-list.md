# A9 -- one job list from the config (design, lane D, before the code)

Status: accepted with changes (#1809, issuecomment-8202076480); step 1a built (REV-20261229-B49).
Owner, 2026-12-29: "Tak, najpierw lista": this comes before the new
replica module (#1809, stage A1). Code follows only the Owner's word and the Reviewer's answer.

## Changed by the Reviewer's answer and by step 1a (this section wins over the text below)

- The comparison is a multiset of whole rows, each guard's own, not a check that every line has a
  record. `ord=i/n` numbers a line's actions; the emitter states `n` from the config, apart from the
  loop that writes the records.
- The format is `kind`, then `key=value` fields, not columns by position; `lib-joblist.sh` holds it.
- The option is `--job-list=FILE`, the comparison is `--compare` of each guard: only the guard knows
  what it reads from a line. The capacity guard's render has `--replica-full`, the growth guard's does not.
- 1b: per host, switched on by hand and switched off on that host alone; a difference stops the capacity
  guard for the whole run, with one alarm; the growth guard watches the union of the roots either reading
  understood, never guesses an unknown endpoint, and
  says what is missing. 1c only after an accepted pilot.
- Found by the comparison: for a replica that keeps its own history the growth guard takes the prune of
  the replica's target for a dataset to watch (with several sources, the literal `usb/replica/$s`).
  The list does not. Not changed in 1a.

## The growth guard works from the list (2027-01-01, Owner: "Ruszaj więc ze straznikiem przyrostu")

- One step for this guard, without 1b's switch and second reading; asked of the Reviewer before the merge
  (#1383, issuecomment-8289654643). It only alarms. The capacity guard is unchanged: 1b and 1c stay for it.
- Each config is read on its own. A render that fails or a list that fails `joblist_check` alarms, and the
  other configs are still watched; until now one bad config stopped the whole guard.
- An `unknown` retention record alarms with its line and reason. Its dataset is not watched and no host is
  contacted for it; the rest of that config is. An `unknown` copy is not this guard's matter.
- `growth-guard.sh --compare` is gone: there is no second reading in it. Its parser is `test/growth-lines.awk`,
  held against the list on every fixture, replica shape and growth mutation.
- The prune of a replica's own target is no longer taken for a dataset to watch ("Found by the comparison").

## Problem (read in the code at `e3c8a804`, nothing was run)

- `capacity-guard.sh` (201-330) and `growth-guard.sh` (200-249) render the config to cron text with
  `gen-cron.sh` and parse the shell commands back. Each has its own copy of the tokenizer, and the
  copies differ: the capacity guard's handles backslash escapes and control characters, the other does not.
- `growth-guard.sh` skips a retention line it cannot read (`if (n < 0) next`, `if (skip || i > n) next`)
  without a word: that dataset is then not watched. Whether this ever happened is unknown.
- A replica line over cron's limit hides its engine command; the capacity guard needs `--replica-full` for it.
- `-X` exclusions are read past, so the guard counts an excluded dataset as a source (noted in 1.0.77).
- Other readers of the config or the crontab: `list-replicas`, `show-config`, `list-jobs`, the daily
  report, `clean-relationships.sh`, `zfs-restore.sh`. `parse_ini` cuts a `# note` behind a value,
  `_config_section_dump_raw` keeps it as part of the value.

## Contract

`gen-cron.sh -c CONFIG --job-list` prints facts, one tab-separated record per job line and dataset. The
crontab and the list come from the same resolved entities in the same run of the same parser.

```
#joblist 1
copy     line name engine source recursive atomic target tag exclude disks schedule
prune    line name dataset recursive pattern kind label user@host port key known_hosts cipher options schedule
snap     line name dataset recursive user@host schedule
unknown  line name reason
#end LINES RECORDS
```

- A record is written where the line is written: the emitters of transfers, replicas and retention
  (`emit_send`, `emit_replicas`, `emit_snaponly`, `emit_inline_prune`, `emit_prune_sections`,
  `emit_gfs_prune_sections`, `emit_bookmark_prune`); in the tree these are the only ones that append
  to `JOB_LINES` and `RETAIN_LINES`.
- `line` is the number of the rendered job line. A line with several datasets (a comma list, a
  replica's sources) has several records; `#on-insert` lines have theirs. Every number from 1 to
  LINES must have a record: a total alone would miss one record lost and another doubled.
- `kind` tells snapshots, bookmarks (`-B`) and a prune of a replica's target apart. `disks` is the
  replica's `media_guids`, which today sits in the gate's part of the line, not the engine's.
- The remote fields are the resolved values, one field each, so no reader splits ssh options again.
- `flags` and `ssh_flags` stay free text in the config. They are split once, in the generator; an
  option it does not know gives `unknown`, never a guess.
- A value with a tab or a control character refuses the whole list (rc != 0).
- Missing header or `#end`, a missing line number, or rc != 0: the list is not usable. An empty
  config is a list with `#end 0 0`, not an error.
- The list says what the config wants. Whether the crontab carries it is a separate question; only
  that check still reads the crontab.

## Path map

1. Reads: root renders every trusted `jobs.<host>*.conf`, as both guards do today. The ownership checks
   on the config, `gen-cron.sh` and `lib-cron.sh` stay as they are. Peer `.scope` files: unchanged.
2. What the facts lead to: the capacity guard deletes snapshots by them (which are ours, which are a
   base of a copy). A lost `copy` record could delete a base; an extra `prune` record could delete
   what is not ours. The growth guard only alarms.
3. A config edited between the read and the act: as today, one render per run. No new lock.
4. rc != 0, truncated, `unknown`: the capacity guard deletes nothing and alarms; the growth guard
   judges the datasets it could read and names the job it could not.
5. No ZFS mutation is added or changed. The rendered crontab stays byte for byte the same.

## Steps, each its own package

| step | what changes on a host | way back |
|---|---|---|
| 1a | `--job-list` exists, nobody uses it; `--job-list --compare` prints the differences between the list and the parsed lines | nothing to undo |
| 1b | both guards read the list and still parse the lines; on a difference the capacity guard deletes nothing and alarms, the growth guard watches the union and alarms | the previous release |
| 1c | the line parsers go | the previous release |
| later | `list-replicas`, `show-config`, `list-jobs`, the report and restore move one by one | per reader |

Rendering also reads `settings.ini`, the environment and the account, so a config copied to the lab
is not a full answer. The comparison takes both sides from one render on the host itself, and holds
until the config, these settings or the package change; in 1b it is made on every run. Before 1b it
runs on the lab and, on the Owner's separate word (read-only), on the production hosts, which have
`--compare` from 1a. Every difference is explained first.

`exclude` is carried from 1a, but the capacity guard starts to use it only after 1c, as a change of
its own: it widens what may be deleted.

## Tests

- For every config fixture the suites have: list and parsed lines give the same facts; the rendered
  block is byte-identical to the one before the change.
- Quotes, `$`, backslash, a space and `:` in names; a replica with many sources over cron's limit;
  remote retention with every ssh option; an option the generator does not know.
- A cut list, a missing line number, rc != 0: the capacity guard deletes nothing (real pools, lab).
- Negative control: a record dropped from one emitter must leave its line number missing.

## Not in this step

The replica module, its options and state files, the four readers of `settings.ini`, the windows.

## Questions

1. Reviewer: is a difference in 1b better answered by "delete nothing" (proposed) or by the stricter
   of the two readings per dataset?
2. Reviewer: is a record for every line number enough to prove that no emitter was forgotten?
3. Owner: a word for reading the production configs (read-only) before 1b.
