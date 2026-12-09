#!/usr/bin/env bash
# Full encrypted backup of a Supabase project: roles, schema, data (incl. auth.* and
# storage.* rows), the managed-schema objects that schema.sql misses, and the raw files
# of the `note-images` bucket.
#
# Usage (from the repo root):  bash scripts/backup-prod.sh <local|linked>
#   local   the dev stack started with `npx supabase start`
#   linked  the production project this repo is linked to (`npx supabase login` + DB password)
#
# Env:
#   BACKUP_ROOT          output folder, must be outside the repo (default ~/backups/noteitdown)
#   SUPABASE_DB_PASSWORD only for `linked`; prompted for (hidden) when unset
#   KEEP_WORK=1          keep the plaintext working folder when the backup fails (debugging
#                        only; it holds PII). By default a failed run deletes it.
# The gpg passphrase is always asked for by gpg/pinentry, never taken from env or args.
#
# Output: <BACKUP_ROOT>/<target>-<UTC YYYYMMDD-HHMMSS>.tar.gz.gpg plus a PII-free
# <...>.manifest.txt. Restore procedure: docs/runbooks/backup-restore.md.
set -euo pipefail
shopt -s inherit_errexit # a failing step inside $( … ) fails the script (bash >= 4.4)
umask 077

readonly EXPECTED_CLI_VERSION="2.120.0"
readonly BUCKET="note-images"
# Managed-schema objects created by our migrations; a rename there must be mirrored here
# (see docs/reference/contract-surfaces.md).
readonly EXPECTED_MANAGED_OBJECTS=(
  on_auth_user_created
  note_images_objects_insert_own_note
  note_images_objects_select_own_folder
  note_images_objects_delete_own_folder
)
readonly REQUIRED_ARCHIVE_ENTRIES=(
  roles.sql schema.sql data.sql managed_schema.sql managed_objects.sql
  history_schema.sql history_data.sql MANIFEST.txt storage/
)

WORK=""
ARCHIVE=""
ARCHIVE_UNVERIFIED=0
EXPECTED_OBJECTS=""
ACTUAL_OBJECTS=""
DB_PASSWORD=""
SERVICES_JSON=""
PROJECT_REF=""

