#!/usr/bin/env bash
# audit_missing_plugins.sh
#
# Safe audit for a NocoBase production DB: lists plugin registration rows whose version
# differs from the current build AND that are truly absent on disk, then prints a ready
# DELETE SQL. This script NEVER deletes anything — deletion is a confirmed manual step
# performed by the operator after reviewing the output.
#
# Usage:
#   NB_PSQL="C:/Program Files/PostgreSQL/17/bin/psql.exe" \
#   NB_PGPASSWORD=nocobase NB_DB_HOST=localhost NB_DB_PORT=5432 \
#   NB_DB_USER=nocobase NB_DB_NAME=nocobase \
#   NB_BASE="D:/path/to/nocobase" NB_VERSION=2.1.41 \
#   bash audit_missing_plugins.sh
#
# All NB_* variables are optional; the defaults below mirror the documented Windows
# deployment. Override via environment to target a different setup.

set -euo pipefail

PSQL="${NB_PSQL:-C:/Program Files/PostgreSQL/17/bin/psql.exe}"
PGHOST="${NB_DB_HOST:-localhost}"
PGPORT="${NB_DB_PORT:-5432}"
PGUSER="${NB_DB_USER:-nocobase}"
PGDB="${NB_DB_NAME:-nocobase}"
BASE="${NB_BASE:-.}"
VERSION="${NB_VERSION:-2.1.41}"
NM="$BASE/node_modules/@nocobase"

export PGPASSWORD="${NB_PGPASSWORD:-nocobase}"

echo "== NocoBase missing-plugin audit =="
echo "   psql   : $PSQL"
echo "   db     : $PGUSER@$PGHOST:$PGPORT/$PGDB"
echo "   base   : $BASE"
echo "   version: $VERSION"
echo

# 1) candidate registered plugins with a non-matching version (strip CRLF!)
candidates=$( "$PSQL" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDB" \
  -t -A -c "SELECT \"packageName\" FROM \"applicationPlugins\" WHERE \"version\" <> '$VERSION';" \
  2>/dev/null | tr -d '\r' )

total_reg=$("$PSQL" -h "$PGHOST" -p "$PGPORT" -U "$PGUSER" -d "$PGDB" \
  -t -A -c "SELECT count(*) FROM \"applicationPlugins\";" 2>/dev/null | tr -d '\r' )
echo "Registered plugins total : $total_reg"

cand_count=$(printf '%s\n' "$candidates" | grep -c . || true)
echo "Version-mismatch candidates: $cand_count"
echo

# 2) cross-check each candidate against disk
missing=()
while IFS= read -r full; do
  [ -z "$full" ] && continue
  short="${full#@nocobase/}"
  if [ -d "$NM/$short" ]; then
    echo "PRESENT : $full"
  else
    echo "MISSING : $full"
    missing+=("$full")
  fi
done <<< "$candidates"

echo
echo "== TRULY MISSING ON DISK ($(printf '%s\n' "${missing[@]}" | grep -c . || true)) =="
printf '%s\n' "${missing[@]}"

# 3) print ready DELETE SQL (idempotent; safe to re-run)
if [ "${#missing[@]}" -gt 0 ]; then
  sql="DELETE FROM \"applicationPlugins\" WHERE \"packageName\" = ANY(ARRAY["
  for n in "${missing[@]}"; do sql+="'$n',"; done
  sql="${sql%,}]);"
  echo
  echo "== READY DELETE SQL (review, then run manually inside a transaction) =="
  echo "$sql"
else
  echo
  echo "No missing plugins — nothing to clean."
fi
