# ServerOps

Unattended maintenance for an always-on Windows box — the kind that hosts game servers and never gets rebooted on purpose.

Runs nightly, escalates itself to a deeper service every couple of weeks, and leaves you one HTML page in the morning that says whether anything needs you.

Nothing in it is game-specific. Palworld, Minecraft, Conan and anything else are entries in a config file.

---

## What it does

**Every night**

- Free space with trend, SMART health on every physical disk, pending-reboot check
- Gracefully stops configured servers — warn players, save, shut down, verify, escalate if it hangs
- Backs up server save data
- Takes a System Restore checkpoint
- Installs Windows updates and driver updates
- Security sweep: signature update, quick scan, threat history, firewall, BitLocker, failed-logon analysis, and drift detection on local admins, startup entries, Defender exclusions and listening ports
- Cleans temp, caches, crash dumps, update cache, old logs
- Reboots, then brings the servers back

**Every 14 days, additionally**

- Full antivirus scan
- `DISM /RestoreHealth` and `sfc /scannow`
- Component store cleanup
- TRIM on SSDs, defrag on HDDs — reads the media type per volume and picks the right one
- Read-only `chkdsk` scan
- Browser, Steam and thumbnail cache purge
- Largest-folders storage report
- A fresh debloat candidate list
- Compacts old reports into a rolling history

**Every morning**

A briefing page that leads with a single number: how many things need you. If that's *All clear*, close it.

<img src="docs/samples/morning-briefing.html" alt="" width="0" height="0">

> Open [`docs/samples/morning-briefing.html`](docs/samples/morning-briefing.html) and [`docs/samples/maintenance-report.html`](docs/samples/maintenance-report.html) in a browser to see what the output actually looks like.

---

## Install

Requires Windows 10/11 and an elevated PowerShell. Windows PowerShell 5.1 is fine; nothing needs PowerShell 7.

```powershell
git clone https://github.com/<you>/serverops.git C:\ServerOps
cd C:\ServerOps

# Your real server config is gitignored. Start from the template.
Copy-Item config\servers.example.json config\servers.json
notepad config\servers.json          # set your install paths

# Dry run first. Changes nothing, produces a real report.
.\Invoke-Maintenance.ps1 -WhatIf

# Then register the scheduled tasks
.\Install-MaintenanceTasks.ps1
```

Three tasks get registered:

| Task | Trigger | Runs as | Does |
|---|---|---|---|
| ServerOps Nightly Maintenance | daily 02:00 | SYSTEM | the whole run; escalates to deep on its own cadence |
| ServerOps Start Servers | at startup +90s | SYSTEM | brings servers back after any reboot, then builds the briefing |
| ServerOps Morning Briefing | at logon +30s | you | opens the briefing in your browser |

Servers come back at boot without anyone logging in — the logon task only opens a file that already exists.

The folder is self-locating. `logs/`, `reports/` and `backups/` are created beside the scripts, so you can move the whole thing to another drive without editing anything.

---

## Configuring servers

`config/servers.json` drives everything. A server needs a way to stop it, a way to start it, and a way to tell whether it's healthy.

```jsonc
{
  "name": "Palworld",
  "enabled": true,
  "processPattern": "PalServer*",
  "startAtBoot": true,

  "stop": {
    "method": "restApi",              // restApi | rcon | script | process
    "warnSeconds": 300,
    "api": {
      "base": "http://127.0.0.1:8212/v1/api",
      "user": "admin",
      "passwordFromFile": "C:\\SteamLibrary\\steamapps\\common\\PalServer\\Pal\\Saved\\Config\\WindowsServer\\PalWorldSettings.ini",
      "passwordPattern": "AdminPassword\\s*=\\s*\"([^\"]*)\""
    }
  },

  "start": {
    "method": "process",              // process | script | service
    "path": "C:\\SteamLibrary\\steamapps\\common\\PalServer\\PalServer.exe"
  },

  "health": { "method": "httpGet", "url": "http://127.0.0.1:8212/v1/api/info" },
  "backupPaths": ["...\\Pal\\Saved\\SaveGames"]
}
```

Stop methods: `restApi`, `rcon` (Source RCON — Minecraft, Conan, Valheim, ARK, anything speaking the protocol), `script`, `process`. Health checks: `httpGet`, `tcpPort`, `process`.

**Passwords are never written into this file.** Point `passwordFromFile` at the game's own config with a regex, or use `passwordEnvVar`. See [SECURITY.md](SECURITY.md).

