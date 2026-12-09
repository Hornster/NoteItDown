# Backup and restore runbook

Takes an encrypted backup of a Supabase project (dev stack or the hosted project) with `scripts/backup-prod.sh`, and restores any such archive into an isolated scratch Supabase stack that runs next to the dev stack. Backups contain PII (emails, password hashes, user images): they live outside the repo, encrypted, and every decrypted copy is deleted after use.

All `npx supabase` commands run **from the repo root** (so `npx` resolves the pinned CLI). Paste the variables in section 0 into the shell you use for the whole procedure, and paste them again in any new terminal. An empty `--workdir` falls back to the repo's dev stack, so scratch commands use `"${SCRATCH:?}"`, which fails if the variable is unset.

## 0. Shell variables

```bash
cd /path/to/NoteItDown                          # repo root
export BACKUP_ROOT="$HOME/backups/noteitdown"   # must be outside the repo
export SCRATCH="$BACKUP_ROOT/restore-stack"     # scratch Supabase workdir
export NAME="linked-YYYYMMDD-HHMMSS"            # archive name without .tar.gz.gpg (e.g. local-20261128-180225)
export ARCHIVE="$BACKUP_ROOT/$NAME.tar.gz.gpg"
export RESTORE_DIR="$BACKUP_ROOT/restore-$(date -u +%Y%m%d-%H%M%S)"   # decrypted copy, deleted in section 8
export DB=supabase_db_noteitdown-restore        # scratch DB container
```

## 1. Prerequisites

- Docker running; about 3 GB of free disk for the scratch images and volumes.
- `gpg`, `tar`, `jq`, `curl`, `sha256sum`.
- For `linked` backups only: `npx supabase login`, and the production database password (Supabase dashboard, Settings, Database). The repo must be linked (`supabase/.temp/project-ref` exists).
- The gpg passphrase of the archive, from the password manager. gpg asks for it through pinentry, every time (`--no-symkey-cache`).
- The dev stack may keep running: the scratch stack uses ports 54330-54339 and 8084 and its own `project_id`.

## 2. Taking a backup

```bash
bash scripts/backup-prod.sh local     # the running dev stack
bash scripts/backup-prod.sh linked    # the hosted project; prompts for the DB password (hidden)
```

Output in `$BACKUP_ROOT`: `<target>-<UTC timestamp>.tar.gz.gpg` and a PII-free `<target>-<timestamp>.manifest.txt` (versions, row and object counts, archive sha256). gpg asks for a new passphrase twice, then once more to verify the archive. On success no plaintext folder is left. If the script fails or is interrupted (Ctrl-C), it deletes its plaintext working folder too. Set `KEEP_WORK=1` to keep it for debugging, then delete it yourself.

The archive holds one top-level folder `<NAME>/` with `roles.sql`, `schema.sql`, `data.sql`, `managed_schema.sql`, `managed_objects.sql`, `history_schema.sql`, `history_data.sql`, `MANIFEST.txt` and `storage/note-images/<object name>`.

## 3. Scratch workdir setup (once; reuse it for later restores)

The scratch stack is a second Supabase project with `project_id = "noteitdown-restore"`, so its containers (`supabase_*_noteitdown-restore`), network and volumes are separate from the dev stack. It lives outside the repo.

