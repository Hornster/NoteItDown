<!-- PLAN-REVIEW-REPORT -->
# Plan Review: Production Database Backup Implementation Plan

- **Plan**: context/changes/prod-db-backup/plan.md
- **Mode**: Deep (verification run inline: CLI dry-run, `.temp` inventory, config ports, gpg capabilities)
- **Date**: 2026-11-28
- **Verdict**: REVISE → SOUND after triage (all 5 findings fixed in plan)
- **Findings**: 0 critical, 3 warnings, 2 observations

## Verdicts

| Dimension | Verdict |
|-----------|---------|
| End-State Alignment | PASS |
| Lean Execution | PASS |
| Architectural Fitness | PASS |
| Blind Spots | WARNING |
| Plan Completeness | WARNING |

## Grounding

Grounding: 6/6 paths ✓ (`scripts/`, `CLAUDE.md`, `README.md` "Using a cloud Supabase project instead", `docs/reference/contract-surfaces.md`, `context/changes/supabase-cli-v3/change.md`, `supabase/config.toml`; `docs/runbooks/` is new as planned), 5/5 symbols ✓ (`on_auth_user_created` + 3 policy names in contract-surfaces; all 8 dev ports match `config.toml`), brief↔plan ✓, Progress↔Phase ✓ (10/11/11 criteria mapped). Contract surfaces touched: "Storage: note-images bucket" and "Trigger functions". The plan reports their current shape correctly and adds only a dependent note, with no rename.

## Findings

### F1 — Trigger extraction pattern misses the CLI's `CREATE OR REPLACE TRIGGER`

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Plan Completeness
- **Location**: Phase 1 §1 — `managed_objects.sql` contract
- **Detail**: The plan extracts "every complete `CREATE TRIGGER … ON "auth"."users"`" statement. `npx supabase db dump --local --schema auth,storage --dry-run` (CLI v2.120.0) shows the CLI post-processes the dump with `sed -E 's/^CREATE TRIGGER "/CREATE OR REPLACE TRIGGER "/'`, so `managed_schema.sql` contains `CREATE OR REPLACE TRIGGER "on_auth_user_created" …`. A literal match finds nothing and the drift check fails Phase 1 every time. The same script also deletes every line starting with `--`, which is useful for extraction because no comment lines are left between statements. Policies stay `CREATE POLICY` and span several lines.
- **Fix**: Specify the match as `^CREATE (OR REPLACE )?TRIGGER "[^"]+" .* ON "auth"\."users"` (single line) and `^CREATE POLICY "[^"]+" ON "storage"\."objects"` through the terminating `;` (multi-line), and cite the dry-run.
- **Decision**: FIXED (fix in plan)

### F2 — Restore verification decrypts from the gpg-agent cache, so the stored passphrase is never tested

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Blind Spots
- **Location**: Phase 1 §1 Finish step 2; Phase 2 runbook step 4; Phase 3 manual criteria
- **Detail**: `gpg --symmetric` caches the passphrase in gpg-agent (default TTL 10 min, refreshed on use). The script's verify step and a restore drill run soon after both decrypt silently from the cache. Phase 3 can therefore pass every criterion while the passphrase in the password manager is wrong or mistyped. The plan's own Open Risks say a lost passphrase makes the backup unrecoverable. gpg 2.4.9 on this host supports `--no-symkey-cache`.
- **Fix**: Encrypt and decrypt with `--no-symkey-cache` in the script and the runbook. Add a Phase 3 manual criterion: "the restore decrypt prompted for the passphrase, which was pasted from the password manager".
- **Decision**: FIXED (fix in plan)

### F3 — Version parity omits `supabase/.temp/storage-migration`

- **Severity**: ⚠️ WARNING
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Blind Spots
- **Location**: Key Discoveries (version pins); Phase 2 runbook step 3
- **Detail**: The plan copies only `{postgres,gotrue,storage,rest}-version`. `supabase/.temp/` also contains `storage-migration` (`drop-bucketid-objname-index`), which pins how far the Storage container migrates the `storage` schema to match the linked project. Without it, the scratch Storage may migrate past production's point. The `storage.*` table layout can then differ from the production `data.sql` COPY columns, and the dev stack (which has the pin) would no longer be identical to scratch either. `linked-project.json`, `project-ref` and `pooler-url` must still not be copied.
- **Fix**: Copy the four `*-version` files plus `storage-migration`, list the exact five names in Key Discoveries and the runbook, and keep the explicit "never copy" list (`project-ref`, `pooler-url`, `linked-project.json`).
- **Decision**: FIXED (fix in plan)

### F4 — Bucket download nesting is "resolved in Phase 2" but gates Phase 1

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Plan Completeness
- **Location**: Current State Analysis (unknowns); Phase 2 §3
- **Detail**: The integrity check (downloaded paths = `storage.objects.name`) runs inside the Phase 1 script, and criterion 1.5 needs exit 0. The download-side nesting of `storage cp -r` is therefore settled in Phase 1, not Phase 2. Only the upload-side nesting and the rows-vs-files question belong to Phase 2. As written, an implementer may treat a Phase 1 integrity failure as a deferred Phase 2 item.
- **Fix**: Move "download nesting" to a Phase 1 unknown, and state the `storage/note-images/<object name>` layout contract in Phase 1 §1 rather than in Phase 2 §3.
- **Decision**: FIXED (fix in plan)

### F5 — The count oracle can be changed by the verification steps themselves

- **Severity**: 💡 OBSERVATION
- **Impact**: 🏃 LOW — quick decision; fix is obvious and narrowly scoped
- **Dimension**: Blind Spots
- **Location**: Phase 2 runbook step 7; criteria 2.4 / 3.4
- **Detail**: "Every per-table row count equals the manifest" includes `auth.sessions`, `auth.refresh_tokens` and `auth.audit_log_entries`. The password sign-in in the same step writes to all three. The order in step 7 happens to put counts first, but the plan never states the dependency. A runbook reader who signs in first, or re-runs the counts after debugging, sees a false mismatch.
- **Fix**: In runbook step 7, state "take all counts immediately after the upload, before any sign-in or API call", and allow `auth.sessions`/`auth.refresh_tokens`/`auth.audit_log_entries` to grow on any re-count.
- **Decision**: FIXED (fix in plan)
