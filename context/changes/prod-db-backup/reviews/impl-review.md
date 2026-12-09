<!-- IMPL-REVIEW-REPORT -->

# Implementation Review: Production Database Backup Implementation Plan

- **Plan**: context/changes/prod-db-backup/plan.md
- **Scope**: Full plan
- **Reviewed phases**: 1, 2, 3
- **Date**: 2026-12-09
- **Verdict**: NEEDS ATTENTION
- **Findings**: 0 critical, 5 warnings, 5 observations

## Verdicts

| Dimension           | Verdict |
| ------------------- | ------- |
| Plan Adherence      | WARNING |
| Scope Discipline    | PASS    |
| Safety & Quality    | WARNING |
| Architecture        | PASS    |
| Pattern Consistency | WARNING |
| Success Criteria    | PASS    |

## Success criteria evidence

Re-run during this review (2026-12-09):

- 1.1 `bash -n scripts/backup-prod.sh`: PASS.
- 1.2 `test -x`, git mode 100755: PASS.
- 1.3 `BACKUP_ROOT=$PWD/tmp-backup bash scripts/backup-prod.sh local` exits 1 before dumping and creates no folder: PASS.
- 1.4 `npm run lint`: exit 0. `npm run test:unit`: 176/176 pass.
- 2.9 `npm run test:integration`: 133/133 pass.
- 2.8 / 3.6: no `noteitdown-restore` containers or volumes. `~/backups/noteitdown` holds only `*.tar.gz.gpg`, `*.manifest.txt` and `restore-stack/`. `restore-stack/supabase/.temp` holds no `project-ref`, `pooler-url` or `linked-project.json`.
- 3.7: `git status` shows no backup artefacts.
- 3.8: the grep for emails and UUIDs on `backup-run.md` returns nothing.
- The Phase 3 `supabase services -o json` jq filters were checked against live output. 4 remote versions returned; no stale pins.

Not re-runnable without the passphrase or DB password: 1.5–1.7, 2.1–2.7, 3.1–3.5. Evidence for these is `backup-run.md` and the sidecar manifests on disk. Manual items have matching evidence in `backup-run.md`.

## Findings

### F1 — Runbook teardown with an empty `$SCRATCH` wipes the dev stack

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Safety & Quality
- **Location**: docs/runbooks/backup-restore.md:271 (also 83-84, 165, 182, 225)
- **Detail**: Every scratch command passes `--workdir "$SCRATCH"`. The variables come from section 0 and are lost in a new terminal. In this review, `npx supabase --workdir "" status` run from the repo root resolved to the **dev stack** (DB 54322). `stop --no-backup` with an empty `$SCRATCH` would therefore stop the dev stack and delete its Docker volumes. Scratch `start` or `storage cp` would likewise act on the dev stack.
- **Fix**: Use `${SCRATCH:?}` in every scratch `--workdir`, plus a guard step that checks `project_id = "noteitdown-restore"` in `$SCRATCH/supabase/config.toml` before start and stop.
- **Decision**: FIXED — every scratch `--workdir` now uses `"${SCRATCH:?}"`. A `grep -qx 'project_id = "noteitdown-restore"' … &&` guard is chained before `start` (3.6) and `stop --no-backup` (8), and a re-paste note was added. Guard checked: unset → aborts; repo root → rc 1; scratch → runs.

### F2 — A missing `storage.objects` COPY block passes as an empty bucket

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Safety & Quality
- **Location**: scripts/backup-prod.sh:150-172, 259-276
- **Detail**: If `data.sql` has no `COPY "storage"."objects" (` header (after a CLI or pg_dump format change, e.g. the planned CLI v3 upgrade), `bucket_object_names` prints nothing. `OBJECT_COUNT` is then 0 and the download is skipped. The integrity check compares empty with empty and passes. The result is a "verified" archive with no images and `objects: 0`.
- **Fix**: In the awk, track `seen` and `END { if (!seen) exit 3 }` so the pipeline fails. Optionally cross-check `OBJECT_COUNT` against the `storage.objects` row count.
- **Decision**: FIXED — added a `seen` sentinel plus an `END { if (!seen) … exit 3 }` in `bucket_object_names`. Tested on fixtures: no block → rc 3; valid → names, rc 0; missing columns → rc 2; header with no rows → rc 0 (genuine empty bucket still passes).

