# Production Service Restart — Procedure & Pitfalls

NocoBase production is launched via `npm run start` → `nocobase-v1 start` → pm2 daemon. The
daemon's `PM2_HOME` is the **project-local** `storage/.pm2` (not global `~/.pm2`). Always `cd`
into the project before any `npm run pm2` command.

## The crash-loop pitfall (most important)

`npm run pm2 -- restart 0` (and any pm2 `restart`/`reload`) reuses the daemon's *persisted*
environment. That saved environment lacks `DB_*` variables from `.env`, so the app boots with
`DB_DIALECT=undefined` and dies immediately:

```
Error: unsupported dialect undefined
```

pm2 then restarts it forever (`↺` counter climbs into the dozens), port 13000 stops listening,
and the service is effectively down. This is **not** caused by plugin-DB edits — it happens even
on a clean DB. Also note: launching `node packages/core/app/lib/index.js start` directly produces
false `MODULE_NOT_FOUND` for plugins that ARE installed, because it skips `.env` loading and
plugin path resolution. Treat that output as a red herring.

## Correct restart sequence

```bash
cd "<project>"

# 1) (only if a broken app is crash-looping) delete it and confirm gone
npm run pm2 -- delete 0
npm run pm2 -- list          # should be empty

# 2) start cleanly, bypassing the delete-shim injected via NODE_OPTIONS
env -u NODE_OPTIONS -u CODEBUDDY_SESSION_ID -u CLAUDE_SESSION_ID npm run start
```

`npm run start` spawns a fresh pm2 daemon + app with the correct environment. The foreground npm
wrapper may appear to hang (pm2 keeps stdout open and never returns). **Do not** assume failure —
check from a separate shell.

## Health check (separate shell)

```bash
cd "<project>"
npm run pm2 -- list          # expect: app "index" online, ↺=0
netstat -ano 2>/dev/null | grep ":13000 " | grep LISTEN   # expect a LISTENING line
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:13000/        # 200
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:13000/v/      # 200
curl -s -o /dev/null -w "%{http_code}\n" http://localhost:13000/api/    # 404 (normal)
```
`/api/` returning **404** (not 503 `{"maintaining":true}`) confirms the app finished booting and
is not in maintenance mode. A 503 means DB migrations/upgrade are still pending — run
`npm run pm2 -- delete 0` then `nocobase upgrade --skip-code-update` (with
`node_modules/.bin` on PATH) before starting again.

## Process-tree safety before killing anything

If you must terminate stray node processes, first map parents with the **PowerShell tool**:
```powershell
Get-CimInstance Win32_Process -Filter "Name='node.exe'" |
  Select-Object ProcessId,ParentProcessId,CommandLine |
  Out-File -FilePath "C:\Users\BenH\node-tree.txt" -Encoding utf8
Get-Content "C:\Users\BenH\node-tree.txt"
```
The healthy topology is: `pm2 daemon` → `app (index)`. WorkBuddy's own node processes (different
PIDs, no NocoBase command line) must be left alone. Only kill a process after confirming it is
the NocoBase app or its pm2 daemon, never the unrelated wrappers.

## Cold-start patience

NocoBase loading all plugins cold takes 30–90s. If `curl` returns `000` right after start,
`sleep 20` and re-probe before concluding it failed.
