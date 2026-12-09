---
change_id: supabase-cli-v3
title: Upgrade Supabase CLI from v2.120.0 to v3
status: new
created: 2026-11-28
updated: 2026-12-09
archived_at: null
---

## Notes

Upgrade the Supabase CLI from v2.120.0 to v3 (3.4.0 was the latest on 2026-11-28, per `supabase/.temp/cli-latest`). Do it after `prod-db-backup` is done, so a fresh production backup exists before the tool that manages the database changes.

Known scope (from the 2026-11-28 discussion; source: Context7 `/supabase/cli`, ADR 0033 on target selection, `target-deprecation.ts`, `stack-commands.md`):

- `package.json` `"supabase": "^2.23.4"` cannot resolve to 3.x. Bump it and the lockfile.
- The CI pin `version: 2.120.0` (`.github/workflows/ci.yml:39-41`) needs the same bump.
- v3 behaviour change: `db push`, `db pull` and `migration fetch` now target the local stack by default, not the linked project. Unattended hosted writes need `--yes`. Update the README hosted-project steps (`supabase link` + `db push`, `README.md:116-132`) to use `--remote`.
- `--linked`, `--project-ref`, `--db-url` and `--local` are deprecated aliases in v3 and removed in v4.
- New `[local.services]` section in `config.toml`, with a lock file, for local image versions. The default should be `linked`. Confirm the local stack still matches the production service versions (Postgres 17.6.1.166, GoTrue v2.197.0, Storage v1.77.5, PostgREST v14.5 on 2026-11-28).
- `config.toml` deprecations, e.g. `enable_signup` renamed to `enabled` (removed in v4).
- Verify with the full suite against the new local stack: unit, hooks, integration, http, e2e and smoke.
- `scripts/backup-prod.sh` relies on v2 flags that v3 deprecates (`--linked`/`--local` on `db dump` and `storage cp`, `storage cp/ls --experimental`, `supabase services -o json`). Re-run the Phase 1 local rehearsal (`bash scripts/backup-prod.sh local`) and the runbook restore drill under v3 and switch to `--remote` where needed. Last verified production backup: `context/changes/prod-db-backup/backup-run.md` (2026-12-09).
- Version numbers above are outdated: the 2026-12-09 resume upgraded production to Postgres 17.11.0.003, GoTrue v2.199.0, PostgREST v14.18, Storage v1.100.1-version.1 (`supabase/.temp` refreshed by `supabase link` the same day). Check `npx supabase services` again before pinning `[local.services]`.
