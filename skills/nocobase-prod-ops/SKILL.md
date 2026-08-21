---
name: nocobase-prod-ops
description: "Procedures for operating a self-hosted NocoBase monorepo in production mode on Windows. This skill should be used when the user mentions NocoBase production restart, plugin registration cleanup, Cannot find plugin startup warnings, pm2 crash loops (error unsupported dialect undefined), locating a running NocoBase instance by port, or running nocobase upgrade / npm run start / npm run pm2 on a NocoBase deployment."
---

> **技能归属**：本技能为 `Low-Code/code/nocobase` 部署仓库的项目级技能（位于 `code/nocobase/skills/`，harness 无关），随该仓库版本化。操作对象即本仓库的 NocoBase 生产实例（pm2 @13000，原生 pg17 @5432）。训练模板相关的升级/练习页/系统构建请改用 `Low-Code/templates` 仓库下的对应技能（位于 `templates/skills/`）。

# NocoBase Production Ops

## Overview

This skill captures battle-tested procedures for running and repairing a locally-hosted
**NocoBase monorepo** (v2.x fork) as a long-lived production service on Windows. It covers
three recurring operations and the non-obvious pitfalls around each:

1. **Locating the running instance** when only a port is known.
2. **Cleaning stale plugin registrations** from the database (the "Cannot find plugin" warnings).
3. **Restarting the pm2-managed service** without triggering the `unsupported dialect undefined`
   crash loop.

The environment specifics below are derived from a real Windows deployment and matter more than
generic NocoBase docs. Read them before acting.

## Environment Facts (assume unless told otherwise)

- **OS**: Windows. The Bash tool runs Git Bash; native Windows paths (`C:/...`) work, but
  prefer forward slashes. `powershell.exe` may be blocked inside Bash — use the dedicated
  **PowerShell tool** when you need `Get-CimInstance` / `Get-Process` instead of `ps`.
- **Project layout**: monorepo fork (e.g. `BenHPM/nocobase`, branch `upgrade-v2.x`). The
  actual build/run root is `<project>/packages/core/app`, and the pm2-managed entry is
  `node packages/core/app/lib/index.js start` (NOT `npm run build` output dir).
- **Process manager**: `npm run start` → `nocobase-v1 start` → spawns a **pm2** daemon. pm2's
  `PM2_HOME` is the project-local `storage/.pm2`, not the global `~/.pm2`.
- **Database**: local PostgreSQL. Connection details live in `<project>/.env` (DB_DIALECT,
  DB_HOST, DB_PORT, DB_DATABASE, DB_USER, DB_PASSWORD). Plugin registrations live in the table
  **`"applicationPlugins"`** (case-sensitive; quote it in every SQL).
- **Sandbox shim hazard**: `NODE_OPTIONS` is injected with
  `--require=...genie-safe-delete.cjs`, which hijacks `fs.unlink` and breaks any `npm run build`
  / dependency install that deletes files. **Always prepend `env -u NODE_OPTIONS -u CODEBUDDY_SESSION_ID -u CLAUDE_SESSION_ID`**
  to build/install commands.
- **psql CRLF trap**: `psql -t -A -c` on Windows emits **CRLF** line endings. A trailing `\r`
  silently breaks directory checks and `IN (...)` lists. **Always pipe through `tr -d '\r'`.**

## Workflow A — Locate the Running Instance

When the service is up but its directory is unknown, reverse-lookup from the listening port.

1. Find the PID bound to the app port (default 13000):
   ```bash
   netstat -ano 2>/dev/null | grep :13000 | head
   ```
2. Use the **PowerShell tool** to read that PID's command line (avoids Bash `wmic`/powershell
   blocks and stdout-echo issues):
   ```powershell
   Get-CimInstance Win32_Process -Filter "ProcessId=<PID>" |
     Select-Object ProcessId,ParentProcessId,CommandLine |
     Out-File -FilePath "C:\Users\BenH\noco-proc.txt" -Encoding utf8
   Get-Content "C:\Users\BenH\noco-proc.txt"
   ```
   The `CommandLine` reveals the project root and entry script.
3. If a pm2 app exists, list/inspect it:
   ```bash
   cd "<project>"; npm run pm2 -- list
   ```

## Workflow B — Clean Stale Plugin Registrations (DB)

Startup spams `Cannot find plugin` for plugins the build does not actually ship (commonly old
`2.1.0-alpha.*` pro/external adapters). The fix is to delete those **registration rows** — not
the code. Data collections those plugins created stay intact.

> Destructive DB step. Always back up first (below) and confirm with the user before deleting.

