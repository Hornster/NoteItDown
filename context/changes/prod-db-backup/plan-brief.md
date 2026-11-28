# Production Database Backup — Plan Brief

> Full plan: `context/changes/prod-db-backup/plan.md`
> Research: `context/changes/prod-db-backup/research.md`

## What & Why

Take a full, restorable, local backup of the production Supabase project. That means roles, schema, all data including auth users and Storage metadata, and the raw `note-images` files. Production is on the Free plan, with no platform backups, and platform backups never include Storage bytes anyway. The `supabase-cli-v3` upgrade is waiting on a fresh backup before the tool that manages the database changes.

## Starting Point

No backup or restore has ever been done. The CLI v2.120.0, Docker, gpg, the running dev stack and the production link (session pooler) are all in place. Production schema = the 8 repo migrations. Four custom objects live on Supabase-managed schemas: the `on_auth_user_created` trigger and three `storage.objects` policies. A normal `schema.sql` dump misses them.

## Desired End State

`bash scripts/backup-prod.sh linked` produces one gpg-encrypted archive, plus a sidecar manifest with no PII, under `~/backups/noteitdown/`, and leaves no plaintext on disk. A runbook restores any archive into a scratch Supabase stack on ports 54330–54339, alongside the dev stack. The production backup has been restored that way and checked: counts match, a real account signs in, and an image downloads. The run is recorded without PII.

## Key Decisions Made

| Decision | Choice | Why (1 sentence) | Source |
| --- | --- | --- | --- |
| Backup format | `supabase db dump` SQL: roles / schema / data (`--use-copy`) | The only CLI output format; `data.sql` already carries `auth.*`/`storage.*` rows | Research |
| Storage | Separate raw-file download of `note-images` | DB dumps never contain Storage bytes | Research |
| Deliverable | Committed `scripts/backup-prod.sh` + runbook | Repeatable before risky changes (CLI v3) without re-deriving steps | Plan |
| Restore target | Scratch stack, own `project_id`, ports 54330–54339 | Never touches dev/test data, and no port clash with the dev stack | Plan |
| Managed objects | Extracted from prod's `--schema auth,storage` dump; the script fails if any of the 4 names is missing | Restores prod's actual definitions and doubles as a drift check, without duplicating migration DDL | Plan |
| Storage download | `storage cp --linked --experimental` with CLI login | No new credentials; S3 keys would bypass RLS | Plan |
| Extra contents | `managed_schema.sql` + migration history dumps | Archival record of managed objects and applied migrations | Plan |
| Sessions/tokens | Kept, not excluded | Complete copy (exclusion not chosen) | Plan |
| Location & protection | `~/backups/noteitdown` (outside repo, enforced), AES256 `gpg --symmetric`, plaintext removed after the archive check | Cannot be committed; a leaked file is useless without the passphrase | Plan |
| Version parity | Copy only the four `supabase/.temp/*-version` files plus `storage-migration` into the scratch workdir | Same images and Storage schema as prod; no `project-ref`/`pooler-url`/`linked-project.json`, so scratch can never reach prod | Plan |

## Scope

**In scope:**

- the backup script with a `local|linked` target;
- the manifest and the integrity check (bucket paths = `storage.objects` names);
- encryption;
- the restore runbook with the scratch port map;
- the local rehearsal;
- the production backup and verified scratch restore;
- the run record;
- doc pointers (CLAUDE.md, README, contract-surfaces);
- a hand-off note to `supabase-cli-v3`.

**Out of scope:** restore into the dev stack, a restore script, S3/rclone, excluding sessions/tokens, recording dashboard Auth settings, retention/rotation/CI backups, the CLI v3 upgrade, restoring to a hosted project.

## Architecture / Approach

The script stages the dumps in a `umask 077` folder outside the repo. Those are roles, schema, data, managed_schema, migration history, the extracted `managed_objects.sql`, and the bucket files. It writes a manifest (versions, per-table counts parsed from the COPY blocks, sha256 per file). It then tars and gpg-encrypts the folder, verifies the archive decrypts and lists, and deletes the plaintext. The restore decrypts into a temp folder and loads roles → schema → managed_objects → (replica) data in one `psql` transaction inside the scratch DB container. Files are uploaded through the scratch Storage API, counts are compared with the manifest, and everything is torn down with `stop --no-backup`.

## Phases at a Glance

| Phase | What it delivers | Key risk |
| --- | --- | --- |
| 1. Backup script + local rehearsal | `scripts/backup-prod.sh`, encrypted dev-stack archive | `--schema auth,storage` dump or `storage cp -r` nesting behaves differently than assumed |
| 2. Restore runbook + scratch drill | `docs/runbooks/backup-restore.md`, a proven restore on rehearsal data | Upload over restored `storage.objects` rows fails; the fallback is a replica-mode delete, then upload |
| 3. Production backup + verification | Verified prod archive, `backup-run.md`, CLI-v3 hand-off note | Missing CLI login or DB password; prod drift from the 4 managed objects |

**Prerequisites:** Docker running; `npx supabase login` valid; the production DB password (Dashboard → Database Settings); a gpg passphrase to keep in a password manager; a dev account with one image for the rehearsal.
**Estimated effort:** ~2–3 sessions across 3 phases.

## Open Risks & Assumptions

- `storage cp --experimental` and `--linked` are v2 behaviour that v3 deprecates, so the CLI upgrade must re-run the rehearsal.
- On btrfs (copy-on-write), `rm` is not a secure wipe; protection relies on encryption and a short plaintext window.
- Losing the gpg passphrase makes the backup unrecoverable.
- Dashboard Auth settings, SMTP, redirect URLs and the JWT secret are not in any dump (accepted, not recorded).
- Production sessions and refresh tokens are kept but are invalid locally (different JWT secret).

## Success Criteria (Summary)

- One command produces an encrypted, self-describing production backup outside the repo, with no plaintext left behind.
- That backup restores into an isolated scratch stack, with every table count and the object count matching the manifest.
- A real production account signs in against the restored stack and one of its images downloads correctly.
