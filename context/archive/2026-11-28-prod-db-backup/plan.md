# Production Database Backup Implementation Plan

## Overview

Create a full, encrypted, local backup of the production Supabase project: roles, schema, all data including `auth.*` and `storage.*` rows, and the raw files of the `note-images` bucket. Then prove it restores by loading it into a separate scratch Supabase stack on its own ports. The backup is produced by a committed, repeatable script (`scripts/backup-prod.sh`), and the restore is documented in a runbook. Both are rehearsed against the local dev stack before production is touched. `supabase-cli-v3` is waiting on a fresh backup before it changes the CLI.

## Current State Analysis

- No backup has ever been taken. No prior change used `db dump` or did a restore (research, Historical Context). Production is on the Free plan, which has no platform daily backups, and platform backups never include Storage file bytes (`context/archive/2026-10-01-note-image-attachment/change.md:116-117`).
- The tooling is in place: Supabase CLI v2.120.0 via `npx` (same as the CI pin `.github/workflows/ci.yml:39-41`), Docker, the running dev stack (`supabase_db_10x-astro-starter`), `gpg`, and 90 GB free. The repo is linked to production through a session-pooler URL (`supabase/.temp/project-ref`, `supabase/.temp/pooler-url`). No host `psql`/`pg_dump` and no `shellcheck`.
- Production schema = the 8 migrations (`npx supabase migration list --linked` returned 8 rows; research Follow-up).
- Supabase-managed schemas hold four custom objects that `schema.sql` does **not** contain:
  - the trigger `on_auth_user_created` on `auth.users` (`supabase/migrations/20260922120000_campaign_notes_schema.sql:200-202`);
  - the policies `note_images_objects_insert_own_note`, `note_images_objects_select_own_folder` and `note_images_objects_delete_own_folder` on `storage.objects` (`supabase/migrations/20261003120000_note_images.sql:93-116`).
- Dev stack ports in `supabase/config.toml`: shadow 54320, api 54321, db 54322, studio 54323, inbucket 54324, analytics 54327, pooler 54329, edge inspector 8083. Nothing on the host listens on 5433x.
- Unknown resolved by trial in Phase 1: the directory nesting `storage cp -r ss:///note-images <dir>` produces on download (the Phase 1 integrity check depends on it).
- Unknowns that get resolved by trial in Phase 2:
  - whether `storage cp --local` overwrites `storage.objects` rows already restored from `data.sql`;
  - the directory nesting `storage cp -r <dir> ss:///note-images` expects on upload.

## Desired End State

- `bash scripts/backup-prod.sh linked` (run from the repo root) prompts for the database password and the gpg passphrase. It produces `<BACKUP_ROOT>/linked-<YYYYMMDD-HHMMSS>.tar.gz.gpg` plus a summary sidecar `…manifest.txt` with no PII, and leaves no plaintext copy on disk. `BACKUP_ROOT` defaults to `~/backups/noteitdown` and must be outside the repo.
- `local` runs the same pipeline against the dev stack.
- A runbook (`docs/runbooks/backup-restore.md`) restores any such archive into a scratch Supabase stack on ports 54330–54339. That stack runs alongside the dev stack, uses version pins identical to production, and cannot reach production.
- The production backup has been taken and restored. Row counts per table and the object count match the manifest. A production account signs in against the scratch GoTrue, and one of its images downloads through the scratch Storage API. The scratch stack and decrypted copies are then destroyed.
- `context/changes/prod-db-backup/backup-run.md` records the run without PII.

### Key Discoveries:

- `data.sql` from `db dump --data-only --use-copy` already includes `auth.*` and `storage.*` rows and starts with `SET session_replication_role = replica;` (research §2, CLI v2.120.0 dry-run).
- `schema.sql` excludes managed schemas, so the four managed objects must come from a separate `--schema auth,storage` dump (research §2; the guide's remedy for objects on managed schemas).
- In COPY text format, embedded newlines are escaped. One line between `COPY … FROM stdin;` and `\.` is one row, so row counts can be computed offline from `data.sql`.
- Storage access is path-based (RLS folder checks plus `note_images.path`), so object ids and owners are not load-bearing (research §1). Recreating `storage.objects` rows through an upload is acceptable.
- The CLI pins local images from `supabase/.temp/{postgres,gotrue,storage,rest}-version`, and `supabase/.temp/storage-migration` (currently `drop-bucketid-objname-index`) pins how far Storage migrates the `storage` schema. Copying exactly those five files into the scratch workdir gives production version parity. Never copy `project-ref`, `pooler-url` or `linked-project.json`.
- Known restore errors and their documented fixes: `ALTER … OWNER TO "supabase_admin"`, the `cli_login_postgres` grant, `DROP ROLE IF EXISTS cli_login_postgres` (research §4).

## What We're NOT Doing

- No restore into the dev stack (path a); the restore target is the scratch stack only.
- No dedicated restore script; the restore is a documented runbook (decided: "Script + runbook").
- No S3 keys / rclone / aws-cli; Storage is fetched with `supabase storage cp --linked --experimental`.
- Not excluding `auth.sessions` / `auth.refresh_tokens`; the backup is a complete copy (option not selected).
- Not recording dashboard Auth settings (email confirmation, signup, SMTP, redirect URLs) in the manifest (option not selected).
- No retention/rotation, no scheduled or CI backups, no off-site copy.
- No CLI v3 upgrade (owned by `supabase-cli-v3`).
- No restore back into a hosted project.
- No automated tests for the shell script beyond `bash -n`; it is verified by the two rehearsal runs.

## Implementation Approach

Build the backup as one bash script with a `local|linked` target switch. The only flags that differ are `--local`/`--linked` and the password handling. The script stages everything in a `umask 077` working folder, encrypts it, checks that the archive decrypts and lists, and removes the plaintext. Phase 1 proves the script on dev-stack data, which is safe and seeded with one image. Phase 2 writes the scratch-stack runbook and drills it on the Phase 1 archive. That settles the rows-vs-files and path-nesting unknowns before production data is involved. Phase 3 repeats both against production and records the outcome.

## Critical Implementation Details

- **Restore order and transaction.** The restore order is `roles.sql` → `schema.sql` → `managed_objects.sql` → `SET session_replication_role = replica` → `data.sql`. It runs as one `--single-transaction` `psql` with `ON_ERROR_STOP=1` inside the scratch DB container, with files streamed on stdin. Replica mode stops `on_auth_user_created`, `campaigns_seed_note_types` and `notes_detect_relations` from firing during the load, and FK triggers are skipped too.
- **Fallback for rows vs. files.** If uploading over restored `storage.objects` rows fails, delete `storage.objects where bucket_id = 'note-images'` in a replica-mode session before uploading. Storage v1.77.5 protects `storage.objects` against direct deletes with a trigger, and replica mode skips it. The upload then recreates the rows.
- **Scratch safety.** The scratch workdir lives under `BACKUP_ROOT` (outside the repo) and has its own `project_id`, so containers and volumes are separate. Teardown is `stop --no-backup`, because Docker volumes keep production PII otherwise.
- **Plaintext removal.** On Fedora's btrfs (copy-on-write), `rm` is not a secure wipe. Encryption at rest is the protection. The plaintext window is kept as short as the pipeline allows.

## Phase 1: Backup script + local rehearsal

### Overview

Deliver `scripts/backup-prod.sh` and prove the whole backup pipeline against the dev stack, seeded with at least one account, note and image.

### Changes Required:

#### 1. Backup script

**File**: `scripts/backup-prod.sh` (new, executable)

**Intent**: Produce a complete, self-describing, encrypted backup of the target project in one command, failing loudly at the first missing prerequisite or inconsistency. No secret is written to disk or the repo.

**Contract**:

- Invocation: `bash scripts/backup-prod.sh <local|linked>`. It runs from the repo root (it refuses otherwise, because `--linked` reads `supabase/.temp/project-ref`). `set -euo pipefail` and `umask 077`.
- Env: `BACKUP_ROOT` (default `~/backups/noteitdown`). The script refuses if it resolves inside `git rev-parse --show-toplevel`. `SUPABASE_DB_PASSWORD` is used only for `linked`; if it is unset, the script prompts with `read -s` and exports it only to the CLI calls. The gpg passphrase goes through pinentry and is never taken from env or args.
- Preflight: checks for `docker`, `gpg`, `tar` and `sha256sum`, and `npx supabase --version` = 2.120.0 (warn on mismatch). For `local`, `npx supabase status` must succeed. For `linked`, `npx supabase storage ls ss:///note-images --linked --experimental` must succeed, which proves login/token. Otherwise it fails and tells the user to run `npx supabase login`.
- Working folder `<BACKUP_ROOT>/<target>-<YYYYMMDD-HHMMSS>/` containing:
  - `roles.sql` (`--role-only`)
  - `schema.sql` (default)
  - `data.sql` (`--data-only --use-copy`)
  - `managed_schema.sql` (`--schema auth,storage`, schema only)
  - `history_schema.sql` (`--schema supabase_migrations`)
  - `history_data.sql` (`--data-only --schema supabase_migrations`)
  - `managed_objects.sql`
  - `storage/` (bucket download via `storage cp -r ss:///note-images … --experimental`). Layout contract: `storage/note-images/<object name>`, where `<object name>` equals `storage.objects.name`. If the download nests differently, the script normalises it to this layout before the integrity check. The Phase 2 upload command depends on this layout.
  - `MANIFEST.txt`
- `managed_objects.sql`: complete statements extracted from `managed_schema.sql`. The CLI post-processes the dump with `sed -E 's/^CREATE TRIGGER "/CREATE OR REPLACE TRIGGER "/'` and deletes every line starting with `--` (observed in `npx supabase db dump --local --schema auth,storage --dry-run`, v2.120.0). Match:
  - triggers: single lines matching `^CREATE (OR REPLACE )?TRIGGER "[^"]+" .* ON "auth"\."users"`;
  - policies: from a line matching `^CREATE POLICY "[^"]+" ON "storage"\."objects"` through the line ending the statement with `;` (policies span several lines).

  The script fails if any of the four expected names (Current State Analysis) is missing. It warns and lists any extra names; extras are kept.
- Integrity check: the set of downloaded relative file paths under the bucket folder must equal the set of `storage.objects.name` values with `bucket_id = 'note-images'` in `data.sql`'s COPY block. The script fails and lists the differences in either direction.
- `MANIFEST.txt`:
  - target, UTC timestamp, git short SHA, CLI version;
  - production/linked service versions (`supabase/.temp/*-version`, or `npx supabase status` image tags for local);
  - a row count per COPY table in `data.sql`;
  - object count and total bytes;
  - sha256 of every file in the working folder.
- Finish:
  1. `tar -czf - <folder> | gpg --symmetric --no-symkey-cache --cipher-algo AES256 -o <folder>.tar.gz.gpg`.
  2. Verify with `gpg --decrypt --no-symkey-cache … | tar -tz` and confirm that `MANIFEST.txt` and `data.sql` are listed. `--no-symkey-cache` keeps gpg-agent from caching the passphrase, so every decrypt prompts.
  3. Write the sidecar `<folder>.manifest.txt` (target, timestamp, versions, row/object counts, archive sha256, and no per-file paths).
  4. `rm -rf` the working folder only after step 2 passes, and print the archive path. On any failure the working folder is left in place, and its path is printed with a warning that it holds plaintext PII.

#### 2. Command reference

**File**: `CLAUDE.md` (Commands section)

**Intent**: Make the script discoverable next to the other operational commands.

**Contract**: One bullet: `bash scripts/backup-prod.sh <local|linked>`, covering its output location and prerequisites, with a pointer to `docs/runbooks/backup-restore.md` (created in Phase 2).

#### 3. Contract surfaces

**File**: `docs/reference/contract-surfaces.md` (sections "Storage: note-images bucket" and "Trigger functions")

**Intent**: The four managed-object names are now asserted by the backup script. Renaming one in a migration without updating the script breaks backups.

**Contract**: Add a line in each section naming `scripts/backup-prod.sh` as a dependent of `on_auth_user_created` and the three `storage.objects` policy names.

### Success Criteria:

#### Automated Verification:

- Script parses: `bash -n scripts/backup-prod.sh`
- Script is executable and committed: `test -x scripts/backup-prod.sh`
- Script refuses an in-repo backup root: `BACKUP_ROOT=$PWD/tmp-backup bash scripts/backup-prod.sh local` exits non-zero before dumping
- Lint and unit suites stay green: `npm run lint && npm run test:unit`
- The local rehearsal exits 0 and leaves exactly one `local-*.tar.gz.gpg` and its `.manifest.txt` with no plaintext working folder: `ls ~/backups/noteitdown`
- The archive lists `roles.sql`, `schema.sql`, `data.sql`, `managed_schema.sql`, `managed_objects.sql`, `history_schema.sql`, `history_data.sql`, `MANIFEST.txt` and `storage/`: `gpg -d <archive> | tar -tz`
- `managed_objects.sql` in the archive contains all four expected names

#### Manual Verification:

- Before the rehearsal, the dev stack holds at least one account with a note and an uploaded image, created through the app (check for a running dev server first, per lessons.md)
- The manifest's row counts for `auth.users`, `public.campaigns`, `public.notes`, `public.note_images` and `storage.objects` match Studio (`http://localhost:54323`) for the dev stack
- The gpg passphrase prompt appeared via pinentry, and no password or passphrase shows up in shell history or the manifest

**Implementation Note**: After completing this phase and all automated verification passes, pause here for manual confirmation from the human that the manual testing was successful before proceeding to the next phase.

---

## Phase 2: Restore runbook + scratch-stack drill on the rehearsal archive

### Overview

Write the restore runbook and execute it end-to-end on the Phase 1 archive, resolving the rows-vs-files and path-nesting unknowns and folding the outcome back into the runbook (and the script, if download nesting needs a fix).

### Changes Required:

#### 1. Restore runbook

**File**: `docs/runbooks/backup-restore.md` (new)

**Intent**: Give a copy-pasteable, ordered procedure for taking a backup and restoring any archive into an isolated scratch stack, with checks and teardown, so a restore never depends on memory or this plan.

**Contract**: The runbook covers these sections, in order:

1. Prerequisites: Docker, `npx supabase login` for `linked`, the DB password, and the gpg passphrase.
2. Taking a backup.
3. Scratch workdir setup under `<BACKUP_ROOT>/restore-stack/`:
   - `npx supabase init --workdir …`;
   - copy `supabase/config.toml` and rewrite `project_id` to `noteitdown-restore`, with ports per the table below;
   - verify that no `5432x` or `8083` port remains;
   - copy exactly `supabase/.temp/{postgres,gotrue,storage,rest}-version` and `supabase/.temp/storage-migration`, and never `project-ref`, `pooler-url` or `linked-project.json`;
   - start with `npx supabase --workdir <dir> start`.
4. Decrypt to `<BACKUP_ROOT>/restore-<timestamp>/` with `gpg --decrypt --no-symkey-cache`, entering the passphrase from the password manager.
5. Load with `docker exec -i supabase_db_noteitdown-restore psql … --single-transaction -v ON_ERROR_STOP=1` in the Critical Implementation Details order. Includes the known-error fixes from Key Discoveries.
6. Upload the files with `npx supabase --workdir <dir> storage cp -r … ss:///note-images --local --experimental`, plus the rows-vs-files rule as resolved in this phase.
7. Verification. Take all counts right after the upload, before any sign-in or API call, because sign-in writes to `auth.sessions`, `auth.refresh_tokens` and `auth.audit_log_entries`. On a re-count those three tables may only have grown.
   - per-table `select count(*)` against the manifest;
   - the `storage.objects` count;
   - password sign-in via `POST /auth/v1/token?grant_type=password` on port 54331;
   - an authenticated object download through `/storage/v1/object/authenticated/note-images/<path>`.
8. Teardown: `npx supabase --workdir <dir> stop --no-backup`, then remove the decrypted folder.
9. Troubleshooting.

Scratch port map (contract):

| key | dev | scratch |
|---|---|---|
| `db.shadow_port` | 54320 | 54330 |
| `api.port` | 54321 | 54331 |
| `db.port` | 54322 | 54332 |
| `studio.port` | 54323 | 54333 |
| `inbucket.port` | 54324 | 54334 |
| `analytics.port` | 54327 | 54337 |
| `db.pooler.port` | 54329 | 54339 |
| `edge_runtime.inspector_port` | 8083 | 8084 |

#### 2. README pointer

**File**: `README.md` (after "Using a cloud Supabase project instead")

**Intent**: Point operators of a hosted project at the backup procedure.

**Contract**: A short "Backing up the hosted project" subsection that links the runbook and states that backups live outside the repo, encrypted.

#### 3. Script fixes from the drill (conditional)

**File**: `scripts/backup-prod.sh`

**Intent**: If the drill shows the upload needs a different layout than the archive provides, or a dump flag misbehaves, fix the script and re-run the Phase 1 rehearsal.

**Contract**: The archive keeps the Phase 1 layout `storage/note-images/<object name>`. Upload-side nesting is handled in the runbook's upload command, not by changing the archive layout.

### Success Criteria:

#### Automated Verification:

- The scratch stack starts while the dev stack is still running: `npx supabase --workdir <BACKUP_ROOT>/restore-stack status` shows API 54331 / DB 54332, and `npx supabase status` still shows 54321 / 54322
- The scratch workdir has no `project-ref` or `pooler-url`: `ls <BACKUP_ROOT>/restore-stack/supabase/.temp`
- The single-transaction restore exits 0
- Every per-table row count in the scratch DB equals the archive's `MANIFEST.txt`
- The `storage.objects` count for `note-images` in the scratch DB equals the manifest object count after upload
- The four managed objects exist in the scratch DB (`pg_trigger` on `auth.users`, `pg_policies` on `storage.objects`)
- An authenticated GET of one restored object path returns HTTP 200 with the same sha256 as the manifest
- After teardown, no `noteitdown-restore` container or volume remains: `docker ps -a` and `docker volume ls` filtered by `noteitdown-restore`
- The dev stack is untouched afterwards: `npm run test:integration` passes

#### Manual Verification:

- Password sign-in with the seeded dev account succeeds against the scratch GoTrue (port 54331)
- The runbook records which rows-vs-files branch happened (direct upload over restored rows vs. delete-then-upload), and following it from top to bottom needs no step that isn't written down

**Implementation Note**: After completing this phase and all automated verification passes, pause here for manual confirmation from the human that the manual testing was successful before proceeding to the next phase.

---

## Phase 3: Production backup + restore verification

### Overview

Take the real production backup, restore it into the scratch stack via the runbook, verify it, tear down, and record the run.

### Changes Required:

#### 1. Production run (no code change)

**Intent**: Run `bash scripts/backup-prod.sh linked` with the user entering the DB password and gpg passphrase, then follow the runbook end-to-end on the resulting archive.

**Contract**:

- The archive is at `~/backups/noteitdown/linked-<timestamp>.tar.gz.gpg`, and the user keeps the passphrase in their password manager.
- The decrypted folder and the scratch volumes are destroyed at the end.
- The `managed_objects.sql` drift result (expected four, plus any extras) is noted.

#### 2. Run record

**File**: `context/changes/prod-db-backup/backup-run.md` (new)

**Intent**: Leave a non-PII audit trail that a verified production backup exists, which `supabase-cli-v3` can point to.

**Contract**: The record holds:

- the date/time (UTC), git SHA, CLI version and production service versions;
- the archive file name and sha256;
- row counts per table, and the object count and bytes;
- the drift-check outcome;
- the rows-vs-files branch taken;
- the verification results (counts match, sign-in OK, image fetch OK, teardown done).

It contains no emails, user ids, object paths or credentials.

#### 3. Hand-off note to the CLI upgrade

**File**: `context/changes/supabase-cli-v3/change.md` (Notes)

**Intent**: The script relies on v2 flags (`--linked`, `storage cp --experimental`) that v3 deprecates. The upgrade must re-verify it.

**Contract**: One bullet: re-run the Phase 1 local rehearsal of `scripts/backup-prod.sh` under v3 and switch flags to `--remote` where needed. It points to `context/changes/prod-db-backup/backup-run.md`.

### Success Criteria:

#### Automated Verification:

- `bash scripts/backup-prod.sh linked` exits 0, and the drift check reports all four managed objects present
- The integrity check passes, with downloaded bucket paths equal to the `storage.objects` names in `data.sql`
- The single-transaction restore into the scratch stack exits 0
- Every per-table row count and the object count in the scratch DB equal the production `MANIFEST.txt`
- An authenticated GET of one restored object returns HTTP 200 with a sha256 matching the manifest
- After teardown, no plaintext backup folder exists under `~/backups/noteitdown` (only `*.tar.gz.gpg` + `*.manifest.txt`), and no `noteitdown-restore` container/volume remains
- `git status` shows no backup artefacts inside the repo
- `backup-run.md` contains no `@` email addresses or UUIDs: `grep -E '@|[0-9a-f]{8}-[0-9a-f]{4}-' context/changes/prod-db-backup/backup-run.md` returns nothing

#### Manual Verification:

- The user signs in with their production account against the scratch GoTrue (port 54331) and gets an access token
- One of that account's images downloads through the scratch Storage API and opens as the expected picture
- The user has stored the gpg passphrase safely and confirms the archive location is not inside a synced/shared folder
- The restore decrypt prompted for the passphrase (no agent cache), and the passphrase was pasted from the password manager

**Implementation Note**: After completing this phase and all automated verification passes, pause here for manual confirmation from the human that the manual testing was successful before proceeding to the next phase.

---

## Testing Strategy

### Unit Tests:

- None. The deliverable is a bash script and docs with no TypeScript surface. `npm run lint && npm run test:unit` only confirm nothing else regressed.

### Integration Tests:

- The two end-to-end rehearsals are the integration tests: local dev stack (Phases 1–2), then production (Phase 3). Each one passes through backup, encryption, decryption, scratch restore, count comparison, sign-in and object fetch.
- `npm run test:integration` after Phase 2 confirms the dev stack was not modified by the scratch drill.

### Manual Testing Steps:

1. Seed the dev stack with an account, a note and an image through the app.
2. Run `bash scripts/backup-prod.sh local` and confirm that only the encrypted archive and sidecar remain.
3. Follow `docs/runbooks/backup-restore.md` on that archive and confirm the counts, sign-in and image fetch on ports 54331/54332 while the dev stack keeps running.
4. Tear down and confirm no `noteitdown-restore` containers or volumes remain.
5. Repeat 2–4 with `linked` against production, signing in with a real production account.

## Performance Considerations

The data volume is small (a hobby-scale Free-plan project). `storage cp` runs with the CLI's default `--jobs`, and the script prints the object count first, so a large bucket is noticed early. The session pooler on 5432 is used, not the transaction pooler (research §3).

## Migration Notes

None. No schema change. The production database is only read: dump and `storage cp` downloads.

## References

- Related research: `context/changes/prod-db-backup/research.md`
- Managed objects: `supabase/migrations/20260922120000_campaign_notes_schema.sql:200-202`, `supabase/migrations/20261003120000_note_images.sql:93-116`
- Bucket row: `supabase/migrations/20261003120000_note_images.sql:8-10`
- Dev ports: `supabase/config.toml:10,29,31,41,91,102,365,374`
- CLI pin: `.github/workflows/ci.yml:39-41`
- Accepted risk "backups don't cover Storage": `context/archive/2026-10-01-note-image-attachment/change.md:116-117`
- Downstream: `context/changes/supabase-cli-v3/change.md`
- Docs: https://supabase.com/docs/guides/platform/migrating-within-supabase/backup-restore, https://supabase.com/docs/guides/self-hosting/restore-from-platform

## Progress

> Convention: `- [ ]` pending, `- [x]` done. Append ` — <commit sha>` when a step lands. Do not rename step titles. See `references/progress-format.md`.

### Phase 1: Backup script + local rehearsal

#### Automated

- [x] 1.1 Script parses: `bash -n scripts/backup-prod.sh` — ed25eca
- [x] 1.2 Script is executable and committed — ed25eca
- [x] 1.3 Script refuses an in-repo backup root — ed25eca
- [x] 1.4 Lint and unit suites stay green — ed25eca
- [x] 1.5 Local rehearsal exits 0 and leaves only the encrypted archive and sidecar — ed25eca
- [x] 1.6 Archive lists all dump files, MANIFEST.txt and storage/ — ed25eca
- [x] 1.7 managed_objects.sql contains all four expected names — ed25eca

#### Manual

- [x] 1.8 Dev stack seeded with an account, note and image before the rehearsal — ed25eca
- [x] 1.9 Manifest row counts match Studio for the dev stack — ed25eca
- [x] 1.10 Passphrase via pinentry; no secret in shell history or manifest — ed25eca

### Phase 2: Restore runbook + scratch-stack drill on the rehearsal archive

#### Automated

- [x] 2.1 Scratch stack starts on 54331/54332 alongside the dev stack — 9b04237
- [x] 2.2 Scratch workdir has no project-ref or pooler-url — 9b04237
- [x] 2.3 Single-transaction restore exits 0 — 9b04237
- [x] 2.4 Per-table row counts equal the manifest — 9b04237
- [x] 2.5 storage.objects count equals the manifest object count after upload — 9b04237
- [x] 2.6 Four managed objects exist in the scratch DB — 9b04237
- [x] 2.7 Authenticated GET of a restored object returns 200 with matching sha256 — 9b04237
- [x] 2.8 No noteitdown-restore container or volume after teardown — 9b04237
- [x] 2.9 Dev stack untouched: integration tests pass — 9b04237

#### Manual

- [x] 2.10 Seeded dev account signs in against the scratch GoTrue — 9b04237
- [x] 2.11 Runbook records the rows-vs-files branch and is complete top to bottom — 9b04237

### Phase 3: Production backup + restore verification

#### Automated

- [x] 3.1 Linked backup exits 0 with all four managed objects present — 830dbc5
- [x] 3.2 Integrity check passes (bucket paths equal storage.objects names) — 830dbc5
- [x] 3.3 Single-transaction restore into the scratch stack exits 0 — 830dbc5
- [x] 3.4 Row and object counts in the scratch DB equal the production manifest — 830dbc5
- [x] 3.5 Authenticated GET of a restored object returns 200 with matching sha256 — 830dbc5
- [x] 3.6 No plaintext backup folder or scratch container/volume remains — 830dbc5
- [x] 3.7 No backup artefacts inside the repo — 830dbc5
- [x] 3.8 backup-run.md contains no emails or UUIDs — 830dbc5

#### Manual

- [x] 3.9 Production account signs in against the scratch GoTrue — 830dbc5
- [x] 3.10 One of that account's images downloads and opens correctly — 830dbc5
- [x] 3.11 Passphrase stored safely; archive not in a synced/shared folder — 830dbc5
- [x] 3.12 Restore decrypt prompted; passphrase pasted from the password manager — 830dbc5