### F3 — Errors inside `SUMMARY=$( … )` are silently ignored

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Safety & Quality
- **Location**: scripts/backup-prod.sh:286-308
- **Detail**: Bash clears errexit inside command substitutions. Confirmed: `S=$(echo a; false; echo b)` under `set -euo pipefail` survives. A failure in `copy_row_counts`, `service_versions` (jq, docker) or `git` leaves that manifest section blank, and the script still exits 0. A blank row-count section makes runbook 7.1 print `ROW COUNTS: OK` without having checked anything.
- **Fix**: Add `shopt -s inherit_errexit` after `set -euo pipefail`, and assert that the row-count section is non-empty before writing `MANIFEST.txt`.
- **Decision**: FIXED — added `shopt -s inherit_errexit`. `ROW_COUNTS`/`HISTORY_COUNTS` are precomputed with `|| die` on empty, and SUMMARY echoes them. Verified: `bash -n`; a failing substitution now exits 1; the in-repo refusal still works. Full local rehearsal (needs the passphrase) is left to the user.

### F4 — Plaintext PII left on disk after any failure (including a cancelled passphrase)

- **Severity**: ⚠️ WARNING
- **Impact**: 🔎 MEDIUM — real tradeoff; pause to reason through it
- **Dimension**: Safety & Quality
- **Location**: scripts/backup-prod.sh:51-62 (plan line 106)
- **Detail**: Per the plan, every failure leaves `$BACKUP_ROOT/<NAME>/` in place: emails, password hashes and user images in plaintext, mode 700. This includes the most likely failures: a cancelled or mistyped gpg passphrase at step 6, and Ctrl-C. The script only prints a warning. This is a plan-level choice the implementation followed faithfully. On btrfs the plan already notes that `rm` is not a secure wipe, so the longer the folder stays, the worse.
- **Fix A ⭐ Recommended**: Delete `$WORK` on failure by default; keep it only with an opt-in `KEEP_WORK=1` for debugging.
  - Strength: The data can always be re-dumped, so keeping it buys little. Matches the plan's "plaintext window as short as the pipeline allows".
  - Tradeoff: Debugging a failed dump needs a second run with `KEEP_WORK=1`.
  - Confidence: HIGH — a few lines in `on_exit`.
  - Blind spot: A Ctrl-C during `rm -rf` itself can still leave partial files.
- **Fix B**: Keep the planned behaviour and accept it as a risk (operator deletes after reading the warning).
  - Strength: No change; follows the plan as reviewed.
  - Tradeoff: Plaintext PII persists until someone acts on a terminal warning.
  - Confidence: MEDIUM — relies on operator discipline.
  - Blind spot: Failed runs that nobody watched to the end.
- **Decision**: FIXED via Fix A. This deliberately departs from plan line 106 ("On any failure the working folder is left in place").
  - `on_exit` deletes `$WORK` on failure unless `KEEP_WORK=1`, and falls back to the PII warning if the `rm` fails.
  - `trap 'exit 130' INT` and `trap 'exit 143' TERM HUP` route signals through `on_exit`, and `on_exit` ignores INT/TERM/HUP while it runs.
  - The F8 collision case is folded in: `WORK` is assigned only after `mkdir` succeeds.
  - Header Env docs and runbook section 2 are updated.
  - Harness-tested: failure → removed; `KEEP_WORK=1` → kept; success → untouched; SIGINT/SIGTERM → removed; process-group Ctrl-C ×1 and ×2 → removed.

### F5 — Runbook puts the production account password on `jq` argv

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Safety & Quality
- **Location**: docs/runbooks/backup-restore.md:228
- **Detail**: `jq -n --arg e "$EMAIL" --arg p "$PASS" …` exposes a real production password in `ps` and `/proc/<pid>/cmdline` while jq runs. The script itself carefully keeps the DB password off argv.
- **Fix**: `EMAIL=$EMAIL PASS=$PASS jq -n '{email:env.EMAIL,password:env.PASS}'`.
- **Decision**: FIXED — runbook 7.2 now passes the credentials through jq's environment. The JSON was checked identical to the `--arg` form, including quotes and backslashes.

### F6 — Production archive manifest records stale versions; the fix was added after the run

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Plan Adherence
- **Location**: scripts/backup-prod.sh:99-109, 204-211; context/changes/prod-db-backup/backup-run.md
- **Detail**: Documented DRIFT: the plan said to read linked versions from `supabase/.temp`. Phase 3 switched to live `supabase services -o json` after production was upgraded on resume. The archive `linked-20261209-191200` was taken before that change (git `9b04237`), so its manifest holds the stale versions. `backup-run.md` flags this as a known defect, with an authoritative table. The new code path has not run end to end in a linked backup. This review checked its jq filters against live output, and they work.
- **Fix**: Nothing now. The next linked backup (or the `supabase-cli-v3` rehearsal already queued in its change.md) exercises the path end to end.
- **Decision**: ACCEPTED — no code change. The drift is documented in `backup-run.md`, and the jq filters were checked against live `supabase services` output. The next linked backup or the `supabase-cli-v3` rehearsal closes the end-to-end gap.

