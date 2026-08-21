# DB Plugin Registration Cleanup — Full Command Set

Applies to NocoBase monorepo on Windows with local PostgreSQL. Removes stale plugin
**registration rows** (the source of `Cannot find plugin` startup warnings) for plugins the
current build does not actually ship. Plugin-created data collections are left untouched.

## 0. Prerequisites

- Project `.env` (read DB_* values). Example:
  ```
  DB_DIALECT=postgres
  DB_HOST=localhost
  DB_PORT=5432
  DB_DATABASE=nocobase
  DB_USER=nocobase
  DB_PASSWORD=nocobase
  ```
- PostgreSQL client binaries: `C:/Program Files/PostgreSQL/<ver>/bin/`.
- The build version string, e.g. `2.1.41` (from `package.json` / running app).

Export once in the shell:
```bash
export PGPASSWORD=<DB_PASSWORD>
PSQL="C:/Program Files/PostgreSQL/<ver>/bin/psql.exe"
BASE="<project-root>"
NM="$BASE/node_modules/@nocobase"
```

Every `psql -t -A -c` output MUST be sanitized with `tr -d '\r'` (Windows CRLF).

## 1. Inspect the table

```bash
"$PSQL" -h <host> -p <port> -U <user> -d <db> -c '\d "applicationPlugins"'
"$PSQL" -h <host> -p <port> -U <user> -d <db> -t -A -c \
  "SELECT id, \"packageName\", \"version\", \"enabled\" FROM \"applicationPlugins\" ORDER BY \"packageName\";" \
  | tr -d '\r'
```

## 2. Backup (mandatory, before any delete)

`psql` has no `--clean` for data-only dumps; use `pg_dump`:
```bash
PGDUMP="C:/Program Files/PostgreSQL/<ver>/bin/pg_dump.exe"
BK="$BASE/applicationPlugins_backup_$(date +%Y%m%d).sql"
"$PGDUMP" -h <host> -p <port> -U <user> -d <db> --clean --if-exists -t '"applicationPlugins"' -f "$BK"
# verify
grep -c '^COPY' "$BK"     # number of data blocks
grep -c '^DROP' "$BK"     # has drop statements for restore
```
To restore later: `"$PSQL" -h <host> -p <port> -U <user> -d <db> -f "$BK"`

## 3. Build candidate list (registered but wrong version)

```bash
"$PSQL" -h <host> -p <port> -U <user> -d <db> -t -A -c \
  "SELECT \"packageName\" FROM \"applicationPlugins\" WHERE \"version\" <> '2.1.41';" \
  | tr -d '\r' > /tmp/candidates.txt
echo "candidates: $(wc -l < /tmp/candidates.txt)"
```

## 4. Cross-check against disk (verify true absence)

```bash
> /tmp/missing.txt
while IFS= read -r full; do
  [ -z "$full" ] && continue
  short="${full#@nocobase/}"
  [ -d "$NM/$short" ] || echo "$full" >> /tmp/missing.txt
done < /tmp/candidates.txt
echo "truly missing: $(wc -l < /tmp/missing.txt)"
cat /tmp/missing.txt
```
Confirm `missing.txt` contains only plugins you intend to disable. Compare its count against
the startup warning count.

## 5. Delete (confirmed, transactional)

```bash
mapfile -t arr < /tmp/missing.txt
SQL="DELETE FROM \"applicationPlugins\" WHERE \"packageName\" = ANY(ARRAY["
for n in "${arr[@]}"; do SQL+="'$n',"; done
SQL="${SQL%,}]);"
BEFORE=$("$PSQL" -h <host> -p <port> -U <user> -d <db> -t -A -c "SELECT count(*) FROM \"applicationPlugins\";" | tr -d '\r')
echo "$SQL" | "$PSQL" -h <host> -p <port> -U <user> -d <db> -v ON_ERROR_STOP=1
AFTER=$("$PSQL" -h <host> -p <port> -U <user> -d <db> -t -A -c "SELECT count(*) FROM \"applicationPlugins\";" | tr -d '\r')
echo "before=$BEFORE after=$AFTER deleted=$((BEFORE-AFTER))"
```

## 6. Verify cleanup complete

Re-run step 3+4; the missing count must be **0**. Then restart the service (see
`pm2-restart.md`) so the app re-reads the table and the warnings disappear.
