# B35 F6 design: apt reachability never proves BLOCK (REV-20261218-B35, class repeated)

**Invariant.** `install.sh --check` reports a package as BLOCK only from a fact the install cannot change by itself. The apt part is read only. It sees today's package lists, never the lists after `apt-get update`. So no apt reachability result is BLOCK. A required package apt cannot fetch now (no candidate, or a 404) is MAY BLOCK; an optional one goes on without it. Provenance is not inferred from a URL at all (`pool/` names no suite, F6).

**Why no BLOCK, not a finer proof.** `apt_install_with_fallback` (deploy.sh:3946) runs `apt-get update || true`: a dead suite fails, and the live suites are still refreshed. A file whose only listed origin today is a dead suite may come from a live suite after the update. Only the install itself can learn that. Even a provenance read from `apt-cache policy` (origin = uri + suite) proves "dead today", not "dead after update".

**Path map (every reader of what changes).**
1. `audit_apt_sources` (deploy.sh:5646): unchanged checks. It reports each dead `uri suite` pair as FOUND ("apt-get update fails on it"). It stops setting `DEAD_SOURCES`; the variable and its reset go.
2. `audit_apt_reach` (deploy.sh:5583): the `dead` flag, the `${u%%/pool/*}` match and the `warn_block` branch go. A required 404 is `warn_may`, an optional one a plain warn. Texts are otherwise unchanged.
3. `warn_block` / `AUDIT_BLOCK_LIST` / the BLOCK summary line (deploy.sh:296-317) stay, now with no caller in this audit. No other caller exists today; the category stays for facts that are permanent (it costs one line).
4. The exit code is unchanged: every kind still counts in `PROBLEMS` (`warn`, deploy.sh:289). The real install path is not touched.
5. Tests (`test/install/run.sh` B35): the Reviewer's shared-archive case (buster dead + bookworm live, mbuffer pool 404) is kept as the regression and expects MAY BLOCK, no BLOCK. The current "dead source -> BLOCK" case changes to MAY BLOCK plus FOUND for the source. The negative control runs the regression on a0a3a6d1.
6. CHANGELOG B35 apt bullet: "BLOCK only when its own source is dead" becomes "never BLOCK; a dead source is listed as found".

**Not chosen.** Option B: keep BLOCK when `apt-cache policy` lists every origin of the candidate as a dead `uri|suite` pair. That proves only today's lists (above), and it parses one more apt output format.