```bash
# 3.1 create the workdir. `init` is non-interactive without -i (no IDE-settings prompt).
mkdir -p -m 700 "$SCRATCH"
npx supabase init --workdir "${SCRATCH:?}"

# 3.2 copy the repo config, set the project id, shift every port by +10 (8083 -> 8084).
cp supabase/config.toml "$SCRATCH/supabase/config.toml"
sed -i -E \
  -e 's/^project_id = .*/project_id = "noteitdown-restore"/' \
  -e 's/\b54320\b/54330/; s/\b54321\b/54331/; s/\b54322\b/54332/; s/\b54323\b/54333/' \
  -e 's/\b54324\b/54334/; s/\b54325\b/54335/; s/\b54326\b/54336/; s/\b54327\b/54337/' \
  -e 's/\b54329\b/54339/; s/\b8083\b/8084/' \
  "$SCRATCH/supabase/config.toml"

# 3.3 never load repo content: disable the db.seed section (it points at ./seed.sql). The
# scratch supabase/migrations/ must not exist or stay empty; the restore needs no migrations.
sed -i '/^\[db.seed\]/,/^\[/ s/^enabled = true/enabled = false/' "$SCRATCH/supabase/config.toml"

# 3.4 verify: no dev port is left (this also matches the commented smtp/pop3 lines, which 3.2
# rewrites on purpose) and the project id is the scratch one. Expect "clean" and one project_id line.
grep -nE '5432[0-9]|8083' "$SCRATCH/supabase/config.toml" || echo clean
grep -n '^project_id' "$SCRATCH/supabase/config.toml"

# 3.5 pin the service versions to the ones the backed-up project runs. Copy exactly these five
# files and NEVER project-ref, pooler-url or linked-project.json (they would point the scratch
# CLI at production). For a backup of the hosted project, refresh supabase/.temp first: the
# version files only change on `supabase link`, and the platform upgrades a project behind
# your back (it did on resume from a Free-plan pause, 2026-12-09). Leave the DB password blank.
if [[ $NAME == linked-* ]]; then   # hosted-project archive only; a local archive keeps the dev stack's pins
  npx supabase link --project-ref "$(cat supabase/.temp/project-ref)"
  npx supabase services      # local column must equal the remote column for postgres, gotrue, postgrest, storage-api
fi
# The MANIFEST.txt "service versions" section lists the live versions at backup time. If the project
# was upgraded since the backup, a restore on the newer pins usually still works; on errors see section 9.
for f in postgres-version gotrue-version storage-version rest-version storage-migration; do
  cp "supabase/.temp/$f" "$SCRATCH/supabase/.temp/$f"
done
ls -A "$SCRATCH/supabase/.temp"      # allowed: the five above, cli-latest, start-secrets (CLI-made)
for f in project-ref pooler-url linked-project.json; do
  [ ! -e "$SCRATCH/supabase/.temp/$f" ] || echo "STOP: $f is in the scratch workdir; delete it before starting (section 9)"
done
```

Start it (first start pulls images, takes a few minutes):

```bash
# the guard refuses to start anything but the scratch project (an empty --workdir means the dev stack)
grep -qx 'project_id = "noteitdown-restore"' "${SCRATCH:?}/supabase/config.toml" &&
  npx supabase --workdir "${SCRATCH:?}" start
npx supabase --workdir "${SCRATCH:?}" status        # API 54331, DB 54332, Studio 54333
npx supabase status                              # dev stack, still 54321 / 54322
docker ps --format '{{.Names}}' | grep -c noteitdown-restore
```

The scratch DB is empty apart from the CLI's own `auth`/`storage` migrations; `public` has no tables. Imgproxy and the pooler are not started by default; that is expected.

## 4. Decrypt

```bash
mkdir -m 700 "$RESTORE_DIR"
gpg --decrypt --no-symkey-cache "$ARCHIVE" | tar -xz -C "$RESTORE_DIR"
ls "$RESTORE_DIR/$NAME"
```

Enter the passphrase from the password manager. From here until section 8 plaintext PII is on disk under `$RESTORE_DIR`. btrfs is copy-on-write, so `rm` is not a secure wipe: the real protection is that the archive is encrypted and the plaintext window is short.

## 5. Load the dump

Run in this exact order, as one transaction, streamed into the scratch DB container (`psql` is not installed on the host):