log() { printf '%s\n' "$*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

on_exit() {
  local rc=$?
  trap '' INT TERM HUP # a second Ctrl-C must not cut the cleanup short
  rm -f -- "$EXPECTED_OBJECTS" "$ACTUAL_OBJECTS"
  if ((rc != 0)); then
    if ((ARCHIVE_UNVERIFIED)) && [[ -n $ARCHIVE && -f $ARCHIVE ]]; then
      rm -f -- "$ARCHIVE"
      log "Removed the unverified archive $ARCHIVE"
    fi
    if [[ -n $WORK && -d $WORK ]]; then
      # The data can always be dumped again, so a failed run keeps no plaintext unless asked to.
      if [[ ${KEEP_WORK:-} != 1 ]] && rm -rf -- "$WORK"; then
        log "Backup FAILED. Removed the plaintext working folder $WORK (set KEEP_WORK=1 to keep it for debugging)."
      else
        log "WARNING: backup FAILED. The plaintext working folder still holds PII (emails, password hashes, images):"
        log "  $WORK"
        log "Delete it (rm -rf) once you no longer need it."
      fi
    fi
  fi
}
trap on_exit EXIT
# Route Ctrl-C and a closed terminal through on_exit too.
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# ---------------------------------------------------------------- arguments / location

[[ $# -eq 1 && ( $1 == local || $1 == linked ) ]] || die "usage: bash scripts/backup-prod.sh <local|linked>"
TARGET=$1
TARGET_FLAG="--$TARGET"

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git repository"
[[ $(pwd -P) == "$(realpath "$REPO_ROOT")" ]] || die "run from the repo root ($REPO_ROOT); --linked reads supabase/.temp/project-ref"
[[ -f supabase/config.toml ]] || die "supabase/config.toml not found; run from the repo root"

BACKUP_ROOT=$(realpath -m -- "${BACKUP_ROOT:-$HOME/backups/noteitdown}")
REPO_REAL=$(realpath "$REPO_ROOT")
if [[ $BACKUP_ROOT == "$REPO_REAL" || $BACKUP_ROOT == "$REPO_REAL"/* ]]; then
  die "BACKUP_ROOT ($BACKUP_ROOT) is inside the repo; choose a folder outside it"
fi

# ---------------------------------------------------------------- preflight

for tool in docker gpg tar sha256sum awk npx; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required tool: $tool"
done

CLI_VERSION=$(npx supabase --version 2>/dev/null | head -n 1 || true)
[[ -n $CLI_VERSION ]] || die "npx supabase --version failed"
if [[ $CLI_VERSION != "$EXPECTED_CLI_VERSION" ]]; then
  log "WARN: Supabase CLI is $CLI_VERSION, this script was written against $EXPECTED_CLI_VERSION"
fi

if [[ $TARGET == local ]]; then
  npx supabase status >/dev/null 2>&1 || die "local stack is not running (npx supabase start)"
else
  [[ -s supabase/.temp/project-ref ]] || die "supabase/.temp/project-ref is missing; run 'npx supabase link' first"
  PROJECT_REF=$(<supabase/.temp/project-ref)
  # Shown before the password prompt so a repo linked to the wrong project is caught early.
  log "Linked project: $PROJECT_REF"
  npx supabase storage ls "ss:///$BUCKET" --linked --experimental >/dev/null 2>&1 ||
    die "cannot reach the linked project's Storage; run 'npx supabase login' and check supabase/.temp/project-ref"
  command -v jq >/dev/null 2>&1 || die "missing required tool: jq"
  SERVICES_JSON=$(npx supabase services -o json 2>/dev/null) || die "npx supabase services failed"
  jq -e 'type == "array" and any(.[]; .remote != "")' <<<"$SERVICES_JSON" >/dev/null ||
    die "npx supabase services returned no live versions of the linked project"
  # The scratch restore copies supabase/.temp/*-version; stale pins break it (new columns in
  # managed schemas). The backup itself is still valid, so this only warns.
  STALE_PINS=$(jq -r '.[] | select(.remote != "" and .remote != .local) | "  \(.name): supabase/.temp \(.local), live \(.remote)"' <<<"$SERVICES_JSON")
  if [[ -n $STALE_PINS ]]; then
    log "WARN: supabase/.temp version pins differ from the live project (run 'npx supabase link' before a restore):"
    log "$STALE_PINS"
  fi
  if [[ -n ${SUPABASE_DB_PASSWORD:-} ]]; then
    DB_PASSWORD=$SUPABASE_DB_PASSWORD
  else
    [[ -r /dev/tty ]] || die "SUPABASE_DB_PASSWORD is unset and there is no terminal to prompt on"
    IFS= read -rsp "Production database password: " DB_PASSWORD </dev/tty
    log ""
  fi
  [[ -n $DB_PASSWORD ]] || die "empty database password"
fi
if tty -s; then
  GPG_TTY=$(tty)
  export GPG_TTY
fi

# ---------------------------------------------------------------- helpers

# `supabase db dump` into $1 with the remaining args. The password reaches the CLI only
# through its environment, never through argv.
db_dump() {
  local out=$1
  shift
  if [[ $TARGET == linked ]]; then
    SUPABASE_DB_PASSWORD=$DB_PASSWORD npx supabase db dump "$TARGET_FLAG" -f "$out" "$@" >/dev/null
  else
    npx supabase db dump "$TARGET_FLAG" -f "$out" "$@" >/dev/null
  fi
}

# Prints "<schema.table> <rows>" for every COPY block of a dump file.
copy_row_counts() {
  awk '
    inblock && /^\\\.$/ { print name, n; inblock = 0; next }
    inblock { n++; next }
    /^COPY / { name = $2; gsub(/"/, "", name); n = 0; inblock = 1 }
  ' "$1"
}

# Prints the `name` of every row of "storage"."objects" that belongs to bucket $2 in the
# COPY block of dump $1. Column positions are read from the COPY header, not hardcoded.
bucket_object_names() {
  awk -F'\t' -v bucket="$2" '
    function unesc(s,   out, i, c, nx) {
      out = ""
      for (i = 1; i <= length(s); i++) {
        c = substr(s, i, 1)
        if (c == "\\") {
          nx = substr(s, i + 1, 1); i++
          if (nx == "t") out = out "\t"; else if (nx == "n") out = out "\n"; else out = out nx
        } else out = out c
      }
      return out
    }
    inblock && /^\\\.$/ { inblock = 0; next }
    inblock { if (unesc($bcol) == bucket) print unesc($ncol); next }
    /^COPY "storage"."objects" \(/ {
      seen = 1
      cols = $0
      sub(/^[^(]*\(/, "", cols); sub(/\) FROM stdin;.*$/, "", cols)
      gsub(/[" ]/, "", cols)
      m = split(cols, c, ",")
      for (i = 1; i <= m; i++) { if (c[i] == "name") ncol = i; if (c[i] == "bucket_id") bcol = i }
      if (!ncol || !bcol) { print "COPY header lacks name/bucket_id" > "/dev/stderr"; exit 2 }
      inblock = 1
    }
    # No COPY block means a dump-format change, not an empty bucket: fail instead of passing 0 = 0.
    END { if (!seen) { print "data.sql has no storage.objects COPY block" > "/dev/stderr"; exit 3 } }
  ' "$1"
}

# Complete statements of our managed-schema objects, copied out of managed_schema.sql.
# The CLI rewrites CREATE TRIGGER to CREATE OR REPLACE TRIGGER and strips `--` comments.
extract_managed_objects() {
  awk '
    /^CREATE (OR REPLACE )?TRIGGER "[^"]+" .* ON "auth"\."users"/ { print; print ""; next }
    /^CREATE POLICY "[^"]+" ON "storage"\."objects"/ { inpol = 1 }
    inpol { print; if ($0 ~ /;[[:space:]]*$/) { inpol = 0; print "" } }
  ' "$1"
}

# Names of the statements extract_managed_objects produced, one per line.
managed_object_names() {
  grep -oE '^CREATE (OR REPLACE )?(TRIGGER|POLICY) "[^"]+"' "$1" | sed -E 's/^[^"]*"([^"]+)"$/\1/' | LC_ALL=C sort -u
}

# The download nests differently depending on whether the destination exists
# (observed with CLI 2.120.0): an existing dir gets <dir>/note-images/<name>, a missing one
# gets <dir>/<name>. We always pre-create the dir, and still normalise defensively so the
# layout contract storage/note-images/<object name> holds either way.
normalise_storage_layout() {
  local dir=$1
  mkdir -p "$dir/$BUCKET"
  local stray
  stray=$(find "$dir" -mindepth 1 -maxdepth 1 ! -name "$BUCKET" -print -quit)
  if [[ -n $stray ]]; then
    log "Storage download was not nested under $BUCKET/; normalising"
    find "$dir" -mindepth 1 -maxdepth 1 ! -name "$BUCKET" -exec mv -t "$dir/$BUCKET" {} +
  fi
}

service_versions() {
  if [[ $TARGET == linked ]]; then
    # Live versions from `supabase services`, not supabase/.temp/*-version: those only refresh
    # on `supabase link` and go stale when the platform upgrades the project (e.g. on resume).
    jq -r '.[] | select(.remote != "") | "\(.name) \(.remote)"' <<<"$SERVICES_JSON"
    if [[ -f supabase/.temp/storage-migration ]]; then
      printf 'storage-migration %s (supabase/.temp, as of the last supabase link)\n' "$(<supabase/.temp/storage-migration)"
    fi
  else
    # `supabase status` does not print image tags; read them from the running containers.
    local project_id
    project_id=$(sed -n 's/^project_id[[:space:]]*=[[:space:]]*"\(.*\)"/\1/p' supabase/config.toml | head -n 1)
    docker ps --format '{{.Names}} {{.Image}}' |
      awk -v suffix="_$project_id" 'index($1, suffix) == length($1) - length(suffix) + 1 { n = $1; sub(suffix "$", "", n); sub(/^supabase_/, "", n); print n, $2 }' |
      LC_ALL=C sort
  fi
}

# ---------------------------------------------------------------- backup

STAMP=$(date -u +%Y%m%d-%H%M%S)
NAME="$TARGET-$STAMP"
mkdir -p -m 700 "$BACKUP_ROOT"
NEW_WORK="$BACKUP_ROOT/$NAME"
[[ ! -e $NEW_WORK && ! -e $NEW_WORK.tar.gz.gpg ]] || die "$NAME already exists in $BACKUP_ROOT"
mkdir -m 700 "$NEW_WORK"
# Set only once this run owns the folder: on_exit deletes $WORK on failure.
WORK=$NEW_WORK
log "Backing up $TARGET into $WORK"

log "[1/6] dumping roles, schema, data"
db_dump "$WORK/roles.sql" --role-only
db_dump "$WORK/schema.sql"
db_dump "$WORK/data.sql" --data-only --use-copy
log "[2/6] dumping managed schemas and migration history"
db_dump "$WORK/managed_schema.sql" --schema auth,storage
db_dump "$WORK/history_schema.sql" --schema supabase_migrations
# --use-copy so the manifest can count the history rows (without it the dump is one INSERT).
db_dump "$WORK/history_data.sql" --data-only --use-copy --schema supabase_migrations

log "[3/6] extracting managed objects"
extract_managed_objects "$WORK/managed_schema.sql" >"$WORK/managed_objects.sql"
FOUND_NAMES=$(managed_object_names "$WORK/managed_objects.sql")
MISSING=()
for n in "${EXPECTED_MANAGED_OBJECTS[@]}"; do
  grep -qxF "$n" <<<"$FOUND_NAMES" || MISSING+=("$n")
done
((${#MISSING[@]} == 0)) || die "managed_objects.sql lacks expected object(s): ${MISSING[*]} (renamed in a migration? update EXPECTED_MANAGED_OBJECTS)"
EXTRA_NAMES=$(grep -vxF -f <(printf '%s\n' "${EXPECTED_MANAGED_OBJECTS[@]}") <<<"$FOUND_NAMES" || true)
if [[ -n $EXTRA_NAMES ]]; then
  log "WARN: managed_objects.sql also holds objects not in the expected list (kept):"
  sed 's/^/  /' <<<"$EXTRA_NAMES" >&2
fi

log "[4/6] downloading bucket $BUCKET"
EXPECTED_OBJECTS=$(mktemp)
ACTUAL_OBJECTS=$(mktemp)
bucket_object_names "$WORK/data.sql" "$BUCKET" | LC_ALL=C sort >"$EXPECTED_OBJECTS"
OBJECT_COUNT=$(wc -l <"$EXPECTED_OBJECTS")
log "  data.sql lists $OBJECT_COUNT object(s)"
mkdir -m 700 "$WORK/storage"
if ((OBJECT_COUNT > 0)); then
  # stdout is one huge JSON line and stderr one line per object (paths contain user ids):
  # keep both out of the terminal, show only the tail on failure.
  if ! DL_LOG=$(npx supabase storage cp -r "ss:///$BUCKET" "$WORK/storage" "$TARGET_FLAG" --experimental 2>&1 >/dev/null); then
    # mask uuids: object paths start with the user id
    tail -n 5 <<<"$DL_LOG" | cut -c1-300 | sed -E 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<uuid>/g' >&2
    die "storage download failed"
  fi
fi
normalise_storage_layout "$WORK/storage"

log "[5/6] integrity check"
(cd "$WORK/storage/$BUCKET" && find . -type f -printf '%P\n') | LC_ALL=C sort >"$ACTUAL_OBJECTS"
ONLY_IN_DB=$(LC_ALL=C comm -23 "$EXPECTED_OBJECTS" "$ACTUAL_OBJECTS")
ONLY_ON_DISK=$(LC_ALL=C comm -13 "$EXPECTED_OBJECTS" "$ACTUAL_OBJECTS")
if [[ -n $ONLY_IN_DB || -n $ONLY_ON_DISK ]]; then
  [[ -z $ONLY_IN_DB ]] || { log "In storage.objects but not downloaded:"; head -n 20 <<<"$ONLY_IN_DB" | sed 's/^/  /' >&2; }
  [[ -z $ONLY_ON_DISK ]] || { log "Downloaded but not in storage.objects:"; head -n 20 <<<"$ONLY_ON_DISK" | sed 's/^/  /' >&2; }
  die "bucket files and storage.objects rows differ"
fi
OBJECT_BYTES=$(find "$WORK/storage/$BUCKET" -type f -printf '%s\n' | awk '{ s += $1 } END { print s + 0 }')

# ---------------------------------------------------------------- manifest

# Counted up front: an empty section would make the runbook's count check pass vacuously.
ROW_COUNTS=$(copy_row_counts "$WORK/data.sql")
[[ -n $ROW_COUNTS ]] || die "data.sql has no COPY blocks to count"
HISTORY_COUNTS=$(copy_row_counts "$WORK/history_data.sql")
[[ -n $HISTORY_COUNTS ]] || die "history_data.sql has no COPY block to count"

SUMMARY=$(
  echo "target: $TARGET"
  [[ -z $PROJECT_REF ]] || echo "project_ref: $PROJECT_REF"
  echo "created_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "git: $(git rev-parse --short HEAD)$([[ -z $(git status --porcelain) ]] || echo ' (dirty)')"
  echo "supabase_cli: $CLI_VERSION"
  echo
  echo "## service versions ($([[ $TARGET == linked ]] && echo 'linked project, live via supabase services' || echo 'local containers'))"
  service_versions
  echo
  echo "## row counts per COPY table in data.sql (<schema.table> <rows>)"
  echo "$ROW_COUNTS"
  echo
  echo "## history_data.sql (<schema.table> <rows>)"
  echo "$HISTORY_COUNTS"
  echo
  echo "## storage bucket $BUCKET"
  echo "objects: $OBJECT_COUNT"
  echo "bytes: $OBJECT_BYTES"
  echo
  echo "## managed_objects.sql"
  echo "found: $(tr '\n' ' ' <<<"$FOUND_NAMES")"
  echo "extra: ${EXTRA_NAMES:+$(tr '\n' ' ' <<<"$EXTRA_NAMES")}"
)
{
  printf '%s\n\n' "$SUMMARY"
  echo "## sha256 of every file in $NAME (MANIFEST.txt excluded)"
  (cd "$WORK" && find . -type f ! -name MANIFEST.txt -print0 | LC_ALL=C sort -z | xargs -0 sha256sum)
} >"$WORK/MANIFEST.txt"

# ---------------------------------------------------------------- encrypt, verify, clean up

log "[6/6] encrypting (gpg will ask for a passphrase, twice to set it)"
ARCHIVE="$BACKUP_ROOT/$NAME.tar.gz.gpg"
ARCHIVE_UNVERIFIED=1
tar -C "$BACKUP_ROOT" -czf - "$NAME" | gpg --symmetric --no-symkey-cache --cipher-algo AES256 -o "$ARCHIVE"

log "Verifying the archive (enter the passphrase again)"
LISTING=$(gpg --decrypt --no-symkey-cache "$ARCHIVE" | tar -tz)
for entry in "${REQUIRED_ARCHIVE_ENTRIES[@]}"; do
  grep -qxF "$NAME/$entry" <<<"$LISTING" || die "archive does not list $NAME/$entry"
done
ARCHIVE_UNVERIFIED=0

ARCHIVE_SHA=$(sha256sum "$ARCHIVE" | awk '{ print $1 }')
{
  printf '%s\n\n' "$SUMMARY"
  echo "## archive"
  echo "file: $NAME.tar.gz.gpg"
  echo "sha256: $ARCHIVE_SHA"
} >"$BACKUP_ROOT/$NAME.manifest.txt"

rm -rf -- "$WORK"
WORK=""
log "Done."
log "  archive:  $ARCHIVE"
log "  manifest: $BACKUP_ROOT/$NAME.manifest.txt"