### F7 — Two committed markdown files fail Prettier

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Pattern Consistency
- **Location**: docs/runbooks/backup-restore.md (troubleshooting table ~291-292), context/changes/prod-db-backup/backup-run.md
- **Detail**: `npx prettier --check` warns on both files. lint-staged runs `prettier --write` on `*.md` at commit, so these went in without the hook's formatting.
- **Fix**: `npx prettier --write docs/runbooks/backup-restore.md context/changes/prod-db-backup/backup-run.md`.
- **Decision**: FIXED — `npx prettier --write` on the runbook and `backup-run.md` (table padding only). Re-run at the end of triage after the later runbook edits.

### F8 — Small script robustness nits

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Safety & Quality
- **Location**: scripts/backup-prod.sh:113-119, 148-160, 227-229, 266-268, 275-276, 312
- **Detail**:
  - `comm` runs in the user's locale on `LC_ALL=C`-sorted input (spurious diffs or a sort-order error on non-ASCII names).
  - `WORK` is set before the "already exists" check, so a name collision prints the "plaintext PII, delete it" warning for a folder this run did not create.
  - `GPG_TTY=$(tty || true)` yields the literal `not a tty`.
  - `read -rsp` without `IFS=` strips leading and trailing spaces from the password.
  - `unesc` maps `\r` `\b` `\f` `\v` to bare letters.
  - The failure-path `tail` of `storage cp` output can print object paths with user ids.
  - `! -name MANIFEST.txt` would also skip hashing an object with that name.
  - None of these bite with today's UUID path names.
- **Fix**: `LC_ALL=C comm`, assign `WORK` after `mkdir` succeeds, `IFS= read -rsp`, and drop the rest unless touched anyway.
- **Decision**: FIXED — `LC_ALL=C comm`, `IFS= read -rsp`, `GPG_TTY` only when `tty -s` succeeds, UUIDs masked as `<uuid>` in the `storage cp` failure tail. The collision part was fixed under F4. The UUID-name edge cases (`unesc` control chars, an object named MANIFEST.txt) were left as is. Each edit was checked on its own.

### F9 — Linked backup never shows which project it dumps

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Safety & Quality
- **Location**: scripts/backup-prod.sh:97-118
- **Detail**: If the repo is linked to the wrong project, the script silently produces a "linked" backup of that project. The project ref is not PII, but it appears neither on the terminal before the password prompt nor in the manifest.
- **Fix**: Log `supabase/.temp/project-ref` before the password prompt and add it to the manifest/sidecar.
- **Decision**: FIXED — a linked run now dies without `supabase/.temp/project-ref`, logs `Linked project: <ref>` before the password prompt, and writes `project_ref:` into MANIFEST.txt and the sidecar. `bash -n` passes, and the SUMMARY line was checked with and without a ref.

### F10 — Doc nits: stale history note and unconditional pin refresh

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Pattern Consistency
- **Location**: CLAUDE.md:37; docs/runbooks/backup-restore.md:65-78
- **Detail**:
  - CLAUDE.md's bullet ends "(added in Phase 2 of `prod-db-backup`)", which is change history in a permanent file and now redundant.
  - Runbook 3.5 runs `supabase link` and copies production pins unconditionally, though its comment says to do so only for hosted-project archives. For a `local` archive this pins the scratch stack to production versions rather than those in the archive's manifest.
  - The `.temp` safety check there is a manual `ls` rather than an assertion.
- **Fix**: Drop the parenthetical. Make 3.5 conditional on `linked-*` archives. Replace the `ls` with `! ls "$SCRATCH"/supabase/.temp/{project-ref,pooler-url,linked-project.json} 2>/dev/null`.
- **Decision**: FIXED. CLAUDE.md parenthetical dropped and replaced with a one-line note on `KEEP_WORK=1` (F4 behaviour). Runbook 3.5 runs `link`/`services` only for `linked-*` archives. A loop now prints STOP if `project-ref`, `pooler-url` or `linked-project.json` is in the scratch `.temp`. Checked: silent on the real scratch workdir, fires on the repo's `.temp`.

## Triage summary (2026-12-09)

| Outcome  | Findings                                    | Count |
| -------- | ------------------------------------------- | ----- |
| Fixed    | F1, F2, F3, F4 (Fix A), F5, F7, F8, F9, F10 | 9     |
| Accepted | F6                                          | 1     |

Post-triage checks: `bash -n scripts/backup-prod.sh` OK; `npm run lint` OK; `npm run test:unit` 176/176; `prettier --check` clean on all changed markdown.

Post-triage rehearsal (user, 2026-12-09): `bash scripts/backup-prod.sh local` with the patched script completed OK. It produced `local-20261209-200130.tar.gz.gpg` and its `.manifest.txt`, with no plaintext folder left behind and the manifest row-count section filled in. F4 departs from plan line 106 on purpose: failed runs now delete the plaintext working folder unless `KEEP_WORK=1`.