```bash
D="$RESTORE_DIR/$NAME"

# 5.1 known-error fixes, applied to the decrypted copies only (never to the archive):
#  a) ALTER ... OWNER TO "supabase_admin"  in schema.sql  -> comment out (postgres is not a superuser)
#  b) the cli_login_postgres grant         in roles.sql   -> comment out
#  c) DROP ROLE IF EXISTS cli_login_postgres in roles.sql -> comment out
#  d) GRANT SET ON PARAMETER "..." TO ...    in roles.sql -> comment out (needs a superuser:
#     "permission denied for parameter log_min_messages"; the stack already has the grant)
#  e) empty COPY blocks of storage.buckets_vectors and storage.vector_indexes in data.sql -> drop
#     (postgres has no INSERT right on them: "permission denied for table buckets_vectors").
#     If such a table ever holds rows, the load fails loudly and needs a real decision.
#  f) ALTER ROLE "supabase_admin" SET ...    in roles.sql -> comment out (hosted projects only:
#     '"supabase_admin" is a reserved role, only superusers can modify it'; the scratch
#     supabase_admin keeps its defaults. The anon/authenticated/authenticator timeouts stay.)
#  Fixes whose line does not occur in an archive match nothing (that is normal: the dev-stack
#  backup has no OWNER TO, cli_login_postgres or ALTER ROLE lines).
sed -i -E \
  -e 's/^(ALTER .* OWNER TO "supabase_admin";)$/-- \1/' "$D/schema.sql"
sed -i -E \
  -e 's/^(.*cli_login_postgres.*)$/-- \1/' \
  -e 's/^(GRANT SET ON PARAMETER .*)$/-- \1/' \
  -e 's/^(ALTER ROLE "supabase_admin" .*)$/-- \1/' "$D/roles.sql"
awk '
  held != "" { if ($0 == "\\.") { held = ""; next } print held; held = "" }
  /^COPY "storage"\."(buckets_vectors|vector_indexes)" / { held = $0; next }
  { print }
' "$D/data.sql" > "$D/data.sql.new" && mv "$D/data.sql.new" "$D/data.sql"
grep -vE '^(--|$)' "$D/roles.sql" | grep -E 'cli_login_postgres|ON PARAMETER|ROLE "supabase_admin"' || echo "roles.sql fixes OK"

# 5.2 load. Order: roles -> schema -> managed objects -> replica mode -> data.
# Replica mode keeps on_auth_user_created, campaigns_seed_note_types and notes_detect_relations
# from firing while data.sql loads, and skips FK triggers.
{
  cat "$D/roles.sql" "$D/schema.sql" "$D/managed_objects.sql"
  echo 'SET session_replication_role = replica;'
  cat "$D/data.sql"
} | docker exec -i "$DB" psql -U postgres -d postgres --single-transaction -v ON_ERROR_STOP=1 -q
echo "psql exit: ${PIPESTATUS[1]}"      # must be 0
```

Why `-U postgres`: it is the role the official restore guide uses, it is what the documented known-error fixes assume, and it is allowed to `SET session_replication_role` (checked on the scratch stack). It is not a superuser, so a statement that needs one fails the transaction instead of silently succeeding as `supabase_admin`. If a new error appears, see section 9 before reaching for `-U supabase_admin`.

The transaction is all-or-nothing: on error nothing is applied. Fix the cause and re-run the whole block (if you edited the decrypted files again, no harm; the sed lines are idempotent).

`history_schema.sql` / `history_data.sql` (the `supabase_migrations` migration history) are not loaded: the scratch stack never runs migrations.

## 6. Upload the storage files

`data.sql` already restored the `storage.buckets` row and the `storage.objects` rows; the bytes are not in the database and come from `storage/note-images/` in the archive.

