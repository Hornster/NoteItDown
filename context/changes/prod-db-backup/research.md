---
date: 2026-11-28T18:16:56+01:00
researcher: Claude (Opus 5.5) with two Sonnet research subagents
git_commit: 44937cf
branch: prod-db-backup
repository: NoteItDown
topic: "Full local backup of the production Supabase project (auth users, data, schema, Storage bucket files), restorable into local Supabase"
tags: [research, supabase, backup, restore, storage, auth, cli]
status: complete
last_updated: 2026-11-28
last_updated_by: Claude (Opus 5.5)
last_updated_note: "Follow-up: user ran `supabase migration list --linked`; 8 rows returned, resolving Open Question 1"
---

# Research: Full local backup of the production Supabase project

**Date**: 2026-11-28T18:16:56+01:00
**Researcher**: Claude (Opus 5.5), with Sonnet subagents for codebase inventory and Supabase docs
**Git Commit**: 44937cf
**Branch**: prod-db-backup
**Repository**: NoteItDown

## Research Question

Get the production database — all users, data, schema, and the data in Storage buckets — so it can be recreated fully in a local Supabase. Verify what is needed to do that, and in what format it should be downloaded and saved so a local Supabase can restore it.

## Summary

A full backup consists of **two separate artefacts**, because Supabase database dumps do not contain Storage file bytes (docs: https://supabase.com/docs/guides/platform/backups; already recorded as an accepted risk at `context/archive/2026-10-01-note-image-attachment/change.md:116-117`):

1. **Database: plain-text SQL files produced by `supabase db dump`** (the CLI wraps `pg_dump` in a container; plain SQL is the only output format its flags offer — observed in `npx supabase db dump --help`, CLI v2.120.0). The officially documented split is three files: `roles.sql` (`--role-only`), `schema.sql` (default), `data.sql` (`--data-only --use-copy`), from https://supabase.com/docs/guides/platform/migrating-within-supabase/backup-restore. In the installed CLI v2.120.0, `data.sql` **does include** `auth.*` (users with `encrypted_password`, identities, sessions, refresh tokens) and `storage.*` rows (`storage.buckets`, `storage.objects` metadata), and excludes `auth.schema_migrations`, `storage.migrations`, `supabase_functions.migrations` and the platform schemas listed in the dry-run (verified with `supabase db dump --local --data-only --use-copy --dry-run`). `schema.sql` excludes managed schemas (`auth`, `storage`, …), so the `on_auth_user_created` trigger on `auth.users` and the `storage.objects` RLS policies are **not** in `schema.sql`; locally they come back from this repo's migrations (`supabase/migrations/20260922120000_campaign_notes_schema.sql:200-202`, `supabase/migrations/20261003120000_note_images.sql:93-116`).
2. **Storage: the raw object files of bucket `note-images`**, downloaded with `supabase storage cp -r ss:///note-images <dir> --linked --experimental` (flags present in CLI v2.120.0 `storage cp --help`), or via the S3 protocol (rclone/aws-cli). Restoring them locally must go **through the Storage API** (`storage cp … --local`, or local S3 at `http://127.0.0.1:54321/storage/v1/s3`). The self-hosting guide says copying files directly into the storage volume does not work (https://supabase.com/docs/guides/self-hosting/copy-from-platform-s3).

Restore target: the local stack runs exactly the service versions recorded for the linked production project (Postgres `17.6.1.166`, GoTrue `v2.197.0`, Storage `v1.77.5`, PostgREST `v14.5`; `supabase/.temp/*-version` vs `docker ps`). So production `auth`/`storage` rows match the local table layouts. The documented restore is a single `psql` run (`roles.sql` → `schema.sql` → `SET session_replication_role = replica` → `data.sql`) against `postgresql://postgres:postgres@127.0.0.1:54322/postgres`. No `psql`/`pg_dump` exists on the host, so `psql` must run inside a container (for example `docker exec -i supabase_db_10x-astro-starter psql …`). That last point is an inference, not documented.

Prerequisites already met: Docker 29.8.2 is running, the CLI v2.120.0 is installed via npx (same as the CI pin `.github/workflows/ci.yml:39-41`), and the repo is linked to production (`supabase/.temp/project-ref`, git-ignored by `supabase/.gitignore:3`). Still needed: the production **database password** (not stored anywhere checked) and a valid **Supabase access token** for `--linked` storage access (login state could not be confirmed: no `~/.supabase/access-token` file and `SUPABASE_ACCESS_TOKEN` is unset; the CLI may keep it in the OS keyring). The backup destination must also be **outside git**: no ignore rule for a backup folder exists in `.gitignore` or `supabase/.gitignore`.

## Detailed Findings

### 1. What production contains (from the repo)

Everything below is created by the 8 migrations in `supabase/migrations/`. Production received them through user-run `supabase link` + `supabase db push` (`context/deployment/deploy-plan.md:50-54`). Whether all 8 are applied remotely is **not verified** (see Open Questions).

- **Public tables (5, all RLS-enabled):** `campaigns`, `note_types`, `notes`, `relations` (`20260922120000_campaign_notes_schema.sql`), and `note_images` (`20261003120000_note_images.sql:14-52`).
- **The only direct link to auth:** `campaigns.owner_id references auth.users(id) on delete cascade` (`20260922120000_campaign_notes_schema.sql:7`). Every other table hangs off `campaigns` by FK. So `auth.users` rows must load before or with `public.campaigns` in the same transaction.
- **Trigger on a managed schema:** `on_auth_user_created` runs `after insert on auth.users` and executes `handle_new_user()`, which creates a "My Campaign" row (`20260922120000_campaign_notes_schema.sql:200-202`). A data load without `session_replication_role = replica` would fire it for every restored user and create duplicate default campaigns. The CLI-generated `data.sql` itself starts with `SET session_replication_role = replica;` (observed in the v2.120.0 dry-run script), and the documented `psql` command also sets it.
- **Other triggers:** `campaigns_seed_note_types` (after insert on campaigns) and `notes_detect_relations` (after insert/update on notes). Both are disabled under `replica` too, so restored `note_types`/`relations` rows come straight from the dump, not from recomputation. Source: the codebase-inventory subagent's citations to the M1/M4 migrations, not re-inspected line by line.
- **Extensions:** no `create extension` in any migration (subagent grep over `supabase/migrations/`). No extension prerequisites beyond the platform defaults that `supabase start` provides.
- **Custom roles:** none created by migrations (subagent grep for `create role`). `roles.sql` will therefore hold only platform-role statements.
- **Storage bucket:** `note-images`, private, 2 621 440-byte limit, `image/webp`/`image/jpeg` only. It is inserted by migration with `on conflict (id) do nothing` (`20261003120000_note_images.sql:8-10`), not declared in `supabase/config.toml`.
- **Storage object paths are referenced by DB rows:** `note_images.path text not null unique` and `note_images.thumb_path text unique` (`20261003120000_note_images.sql:20-22`). The path convention is `{user_id}/{campaign_id}/{note_id}/{uuid}[-thumb].{webp|jpg}`, built in `src/lib/services/note-images.ts:61-74` (subagent citation). The `storage.objects` policies check folder segments against `auth.uid()` and owned campaign/note ids (`20261003120000_note_images.sql:93-116`), not the `storage.objects.owner` column. Inference: restored files only need the same **paths**; object ids and owner columns do not affect app access.
- **No Edge Functions:** `supabase/functions/` does not exist. **No seed file:** `supabase/seed.sql` does not exist (subagent).
- **Not capturable by a DB dump:** dashboard Auth settings (prod email-confirmation and signup state are noted only as assumptions in `context/deployment/deploy-plan.md:22-24`), SMTP and redirect URLs, and the JWT secret. The backup guide lists Auth settings and Storage file bytes as "not carried over".

### 2. Database dump: commands, contents, format

Documented three-file procedure (backup-restore guide, v3-style flags):

```
supabase db dump --remote=[CONN] -f roles.sql  --role-only
supabase db dump --remote=[CONN] -f schema.sql
supabase db dump --remote=[CONN] -f data.sql --use-copy --data-only -x "storage.buckets_vectors" -x "storage.vector_indexes"
```

- **CLI version mapping:** the current docs target CLI v3, where `--remote` replaces `--linked`/`--db-url`. The old flags still work in v3 and are removed in v4 (Context7 `/supabase/cli` `db/dump.md`). The installed and CI-pinned CLI is **v2.120.0**. Its `db dump --help` lists `--linked`, `--db-url`, `--password/-p`, `--data-only`, `--role-only`, `--use-copy`, `--exclude/-x`, `--schema/-s`, `--file/-f`, `--dry-run`, and **no** `--remote`. With v2.120.0 the equivalent is `--linked` (password via `-p` or `SUPABASE_DB_PASSWORD`) or `--db-url "<percent-encoded conn>"`. `supabase/.temp/cli-latest` reads `v3.4.0`, so an upgrade is available but not required.
- **Docker is required.** The CLI runs `pg_dump` in a Supabase Postgres container (https://supabase.com/docs/guides/self-hosting/restore-from-platform). That makes the host `pg_dump` version irrelevant. Docker 29.8.2 is installed and the local stack containers are running.
- **Use `supabase db dump`, not a raw `pg_dump`.** Raw dumps include Supabase internals and cause permission errors on restore (restore-from-platform guide).
- **`data.sql` coverage in CLI v2.120.0**, from the dry-run script:
  - `--exclude-schema` covers `information_schema|pg_*|graphql|graphql_public|pgsodium|pgsodium_masks|pgtle|repack|tiger|tiger_data|timescaledb_*|_timescaledb_*|topology|vault|etl|extensions|pgbouncer|realtime|supabase_migrations|_analytics|_realtime|_supavisor`.
  - `--exclude-table` covers `auth.schema_migrations`, `storage.migrations` and `supabase_functions.migrations`.
  - `--schema '*'` includes everything else, so `public`, `auth` and `storage` data are in.
- **`schema.sql` coverage:** managed schemas (`auth`, `storage`, `extensions`, `realtime`, `supabase_migrations`, …) are excluded (Context7 `/supabase/cli` `pg-dump.env.ts` `INTERNAL_SCHEMAS`; CLI reference https://supabase.com/docs/reference/cli/supabase-db-dump). Custom objects on managed schemas (the `auth.users` trigger, the `storage.objects` policies) are in neither file. The guide's remedy is `supabase db diff` with `--schema auth,storage`. For this project the migrations already contain them.
- **Format:** plain-text SQL. `--use-copy` emits `COPY … FROM stdin` blocks (faster, and what every official guide uses). Without it the CLI emits row INSERTs. There is no custom/archive (`-Fc`) option in the CLI flags, so restore uses `psql`, not `pg_restore`. Compression (gzip) is optional and not part of any documented flow.
- **Migration history (optional):** `supabase_migrations` is excluded from both default dumps. The guide dumps it separately with `--schema supabase_migrations` (schema and `--data-only`). Locally, `supabase db reset` already populates that table from `supabase/migrations/`, so loading prod history on top would conflict. It is only useful as an archival record.

### 3. Connecting to production

- **Session pooler** (Supavisor, port 5432, IPv4 on all plans, user `postgres.<ref>`) or **direct** (`db.<ref>.supabase.co:5432`, IPv6-only on Free/Pro without the IPv4 add-on). The transaction pooler on 6543 is not suited to dumps (https://supabase.com/docs/guides/database/connecting-to-postgres; backup guide: direct, else session pooler).
- The linked project already records a **session-pooler** URL (`supabase/.temp/pooler-url`, host `aws-1-eu-west-1.pooler.supabase.com:5432`, no password stored). `--linked` therefore works over IPv4.
- **Needed from the user:** the database password (Dashboard → Database Settings, resettable there). It is not stored in any location inspected (`supabase/.temp/`, environment). Never write it to the repo.
- **Storage `--linked`:** `supabase storage cp --linked` talks to the project's Storage API. Inference, not verified: the CLI obtains project API keys via the Management API, which needs a valid `supabase login` token. Login state is unconfirmed (see Summary).
- **S3 alternative:** endpoint `https://<ref>.storage.supabase.co/storage/v1/s3`, with access keys generated in Dashboard → Storage → S3 configuration. These keys **bypass RLS** (https://supabase.com/docs/guides/storage/s3/authentication). rclone is recommended for many objects (https://supabase.com/docs/guides/storage/management/download-objects).

### 4. Restoring into the local Supabase

- **Documented command** (backup guide and restore-from-platform guide):
  ```
  psql --single-transaction --variable ON_ERROR_STOP=1 \
    --file roles.sql --file schema.sql \
    --command 'SET session_replication_role = replica' \
    --file data.sql --dbname postgresql://postgres:postgres@127.0.0.1:54322/postgres
  ```
  The local DB URL is confirmed by `npx supabase status` (`DB_URL`) and https://supabase.com/docs/guides/local-development/restoring-downloaded-backup.
- **No host `psql`:** `pg_dump` and `psql` are not on PATH (checked). Options are `docker exec -i supabase_db_10x-astro-starter psql -U postgres …` with files piped on stdin, or a throwaway `postgres:17` client container on the Supabase network. Inference, not documented.
- **Conflict with this repo's migrations:** neither the docs nor the subagents found an official guide for restoring a hosted dump into a CLI stack that has already applied migrations. `supabase start` / `supabase db reset` applies all 8 migrations, so `schema.sql` would fail with "already exists" and `--single-transaction` rolls everything back. Two workable paths (inference):
  - **(a) Migrated local stack:** `supabase db reset`, then load `roles.sql` (optional) and `data.sql` only, using `schema.sql` as an archival copy and a drift check. One known collision: migration M7 inserts the `note-images` row into `storage.buckets` (`20261003120000_note_images.sql:8-10`), and `data.sql` contains the same row, so it fails on the duplicate key. The restore must delete that row first in the same transaction, or the dump must split `storage.buckets` into a separate file. Path (a) assumes the production public schema equals the local migrations, which needs the remote migration list check.
  - **(b) Scratch stack without migrations:** this is the documented full three-file restore. It needs a separate `supabase/` workdir with an empty `migrations/`, plus `storage.objects` policies and the `auth.users` trigger re-applied (they are not in `schema.sql`). Ports collide with the dev stack (54321-54324), so the two cannot run at the same time.
- **Side effects of restoring into the dev stack:** this local stack also backs integration, HTTP and e2e tests (`CLAUDE.md` Commands). Loading production users there mixes real data into test runs. `supabase db reset` returns to a clean state afterwards.
- **Auth after restore** (inference from the docs): `auth.users.encrypted_password` is restored, so password sign-in with production credentials should work locally. Production sessions and refresh tokens are useless because the local JWT secret differs ("Platform-issued tokens will not be valid, so users must re-authenticate", restore-from-platform guide).
- **Known restore errors and their documented fixes** (backup guide, troubleshooting):
  - `ALTER … OWNER TO "supabase_admin"`: comment the line out in `schema.sql`.
  - `permission denied to grant role "postgres"`: comment out the `cli_login_postgres` grant in `roles.sql`.
  - `cli_login_postgres` errors: run `DROP ROLE IF EXISTS cli_login_postgres;`.

  The guide also suggests a first dry restore without `--single-transaction` to surface every error.

### 5. Storage files

- **Download** (CLI v2.120.0): `supabase storage cp -r ss:///note-images <dest> --linked --experimental [-j N]`. The flags `-r`, `--linked`, `--local`, `--jobs` and `--experimental` appear in `storage cp --help`. Alternatives are rclone or aws-cli over S3, or the official Node script in the backup guide ("Migrating storage objects", project-to-project with `upsert: true`).
- **Local upload:** `supabase storage cp -r <dir> ss:///note-images --local --experimental`, or local S3 at `http://127.0.0.1:54321/storage/v1/s3`, region `local`. The local keys appear in `npx supabase status -o json` as `S3_PROTOCOL_ACCESS_KEY_ID` / `_SECRET` (observed, values redacted). Buckets must exist before an S3 copy, because S3 does not create buckets (copy-from-platform guide). Locally, migration M7 creates the bucket.
- **Rows versus files (undocumented, needs a trial):**
  - If `data.sql` restores `storage.objects` rows and the files are uploaded afterwards, it is unknown whether `storage cp` overwrites (upsert) or fails with "already exists".
  - If `storage.objects` rows are left out of the restore and the files are uploaded via the API, Storage creates fresh rows. Object ids, timestamps and `owner` differ from production, but per Finding 1 app access depends only on paths.
  - Restoring rows without files gives rows that point at missing objects (inference from https://supabase.com/docs/guides/storage/management/delete-objects).
- **Volume is unknown:** the production object count and total size were not queried.

### 6. What to save, and where

Recommended layout (synthesis, for `/10x-plan` to confirm), in one timestamped folder **outside the repo or under a git-ignored path**:

```
<backup-root>/<YYYYMMDD-HHMMSS>/
  roles.sql            # db dump --role-only
  schema.sql           # db dump (public + user schemas)
  data.sql             # db dump --data-only --use-copy (public + auth + storage rows)
  history_schema.sql   # optional: --schema supabase_migrations
  history_data.sql     # optional: --data-only --schema supabase_migrations
  storage/note-images/<user_id>/<campaign_id>/<note_id>/<file>   # raw object bytes
  manifest             # CLI version, prod service versions (supabase/.temp/*-version), row counts, object count/bytes, sha256 per file
```

- **Sensitivity:** `data.sql` holds emails, bcrypt password hashes, identities, sessions and refresh tokens, and the storage folder holds user images. Keep it out of git and off shared or synced folders, and consider encrypting at rest. Excluding `auth.sessions`/`auth.refresh_tokens` with `-x` is possible, since they are useless locally, but that is a product choice.
- **Git:** `.gitignore` ignores `.env`, `.env.production` and `.dev.vars` (`.gitignore:22-27`) and `supabase/.gitignore` ignores `.temp`, but nothing covers a backup folder. A path inside the repo needs a new ignore rule.

## Code References

- `supabase/migrations/20260922120000_campaign_notes_schema.sql:7`: `campaigns.owner_id` FK to `auth.users`, on delete cascade
- `supabase/migrations/20260922120000_campaign_notes_schema.sql:200-202`: `on_auth_user_created` trigger on `auth.users`
- `supabase/migrations/20261003120000_note_images.sql:8-10`: `note-images` bucket insert (conflicts with a `data.sql` bucket row on a migrated stack)
- `supabase/migrations/20261003120000_note_images.sql:20-22`: `path` / `thumb_path` columns referencing storage object paths
- `supabase/migrations/20261003120000_note_images.sql:93-116`: `storage.objects` RLS policies (folder-based)
- `src/lib/services/note-images.ts:61-74`: object path builder (subagent citation)
- `supabase/config.toml:36`: `major_version = 17`
- `supabase/.temp/{project-ref,pooler-url,postgres-version,gotrue-version,storage-version,rest-version,cli-latest}`: linked prod metadata (git-ignored, `supabase/.gitignore:3`)
- `.github/workflows/ci.yml:39-41`: CI pins Supabase CLI `2.120.0`
- `package.json:68`: `"supabase": "^2.23.4"` devDependency (lockfile resolves 2.120.0, per subagent)
- `.gitignore:22-27`: env-file ignores; no backup-folder rule
- `context/deployment/deploy-plan.md:50-54`: production migrations applied via user-run `supabase link` + `db push`

## Architecture Insights

- Production schema state lives entirely in `supabase/migrations/` (no Studio-only objects are recorded), so the **data** dump is the irreplaceable part. `schema.sql` mainly serves as a drift check against the migrations.
- Storage access is path-based, by RLS folder checks and `note_images.path`. Object metadata identity (ids, owner) is not load-bearing, which makes "upload files via API, let Storage create rows" an acceptable restore path.
- Local and prod service versions match because the CLI pins local images to the linked project's versions (`supabase/.temp/*-version`). That parity can drift whenever production is upgraded, and the `.temp` files only refresh on link or CLI activity.

## Historical Context (from prior changes)

- `context/archive/2026-10-01-note-image-attachment/change.md:116-117`: accepted risks "Free-plan projects pause after a week of inactivity" and "Supabase database backups do not cover Storage objects". Supported by current docs (https://supabase.com/docs/guides/platform/backups: backups "don't include files stored via the Storage API"; daily backups listed only for Pro/Team/Enterprise, and Free projects told to export with `db dump`).
- `context/deployment/deploy-plan.md:50-54`: link plus `db push` workflow with a personal access token "not stored here". Consistent with the token not being found now.
- No prior change used `pg_dump`/`db dump` or performed a restore (subagent grep over `context/**`, `docs/**`, `README.md`, `TESTING.md`).

## Related Research

- `context/archive/2026-10-01-note-image-attachment/research.md`: Storage design and the "backups don't cover Storage" note.

## Open Questions

1. ~~**Remote migration state:** are all 8 migrations applied in production?~~ **Resolved 2026-11-28** (see Follow-up below): the user ran `npx supabase migration list --linked`, and it returned 8 rows, matching the 8 local migration files.
2. **Restore target (user decision):** use the dev stack (path a, replacing test data until `db reset`) or a separate scratch workdir (path b, documented full restore, cannot run alongside the dev stack)?
3. **`storage.objects` rows versus uploaded files:** does `storage cp --local` upsert over rows restored from `data.sql`? Check with a local trial. If not, exclude `storage.objects` rows at restore time and let the upload recreate them.
4. **Credentials:** confirm `supabase login` state (keyring) for `storage cp --linked`, or use dashboard-generated S3 keys instead (they bypass RLS; revoke them after use).
5. **Backup location, retention and encryption (user decision):** a folder outside the repo, or a git-ignored folder inside it? Encrypt the archive? Exclude auth sessions and refresh tokens?
6. **Production volume:** object count and total bytes in `note-images`, to size `--jobs` and disk use.
7. **Auth dashboard settings** (email confirmation, signup, SMTP, redirect URLs) are not in any dump. Decide whether to record them manually in the manifest.
8. **CLI v3:** the docs now use `--remote`. Staying on v2.120.0 (the CI pin) keeps `--linked`/`--db-url` valid. Upgrading is out of scope unless the plan needs a v3-only fix.

## Follow-up 2026-11-28: remote migration state

- **Evidence (user-reported, not run by the researcher):** `npx supabase migration list --linked` returned 8 rows. `supabase/migrations/` holds 8 files, `20260922120000` through `20261006120000`.
- **Effect on Finding 1:** "Whether all 8 are applied remotely is not verified" is superseded. The production migration history covers the same 8 versions as the repo. Caveat: the command lists local and remote versions side by side, so path (a) needs each of the 8 rows to show a Remote value. The report says 8 rows were returned. It does not say explicitly that every Remote cell is filled.
- **Effect on Finding 4, path (a):** the precondition "production public schema equals the local migrations" now holds at the migration-history level. It does not exclude manual Studio edits made outside migrations. The planned `schema.sql` versus local-schema drift check still covers that.
- **Open Question 1:** resolved. Open Questions 2-8 are unchanged.
