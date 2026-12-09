# Production backup run — 2026-12-09

Audit record of the first verified full backup of the production Supabase project, and its restore into the scratch stack per `docs/runbooks/backup-restore.md`. No emails, user ids, object paths or credentials.

## Backup

| field          | value                                                                                                                                                               |
| -------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| created (UTC)  | 2026-12-09T19:12:45Z                                                                                                                                                |
| command        | `bash scripts/backup-prod.sh linked` (exit 0)                                                                                                                       |
| git            | `9b04237` (dirty: only the uncommitted Phase 2 Progress SHA write-back and the untracked `supabase-cli-v3` change folder; the script and runbook were as committed) |
| Supabase CLI   | 2.120.0                                                                                                                                                             |
| archive        | `~/backups/noteitdown/linked-20261209-191200.tar.gz.gpg` (1,309,447 bytes)                                                                                          |
| archive sha256 | `8c88ac1bba31979e8f786da1052b5e1339b2f726fc6adee45cf40fe4110d441a`                                                                                                  |
| sidecar        | `~/backups/noteitdown/linked-20261209-191200.manifest.txt`                                                                                                          |
| passphrase     | in the owner's password manager; backup folder is not synced or shared                                                                                              |

An earlier attempt at 19:09 UTC failed at its first dump and left a folder holding only an empty `roles.sql` (no data); it was deleted at teardown.

### Production service versions (live, `npx supabase services`)

| service           | version                          |
| ----------------- | -------------------------------- |
| Postgres          | 17.11.0.003                      |
| GoTrue            | v2.199.0                         |
| PostgREST         | v14.18                           |
| Storage           | v1.100.1-version.1               |
| storage-migration | s3-multipart-uploads-parts-index |

**Known defect in this archive's manifest:** `MANIFEST.txt` (inside the archive) and the sidecar list the versions from stale `supabase/.temp` pins (Postgres 17.6.1.166, GoTrue v2.197.0, PostgREST v14.5, Storage v1.77.5, storage-migration `drop-bucketid-objname-index`). The project had been paused (Free plan) and was upgraded when it was resumed the same day; `supabase/.temp` only refreshes on `supabase link`. The data is unaffected (dumped live). The table above is authoritative. The script now reads live versions (see Adaptations).

### Contents

Row counts (from the archive manifest; every table not listed has 0 rows, 40 COPY tables in total):

| table                                                    | rows |
| -------------------------------------------------------- | ---- |
| auth.users                                               | 2    |
| auth.identities                                          | 2    |
| auth.sessions                                            | 1    |
| auth.mfa_amr_claims                                      | 1    |
| auth.refresh_tokens                                      | 8    |
| public.campaigns                                         | 3    |
| public.note_types                                        | 17   |
| public.notes                                             | 33   |
| public.note_images                                       | 7    |
| public.relations                                         | 32   |
| storage.buckets                                          | 1    |
| storage.objects                                          | 14   |
| supabase_migrations.schema_migrations (history_data.sql) | 8    |

Storage bucket `note-images`: 14 objects, 1,249,466 bytes. Integrity check passed (downloaded paths = `storage.objects` names).

### Managed-object drift check

All four expected objects present: `on_auth_user_created`, `note_images_objects_insert_own_note`, `note_images_objects_select_own_folder`, `note_images_objects_delete_own_folder`. No extras.

## Restore verification (scratch stack `noteitdown-restore`, ports 54331/54332)

Scratch stack pinned to the live production versions above (after `npx supabase link` refreshed `supabase/.temp`), running alongside the dev stack.

| check                                                                                | result                                                                                                           |
| ------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------- |
| decrypt (`gpg --decrypt --no-symkey-cache`)                                          | prompted via pinentry; passphrase pasted from the password manager                                               |
| single-transaction load (`psql -U postgres --single-transaction -v ON_ERROR_STOP=1`) | exit 0                                                                                                           |
| per-table row counts vs. manifest (taken before any sign-in)                         | 40/40 match                                                                                                      |
| `storage.objects` in `note-images` vs. manifest                                      | 14 = 14; names identical                                                                                         |
| managed objects in scratch DB                                                        | 4/4 present                                                                                                      |
| rows-vs-files branch                                                                 | **A**: upload over the restored `storage.objects` rows, no delete needed, no duplicates                          |
| service-role GET of every restored object                                            | 14/14 HTTP 200 with matching sha256                                                                              |
| production account sign-in against scratch GoTrue                                    | OK (access token issued)                                                                                         |
| signed-in GET of one of that account's images                                        | HTTP 200, sha256 match, opened as the expected picture                                                           |
| teardown (`stop --no-backup`, decrypted folder removed)                              | no `noteitdown-restore` containers or volumes; only `*.tar.gz.gpg`, `*.manifest.txt` and `restore-stack/` remain |

## Adaptations made during the run

1. **Version drift.** The first load failed with `column "client_auth_method" of relation "custom_oauth_providers" does not exist`: the scratch stack ran the stale pins (GoTrue v2.197.0) while production runs v2.199.0. Fixed by `npx supabase link` (refreshes `supabase/.temp`), re-copying the five pins and resetting the scratch stack. Runbook 3.5 now refreshes pins before a linked restore; section 9 lists the symptom.
2. **New known restore error (fix 5.1f).** Production's `roles.sql` holds `ALTER ROLE "supabase_admin" SET "statement_timeout" TO '0';`, which `postgres` may not run (`"supabase_admin" is a reserved role`). Commented out on the decrypted copy like the other superuser-only lines; added to runbook 5.1 and section 9.
3. **Script fix.** `scripts/backup-prod.sh` now records the linked project's live versions from `npx supabase services -o json` (not `supabase/.temp`) and warns when the local pins differ from them.