```bash
# One `storage cp -r` per top-level folder (one folder per user id). The CLI keeps the basename
# of the source directory as an object-name prefix: `cp -r <dir> ss:///note-images` creates
# objects `<basename of dir>/<files>`. So sourcing the whole `storage/note-images` folder would
# create `note-images/<name>` (wrong), and `cp -r .` or a trailing slash does not help. Sourcing
# each top-level folder gives exactly `<folder>/<rest of the name>` = the object names in the manifest.
# stdout/stderr hold object paths (user ids): they go into $RESTORE_DIR, which section 8 deletes.
fails=0
for u in "$D"/storage/note-images/*/; do
  npx supabase --workdir "${SCRATCH:?}" storage cp -r "${u%/}" ss:///note-images --local --experimental \
    > /dev/null 2>> "$RESTORE_DIR/upload.log" || fails=$((fails + 1))
done
echo "failed folders: $fails"        # must be 0
```

If the archive ever holds files directly in `storage/note-images/` (no folder), upload them with one extra `storage cp` per file to `ss:///note-images/<name>`; the current app only creates `<user id>/<campaign id>/<note id>/<file>` names.

**Rows vs. files, as resolved in the drill: branch A.** The restored `storage.objects` rows do not get in the way: uploading over them exits 0, raises no "already exists" error, creates no duplicates (the row count stays 691) and the object is then downloadable. Do not delete the rows first.

**Fallback B (untested, only if a future Storage version rejects the upload over existing rows):** delete the bucket's rows in a replica-mode session, then upload again. Storage v1.77.5 blocks direct deletes with a trigger; replica mode skips it. The upload then recreates the rows with new ids and owners, which is fine because access is path-based.

```bash
docker exec -i "$DB" psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
  -c "SET session_replication_role = replica; DELETE FROM storage.objects WHERE bucket_id = 'note-images';"
```

After the upload, make sure there is no stray object under a wrong prefix (a mistaken source directory shows up as `note-images/...` or `trial/...` names). Remove one with `npx supabase --workdir "${SCRATCH:?}" storage rm -r ss:///note-images/<prefix> --local --experimental --yes`. The count in 7.1 and the name comparison there catch strays.

## 7. Verify

Take the counts **first**, right after the upload and before any sign-in or API call: signing in writes to `auth.sessions`, `auth.refresh_tokens` and `auth.audit_log_entries`. On a re-count those three tables may only have grown.

### 7.1 Row counts against the manifest

Reads the `<schema.table> <rows>` lines of the manifest, counts each table in the scratch DB, prints only mismatches (table names and counts, never row data) and a final line.

```bash
M="$D/MANIFEST.txt"
fail=0
while read -r tbl rows; do
  got=$(docker exec "$DB" psql -U postgres -d postgres -tA -c "select count(*) from $tbl") || { echo "ERROR counting $tbl"; fail=1; continue; }
  [ "$got" = "$rows" ] || { echo "MISMATCH $tbl manifest=$rows scratch=$got"; fail=1; }
done < <(awk '/^## row counts per COPY table/{f=1; next} /^## /{f=0} f && NF==2' "$M")
[ "$fail" = 0 ] && echo "ROW COUNTS: OK" || echo "ROW COUNTS: FAIL"
```

This includes `storage.objects`, so run it after the upload (which recreates rows in branch B). Then the bucket-specific numbers and the managed objects:

```bash
want=$(sed -n 's/^objects: //p' "$M")
got=$(docker exec "$DB" psql -U postgres -d postgres -tA -c "select count(*) from storage.objects where bucket_id = 'note-images'")
[ "$got" = "$want" ] && echo "OBJECTS: OK ($got)" || echo "OBJECTS: FAIL manifest=$want scratch=$got"

# the stored object names must equal the manifest's storage paths (names only, no stray prefixes)
docker exec "$DB" psql -U postgres -d postgres -tA -c "select name from storage.objects where bucket_id = 'note-images'" | LC_ALL=C sort > "$RESTORE_DIR/names.txt"
grep '  \./storage/note-images/' "$M" | sed 's#.*  \./storage/note-images/##' | LC_ALL=C sort | diff -q - "$RESTORE_DIR/names.txt" && echo "NAMES: OK"
rm -f "$RESTORE_DIR/names.txt"

docker exec "$DB" psql -U postgres -d postgres -tA -c "
  select tgname from pg_trigger where tgrelid = 'auth.users'::regclass and tgname = 'on_auth_user_created'
  union all
  select policyname from pg_policies where schemaname = 'storage' and tablename = 'objects' and policyname like 'note_images_objects_%'" | sort
# expect 4 lines: note_images_objects_delete_own_folder, note_images_objects_insert_own_note,
# note_images_objects_select_own_folder, on_auth_user_created
```

### 7.2 Sign-in against the scratch GoTrue (port 54331)

```bash
eval "$(npx supabase --workdir "${SCRATCH:?}" status -o env 2>/dev/null | grep -E '^(ANON_KEY|SERVICE_ROLE_KEY|API_URL)=')"
read -rp "Account email: " EMAIL
read -rsp "Password: " PASS; echo
TOKEN=$(EMAIL=$EMAIL PASS=$PASS jq -n '{email:env.EMAIL,password:env.PASS}' |   # env, not --arg: argv is visible in ps
  curl -s "http://127.0.0.1:54331/auth/v1/token?grant_type=password" -H "apikey: $ANON_KEY" -H 'Content-Type: application/json' -d @- |
  jq -r '.access_token // empty')
unset PASS
[ -n "$TOKEN" ] && echo "SIGN-IN: OK" || echo "SIGN-IN: FAIL"
```

This is a normal password sign-in; the restored password hashes are used as is.

### 7.3 Download one restored object and compare the sha256

Pick an object from the manifest's sha256 lines (`<sha>  ./storage/note-images/<name>`). Keep `OBJ` in the shell variable only; do not paste it into notes, tickets or `backup-run.md` (object paths contain user ids).

```bash
line=$(grep -m1 '  \./storage/note-images/' "$M")
WANT_SHA=${line%% *}
OBJ=${line#*  ./storage/note-images/}
```

Signed-in variant (user token from 7.2; RLS only lets an account read its own folder, so pick an object under that account's id, or use the service-role variant):

```bash
curl -s -o "$RESTORE_DIR/obj.bin" -w '%{http_code}\n' -H "apikey: $ANON_KEY" -H "Authorization: Bearer $TOKEN" \
  "http://127.0.0.1:54331/storage/v1/object/authenticated/note-images/$OBJ"
[ "$(sha256sum "$RESTORE_DIR/obj.bin" | cut -d' ' -f1)" = "$WANT_SHA" ] && echo "OBJECT SHA: OK" || echo "OBJECT SHA: FAIL"
rm -f "$RESTORE_DIR/obj.bin"
```

Service-role variant (automated check, no user needed; the key is the scratch stack's own local key and works only against the scratch API):

```bash
curl -s -o "$RESTORE_DIR/obj.bin" -w '%{http_code}\n' -H "apikey: $SERVICE_ROLE_KEY" -H "Authorization: Bearer $SERVICE_ROLE_KEY" \
  "http://127.0.0.1:54331/storage/v1/object/authenticated/note-images/$OBJ"
[ "$(sha256sum "$RESTORE_DIR/obj.bin" | cut -d' ' -f1)" = "$WANT_SHA" ] && echo "OBJECT SHA: OK" || echo "OBJECT SHA: FAIL"
rm -f "$RESTORE_DIR/obj.bin"
```

Both variants must print `200` and `OBJECT SHA: OK`. Object names are `<uuid>/<uuid>/<uuid>/<uuid>.webp` style (letters, digits, `-`, `.`, `/`), so no URL-encoding is needed; encode the path if a future name has other characters. The downloaded file is removed inside `$RESTORE_DIR`, which section 8 deletes anyway.

## 8. Teardown

```bash
unset TOKEN EMAIL OBJ line WANT_SHA
# the guard makes sure --no-backup can only delete the scratch volumes, never the dev stack's
grep -qx 'project_id = "noteitdown-restore"' "${SCRATCH:?}/supabase/config.toml" &&
  npx supabase --workdir "${SCRATCH:?}" stop --no-backup      # --no-backup deletes the Docker volumes (they hold the restored PII)
rm -rf -- "$RESTORE_DIR"
docker ps -a --format '{{.Names}}' | grep noteitdown-restore || echo "no containers"
docker volume ls --format '{{.Name}}' | grep noteitdown-restore || echo "no volumes"
ls "$BACKUP_ROOT"      # only *.tar.gz.gpg, *.manifest.txt and restore-stack/ should remain
```

`restore-stack/` holds only config and version pins; keep it for the next restore.

## 9. Troubleshooting

| Symptom                                                                                              | Cause / fix                                                                                                                                                                                                                                                                           |
| ---------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `port is already allocated` on start                                                                 | A dev-stack port leaked into the scratch config. Re-run the check in 3.4; stop the scratch stack (`stop --no-backup`), fix, start again.                                                                                                                                              |
| `Bind for 0.0.0.0:54332 failed`                                                                      | Another scratch stack (or process) uses it: `docker ps` and `ss -ltn \| grep 5433`.                                                                                                                                                                                                   |
| Scratch CLI talks to production                                                                      | `project-ref`, `pooler-url` or `linked-project.json` is present in `$SCRATCH/supabase/.temp`. Delete them and `stop --no-backup`. Never run the scratch stack with `--linked`.                                                                                                        |
| `must be owner of ...` / `permission denied` for `ALTER ... OWNER TO "supabase_admin"`               | Fix 5.1a was not applied to `schema.sql`.                                                                                                                                                                                                                                             |
| `role "cli_login_postgres" ...` errors                                                               | Fixes 5.1b and 5.1c were not applied to `roles.sql`.                                                                                                                                                                                                                                  |
| `permission denied for parameter ...`                                                                | Fix 5.1d (the `GRANT SET ON PARAMETER` line in `roles.sql`) was not applied.                                                                                                                                                                                                          |
| `permission denied for table buckets_vectors` / `vector_indexes`                                     | Fix 5.1e (drop their empty COPY blocks in `data.sql`) was not applied.                                                                                                                                                                                                                |
| `"supabase_admin" is a reserved role, only superusers can modify it`                                 | Fix 5.1f (the `ALTER ROLE "supabase_admin"` line in `roles.sql`) was not applied.                                                                                                                                                                                                     |
| `column "..." of relation "<auth or storage table>" does not exist`                                  | Version drift: the backed-up project runs a newer GoTrue/Storage than the scratch pins. Refresh the pins (3.5: `supabase link`, `supabase services`), `stop --no-backup`, copy the five files again, start, load again. Never edit the dump to drop the column.                       |
| `role "..." already exists`                                                                          | The scratch DB was loaded before. Reset it: `stop --no-backup`, `start`, load again.                                                                                                                                                                                                  |
| Load fails with a duplicate key or `relation already exists`                                         | The scratch DB is not empty (an earlier partial run). Same reset as above. A failed `--single-transaction` load rolls back completely, so this means an earlier run committed.                                                                                                        |
| Load error you do not recognise                                                                      | The transaction applied nothing. Read the `psql` error (it names a statement, not row data), fix the decrypted file, re-run all of 5.2. `-U supabase_admin` is a last resort: it is a superuser and hides ownership problems, so objects end up owned differently than in production. |
| Counts mismatch only for `auth.sessions`, `auth.refresh_tokens`, `auth.audit_log_entries` and larger | You signed in before counting. Tear down, restore again, count first.                                                                                                                                                                                                                 |
| Upload fails or duplicates objects                                                                   | See the rows-vs-files rule in section 6.                                                                                                                                                                                                                                              |
| Sign-in returns `invalid_credentials`                                                                | Wrong password, or the load did not include `auth.users`/`auth.identities`; re-check the counts.                                                                                                                                                                                      |
| Image GET returns 404                                                                                | The object is not uploaded, or uploaded under a nested path (`note-images/note-images/...`); check section 6.                                                                                                                                                                         |
| Image GET returns 403 / 400 with a user token                                                        | RLS: the token's user is not the owner of that folder. Use an object of the signed-in account or the service-role variant.                                                                                                                                                            |
| `docker volume ls` still shows `noteitdown-restore` volumes                                          | `stop` was run without `--no-backup`. Run `npx supabase --workdir "${SCRATCH:?}" stop --no-backup` again, or `docker volume rm <name>`.                                                                                                                                               |