Minecraft and Conan ship as worked examples, disabled.

---

## Debloat

A report you edit, then apply.

```powershell
.\New-DebloatReport.ps1                                   # builds the CSV
# open it in Excel; delete rows you want to keep, or set Decision to KEEP
.\Invoke-Debloat.ps1 -ReportPath .\reports\debloat-candidates.csv -WhatIf
.\Invoke-Debloat.ps1 -ReportPath .\reports\debloat-candidates.csv
```

Inventories Store apps, provisioned packages and desktop programs with size, install date and — from Prefetch — when each last actually ran. The `Decision` column is pre-filled conservatively, so running it unedited gives the safe outcome rather than a stripped machine.

Two independent safety nets: anything that would break Windows, the Store, app sign-in or the security UI is filtered out of the CSV entirely, and the applier re-checks every row against its **own separate copy** of that list. That duplication is deliberate — a stale or hand-edited CSV still can't talk it into removing the Store.

A System Restore point is created first, and you have to type `YES`.

---

## Running one piece

Every step has a key, so you can exercise one concern without running the rest:

```powershell
.\Invoke-Maintenance.ps1 -Only drivers,smart -WhatIf
.\Invoke-Maintenance.ps1 -Skip updates
```

`disk smart servers backup restorepoint antivirus threats firewall logons drift drivers cleanup deepcache updates integrity componentstore optimize chkdsk storage debloat eventlog history`

Watch a run live:

```powershell
Get-Content -Wait .\logs\current.log
```

---

## Reports

Every run appends one compact record to `reports/history.jsonl` — timings, space reclaimed, findings, free space per drive, SMART wear and errors. JSON Lines, so appending is one atomic write and a run that dies mid-write damages a line rather than the archive.

Deep runs compact: individual reports beyond `keepFullReports` are deleted, history older than `rollupAfterDays` collapses into one row per month, and `history.html` is rebuilt as a trend view.

You end up with `briefing.html` (this morning), `latest.html` (last run in full), a couple of weeks of full reports, and `history.html` going back indefinitely.

The trend view is what earns its keep on aging hardware. One SMART reading tells you little; read-error counts climbing across twenty runs tells you plenty.

---

## Design notes

**`Modules/ServerControl.psm1`** knows nothing about any game. Stop and start methods, health checks and credential resolution are all config-driven. It includes a standalone Source RCON client.

**`Modules/MaintenanceCore.psm1`** is a utility library — logging, sizing, guarded deletion, findings, HTML reporting, history. No knowledge of what's being maintained.

**`Invoke-Maintenance.ps1` is deliberately one long linear script.** It's a runbook: it reads top to bottom in execution order, which is how you want to read it at 3am. Decomposing twenty steps into twenty functions would add indirection without adding reuse. What it needed instead was addressability, which is what the step keys give you.

**One trap worth knowing if you extend it.** Step bodies are scriptblocks, and PowerShell runs those in a child scope. Reading an outer variable works; assigning to one doesn't — `$x += ...` inside a step silently creates a local copy the caller never sees. Collectors that cross a step boundary are `List` objects using `.Add()`. The constraint is documented in `Invoke-MaintStep`'s help.

**The debloat protection list exists twice on purpose.** An independent second check is the point; sharing it would mean one bad edit removes the guard from both sides.

---

## `palworld/`

Palworld-specific tooling that predates the generic system and still works alongside it:

- `Restart-PalServer.ps1` — scheduled restart via the REST API
- `Palworld-Watchdog.ps1` — restarts on a memory threshold rather than a clock, with crash recovery
- `Palworld-Maintenance.ps1` — prunes the `backup/` folder the game fills and never cleans
- `Palworld-Diagnose.ps1` — read-only health and config report
- `Install-WatchdogTask.ps1` — registers the watchdog, mirroring an existing task's account and schedule

See [docs/palworld-tuning.md](docs/palworld-tuning.md).

---

## Caveats

- Windows only. It leans on CIM, Defender cmdlets, the Windows Update COM API, Task Scheduler and Storage cmdlets.
- It reboots your machine on a schedule. That is the intent, but read `reboot` in `config/maintenance.json` before arming it.
- Backups written to the same machine protect against corruption and mistakes, not against the machine dying. Point `paths.backups` somewhere else, or copy them off.
- BIOS and firmware are reported and never touched. A failed flash on an always-on box is unrecoverable without a spare board.

---

## License

MIT — see [LICENSE](LICENSE).