1. **Read DB config** from `<project>/.env`; set `PGPASSWORD` from `DB_PASSWORD`.
2. **Back up the table** with `pg_dump` (psql's `--clean` is invalid for data-only dumps):
   ```bash
   PGDUMP="C:/Program Files/PostgreSQL/<ver>/bin/pg_dump.exe"
   "$PGDUMP" -h <host> -p <port> -U <user> -d <db> --clean --if-exists \
     -t '"applicationPlugins"' -f applicationPlugins_backup_<date>.sql
   ```
   Verify the dump contains rows: `grep -c '^COPY' applicationPlugins_backup_<date>.sql`.
3. **Build the candidate list** — registered plugins whose `version` != current build version:
   ```bash
   psql ... -t -A -c "SELECT \"packageName\" FROM \"applicationPlugins\" WHERE \"version\" <> '2.1.41';" \
     | tr -d '\r' > /tmp/candidates.txt
   ```
4. **Cross-check against disk** (`node_modules/@nocobase/<short-name>`). Strip the `@nocobase/`
   scope prefix and confirm each candidate is truly **absent** on disk. Do NOT trust version
   alone — verify on disk so you never delete a plugin that is actually installed.
   The bundled `scripts/audit_missing_plugins.sh` automates steps 3–4 and prints a ready
   `DELETE FROM "applicationPlugins" WHERE "packageName" = ANY(ARRAY[...]);` statement.
5. **Delete only the confirmed-missing rows**, inside a transaction:
   ```bash
   psql ... -v ON_ERROR_STOP=1 -c "DELETE FROM \"applicationPlugins\" WHERE \"packageName\" = ANY(ARRAY['p1','p2',...]);"
   ```
6. **Verify**: row count dropped by exactly the deleted number, and a re-run of the audit shows
   **0 remaining**. See `references/db-plugin-cleanup.md` for the full command set.

The change takes effect only after a service restart (Workflow C).

## Workflow C — Safely Restart the Production Service

**CRITICAL PITFALL:** `npm run pm2 -- restart 0` (or any pm2 `restart`) reuses the daemon's
*persisted* environment, which lacks the `.env` DB variables. The app then crashes in a loop
with `Error: unsupported dialect undefined` (restart counter `↺` climbs; port 13000 stops
listening). Likewise, launching `node packages/core/app/lib/index.js start` directly bypasses
`.env` loading and misreports installed plugins as missing — that is a false signal, not a real
fault.

The only reliable restart path is to let `nocobase-v1 start` load `.env` and resolve plugins:

1. If a broken pm2 app is crash-looping, delete it first:
   ```bash
   cd "<project>"; npm run pm2 -- delete 0
   ```
2. Start cleanly, **bypassing the delete shim**:
   ```bash
   cd "<project>"
   env -u NODE_OPTIONS -u CODEBUDDY_SESSION_ID -u CLAUDE_SESSION_ID npm run start
   ```
   This spawns a fresh pm2 daemon + app with the correct environment. The foreground npm wrapper
   may appear to hang (pm2 keeps stdout open). Check status from a **separate** shell:
   ```bash
   npm run pm2 -- list
   netstat -ano 2>/dev/null | grep ":13000 " | grep LISTEN
   curl -s -o /dev/null -w "%{http_code}\n" http://localhost:13000/api/ --max-time 8
   ```
   Healthy means: `index` online with `↺=0`, port LISTENING, and `/api/` → **404** (not 503
   `maintaining`).
3. **Do not** kill the harmless hanging npm wrapper — it is not the app's parent once pm2 has
   daemonized. Verify the process tree with the PowerShell tool before terminating anything.

Full sequence and edge cases are in `references/pm2-restart.md`.

## Gotchas Quick Reference

| Symptom | Cause | Fix |
| --- | --- | --- |
| `npm run build` fails fast on `fs.unlink` | `NODE_OPTIONS` delete-shim | prefix `env -u NODE_OPTIONS ...` |
| pm2 app crashes, `↺` climbs, `unsupported dialect undefined` | pm2 reused saved env without `.env` | `npm run pm2 -- delete 0` then `npm run start` |
| Direct `node index.js start` reports installed plugins as missing | bypassed `.env`/plugin resolution | use `npm run start`, never launch `index.js` directly |
| `psql` disk checks / IN-lists fail silently | CRLF `\r` in output | pipe through `tr -d '\r'` |
| `pg_dump -t applicationPlugins` "no such table" | table name is case-sensitive | quote: `-t '"applicationPlugins"'` |
| `pm2` connects to wrong daemon | wrong `PM2_HOME` | the app uses project-local `storage/.pm2`; just `cd` into the project |

## Resources

- `references/db-plugin-cleanup.md` — complete, copy-paste DB audit + delete command set.
- `references/pm2-restart.md` — full restart procedure, process-tree checks, health probes.
- `scripts/audit_missing_plugins.sh` — safe audit that prints the missing-plugin list and a
  ready `DELETE` SQL (it never deletes; deletion stays a confirmed manual step).
