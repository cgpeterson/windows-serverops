# ServerOps

Scheduled maintenance for an always-on Windows box. Nothing in it is specific to any game — Palworld, Minecraft, Conan and anything else are config entries in `config/servers.json`.

Built for **HAL9000**: i7-8700 (6C/12T), 64 GB RAM, GTX 1080, Windows 11 Home build 26200.

---

## Install

The folder is self-locating: logs, reports and backups are created beside the scripts, so you can put it anywhere and move it later without editing anything.

```powershell
# Elevated PowerShell, from the ServerOps folder
.\Install-MaintenanceTasks.ps1 -WhatIf     # preview
.\Install-MaintenanceTasks.ps1             # register
```

That registers three tasks:

| Task | Trigger | Runs as | Does |
|---|---|---|---|
| ServerOps Nightly Maintenance | daily 02:00 | SYSTEM | everything below; escalates to deep on its own |
| ServerOps Start Servers | at startup +90s | SYSTEM | updates servers via steamcmd, brings them back, then builds the morning briefing |
| ServerOps Morning Briefing | your logon +30s | you | opens the briefing in your browser |

The briefing task runs as **you**, not SYSTEM, deliberately — a browser launched by SYSTEM opens on an invisible desktop, which looks exactly like nothing happening.

The tasks are registered with `WakeToRun`: if the box has drifted into sleep at 02:00, the maintenance task wakes it rather than silently waiting for someone to sit down at it. (Wake timers must be allowed in Power Options for this to work — `-Verify` below checks.)

Before arming it, do a dry run — it changes nothing and produces a real report:

```powershell
.\Invoke-Maintenance.ps1 -WhatIf
```

### When a night goes silent

Two tools, in this order:

```powershell
.\Install-MaintenanceTasks.ps1 -Verify
```

asks Task Scheduler itself what happened: each task's state, when it last fired, what the last run returned (decoded — `267011` means *never fired*, `0x800710E0` means *refused because conditions weren't met*, usually sleep), when the next fire is due, and whether any wake timer is armed.

Then `logs\task-launches.log`: the maintenance script appends one line there before *anything else* — before module imports, before config parsing, before the real log file exists. So the two failure modes tell themselves apart: a task-launches line with no maintenance log means the script died at startup; no line at all means the task never fired, and `-Verify` says why.

---

## Read this first: the drives

DxDiag shows three consumer drives doing a 24/7 job none of them was sold for.

| Drive | Model | Notes |
|---|---|---|
| C: | WD Green 240GB SATA SSD | WD's entry tier, DRAM-less, 3-year warranty, marketed for "everyday computing". No published TBW. 228 GB total, 77% full. |
| D: | Seagate Barracuda ST2000DM006 | 7200rpm desktop drive, **reports 3814 GB total — two 2TB drives in one spanned volume**. |
| E: | same family | 0.4 GB remnant partition. |

Two things follow.

**Palworld's lag was never the memory leak.** It sat at 1.79 GB on a machine with 64 GB of RAM. It lives on spinning rust, and save-write stalls on a 7200rpm disk feel exactly like what you described. The NVMe will do more than every tuning knob combined.

**If D: is spanned or striped across both Barracudas, losing either drive loses the whole 3.8 TB volume — not half of it.** Both are already reporting unhealthy. Worth confirming before the NVMe arrives:

```powershell
Get-VirtualDisk | Select-Object FriendlyName, ResiliencySettingName, Size
Get-Volume D | Get-Partition | Get-Disk | Select-Object Number, FriendlyName, HealthStatus
```

If that shows a Simple/Spanned/Striped virtual disk, get anything you care about off it **now**, not during the swap. The first deep run also does a read-only `chkdsk` scan and reads SMART on every disk, and flags anything non-healthy as Critical in the report.

### After the NVMe swap

1. Copy the whole ServerOps folder to the new drive. It doesn't care where it lives.
2. Update the paths in `config/servers.json` — that's the only file with drive letters in it.
3. Re-run `.\Install-MaintenanceTasks.ps1` so the tasks point at the new location.
4. Consider pointing `paths.backups` in `config/maintenance.json` at something that isn't the new NVMe. One drive means one failure takes everything.

---

## What runs

### Every night at 02:00

- **Health** — free space with trend since last run, SMART on every physical disk including wear and power-on hours, pending-reboot check
- **Servers** — graceful stop: warn players, save, shut down, verify, escalate if it hangs
- **Backup** — server save data zipped; each night's replaces the last
- **Restore point** — taken before anything installs
- **Security** — signature update, quick scan, 30-day threat history, firewall profiles, BitLocker, failed-logon analysis, and drift detection on local admins / startup items / Defender exclusions / listening ports
- **Cleanup** — user and Windows temp, crash dumps, Windows Update cache, CBS logs, error reporting queue, recycle bin over 30 days, its own old logs
- **Windows Update** — installs available updates, drivers excluded by default
- **Reboot** — then servers come back via the boot task

### Every 14 days, on top of that

- Full antivirus scan
- `DISM /RestoreHealth` and `sfc /scannow`
- Component store cleanup (WinSxS)
- **TRIM on SSDs, defrag on HDDs** — it reads the media type per volume and picks the right one. Never defragments an SSD.
- Read-only `chkdsk` scan on every fixed volume
- Browser, Steam and thumbnail cache purge
- Largest-folders storage report
- Fresh debloat candidate list

The cadence is measured from the last deep run, stored in `config/state.json`. One task covers both, so they can't collide.

### Drivers, updates, and the restore point

Windows updates and driver updates both install automatically every night.

**What makes that safe rather than reckless is the ordering.** A System Restore checkpoint is taken *after* servers are stopped and backed up and *before* anything installs — so the checkpoint captures a known-good machine and everything that could break it happens downstream. If a driver goes bad, `rstrui.exe` rolls the machine back, or Device Manager rolls back that one driver. The briefing surfaces a card whenever updates went in overnight, precisely so that's the first thing you suspect if something feels off.

If free space on `C:` drops below `restorePoint.minFreeSpaceGB` the checkpoint is skipped — a restore point on a nearly-full disk either fails or evicts the older points you were relying on. That gets flagged Critical rather than passing silently, because installs then proceed with no rollback.

Every run also inventories graphics, storage, network, chipset and USB drivers with versions and ages, and flags any device Windows reports a problem with — that catches a half-installed driver long before it becomes a mystery crash.

**BIOS is reported and never touched.** A failed flash on an always-on box is unrecoverable without a spare board. The report shows your version and date so you can check the vendor page if a specific fix applies.

### Temperatures and hardware errors

Captured every night and charted in the briefing, with two independent alarms:

- **Absolute thresholds** per component kind — 80 °C is unremarkable on a GPU and alarming on a spinning disk, so they aren't the same number. NVMe gets its own higher band.
- **Creep** — the mean of the last 7 runs against the mean of the 21 before them. This is the one that matters for lifespan. Any single reading is weather; a component running 5 °C warmer than it was a month ago *at the same workload* is dust, a fan losing speed, or thermal compound giving up. Needs 14 runs before it will call anything, and says so until then.

**On Windows and temperature, honestly:** there is no universal API. Readings come from whichever of these responds — LibreHardwareMonitor via WMI (best; per-core CPU, GPU, board), `nvidia-smi` (GPU, no install needed), ACPI thermal zones (fallback, often a chipset zone rather than the CPU die), and storage counters (drives). Every reading is labelled with its source so a vague ACPI number is never mistaken for a measured CPU package temperature. Without LibreHardwareMonitor running you'll get GPU and drive temperatures but a fuzzy or missing CPU figure — that's the platform, not the tool.

**WHEA** — Windows Hardware Error Architecture. Corrected errors mean the machine recovered and nothing looked wrong, which is exactly why they're worth counting: a total that climbs run over run often precedes real failure by weeks. Fatal entries are reported as Critical.

**Memory diagnostic** — queued on the deep run only, and executed by the next boot, which the deep run was going to do anyway. `bcdedit /bootsequence` is consumed by that single boot and clears itself, so a queued test can never become a boot loop. On 64 GB expect it to add roughly 15–30 minutes with servers down. The result lands in the event log and appears in the next morning's briefing.

### Moving backups to a thumb drive

The briefing shows a card whenever a fortnightly snapshot is sitting on the machine. Plug in a drive, click the button, and `Copy-BackupToUsb.ps1` copies each archive to `<drive>\backups\`, **verifies it by SHA-256, and only then deletes the local copy**. Verify-then-delete is the point — a move that trusts the copy is how you end up with a corrupt archive on a thumb drive and nothing at home. `-KeepLocal` copies instead.

The button works through a `serverops-backup:` URL protocol registered by the installer. It deliberately passes no URL content to the command line, so the handler can only ever run that one script with fixed arguments — there is no argument to inject into.

### Power mode toggle

`Toggle-PerformanceMode.ps1`, with a desktop shortcut. Double-click for High performance, double-click again for Balanced, with a toast telling you where you landed. It self-elevates.

Worth knowing why you'd flip back: High performance holds clock and voltage up around the clock, which on an always-on box is heat and wear for no benefit while it idles. Balanced is the better resting state.

### Report retention

Every run appends one compact record to `reports/history.jsonl` — timings, space reclaimed, finding counts, critical finding titles, free space per drive, SMART wear and error counts, updates installed. JSON Lines specifically: appending is one atomic write with no parse of the existing file, so a run that dies mid-write damages one line instead of the whole history.

Deep runs then compact:

- individual HTML reports beyond `keepFullReports` (default 14) are deleted — their summary already lives in the history
- history entries older than `rollupAfterDays` (default 365) collapse into one row per month, summing runs, space reclaimed and findings
- `reports/history.html` is rebuilt as a trend view

So you end up with three things: `latest.html` (newest run, complete), the last two weeks of full reports, and `history.html` going back indefinitely at roughly one line per run and one line per old month.

The trend view is the part that earns its keep on aging hardware. A single SMART reading tells you little; read error counts climbing across twenty runs tells you a lot. Same for free space — a drive that only ever goes down means cleanup is losing to growth.

Set `keepFullReports: 1` if you only ever want the newest full report.

### The morning briefing

`reports/briefing.html`, rebuilt after servers come back post-reboot and opened in your browser 30 seconds after you log in. It's generated *after* the restart on purpose — it describes the machine as it is this morning, not as it was before the reboot.

It leads with one number: how many things need you. If that's **All clear**, everything below is confirmation and you can close it.

- **Tiles** — uptime, servers up with player counts, last run summary, Defender state, free space per drive
- **Action cards** — one per thing needing attention, worst first. Each is clickable through to the relevant report, and where there's a command that fixes it, a one-click copy button
- **Free space trend** — one small chart per drive, each on its own scale, with a linked crosshair
- **Drive health** — SMART status, temperature, wear
- **Detail** — links through to the full run report, the trend view, the debloat CSV, and the live trace log

Cards only appear when they apply: a server that didn't come back, a drive gone unhealthy, disk filling up, stale backups, updates installed overnight, a debloat list waiting for review, maintenance that hasn't run in over 30 hours.

Behind it: `reports/latest.html` is the full run detail, `reports/history.html` the long-run trends.

### Watching a run live

Every run mirrors its log line-by-line to a single always-current file, so you never have to work out tonight's archive filename first:

```powershell
Get-Content -Wait C:\path\to\ServerOps\logs\current.log
```

It's mirrored, not moved — the timestamped archive still holds everything written up to the point a run died, and the live file still shows where it stopped. Set `logging.trace: true` for per-operation detail when diagnosing something.

### Backups

Each night's backup replaces the previous one, as asked.

One addition worth knowing about: the fortnightly deep run also leaves a `snapshot_` archive that the daily rotation never touches, and keeps two. The reason is that a daily-only rotation has a specific failure mode — if a save goes quietly corrupt, tonight's backup faithfully captures the damage and overwrites the last good copy before you notice. The snapshots are what you'd actually restore from. Two of them costs a few hundred MB. If you'd rather not, set `backups.keepDeepSnapshots: 0`.

### Running one piece

Every step has a key, so you can exercise one concern on a live box without running everything:

```powershell
.\Invoke-Maintenance.ps1 -Only drivers,smart -WhatIf
.\Invoke-Maintenance.ps1 -Skip updates          # everything except Windows Update
```

Keys: `disk smart servers backup antivirus threats firewall logons drift drivers cleanup deepcache updates integrity componentstore optimize chkdsk storage debloat eventlog history`

---

## Debloat

Two scripts and a spreadsheet in between.

```powershell
.\New-DebloatReport.ps1                                        # generates the CSV
# ... open it in Excel, edit ...
.\Invoke-Debloat.ps1 -ReportPath .\reports\debloat-candidates.csv -WhatIf
.\Invoke-Debloat.ps1 -ReportPath .\reports\debloat-candidates.csv
```

The deep run regenerates the CSV automatically, so there's always a current one. Which policy it uses comes from `debloat.policy` in `config\maintenance.json`.

**Editing it.** Both styles work:

- delete the row for anything you want to keep, or
- set its `Decision` cell to `KEEP`

Everything still in the file gets uninstalled.

### Two policies

`-Policy Balanced` (the default) is deliberately lopsided toward keeping: `REMOVE` only where removal is well understood, `KEEP` for everything else — including anything with no launch record, because absence of evidence isn't evidence of disuse. Run the apply script without editing and you get the conservative outcome rather than a stripped machine.

`-Policy Aggressive` inverts that default. Every row is a removal candidate unless it clears one of five bars:

| Survives aggressive | Why |
|---|---|
| Launched inside `-UnusedAfterDays` | It's in use |
| Software-engineering toolchain | Rebuilding a dev environment costs hours, not minutes |
| Games inside the play window | Same window, judged from Steam's own `LastPlayed` |
| Hardware control panels | The software half of a device you own — removing it costs features, not disk |
| `$AggressiveKeepNames` | Named keeps (Calculator, Notepad) |

Store apps carry no launch record at all, so under `Aggressive` they're removed rather than kept. Two escape hatches for the edges: `-AlwaysKeep` and `-AlwaysRemove`, both regex against the display name.

Anything whose removal you'll actually feel — Snipping Tool, Photos, Paint, the Xbox app, Media Player — is force-removed under `Aggressive` **but** lands in a category of its own, `Aggressive - check consequence`, sorted to the very top of the CSV with a plain-English note about what stops working. The point isn't to talk you out of it; it's that a surprise a week later is worse than a sentence today.

Dev-tool patterns are never applied to games. `Rust`, `Unity` and `Go` are all languages *and* Steam titles, and an unplayed game must not be rescued by a pattern meant for a compiler.

Sorting puts the rows needing a human decision at the top and the ones needing none at the bottom — biggest first within each group.

**Useful columns:** `SizeMB`, `InstallDate`, `LastUsed` and `DaysSinceUsed`. Last-used comes from Windows Prefetch, so it's real launch data rather than a guess. Blank means it never appeared in Prefetch — either genuinely unused, or it's a background component that never runs as a foreground app. Don't read blank as "safe to remove".

**Two independent safety nets.** Anything that breaks Windows, the Store, app sign-in or the security UI is filtered out of the CSV entirely and listed in `debloat-candidates.protected.txt` so the exclusions are auditable. The apply script then re-checks every row against its **own separate copy** of that list — so a stale, hand-edited or swapped CSV still can't talk it into removing the Store. That duplication is intentional; don't refactor it into one shared list.

Before removing anything it creates a System Restore point and asks for confirmation. Results land in `debloat-candidates.results.csv`.

Under `Balanced`, Xbox components, Media Player, Snipping Tool and similar are marked **KEEP / review** rather than auto-flagged — this is a gaming box, some games use the Game Bar overlay, and Print Screen depends on the Snipping Tool. Under `Aggressive` they're removed, with the consequence spelled out in the row.

**The server veto** runs last, after every other rule, so nothing a configured game server depends on can be marked `REMOVE` by a heuristic — a dedicated server is never "played", so usage data reads it as abandoned. Scope matters here: only servers with `enabled: true` veto by *name*. A disabled example block vetoes by path, and only where that path exists on disk. Otherwise a disabled `Conan Exiles` example in `servers.json` protects a real, unplayed Conan install it has nothing to do with.

Desktop programs without a silent uninstaller are skipped in unattended runs and reported. Use `-Interactive` to have those pop their windows.

---

## Adding a server

Copy a block in `config/servers.json`, set `enabled: true`. Palworld is configured and live; Minecraft and Conan are worked examples sitting there disabled.

Supported stop methods: `restApi` (Palworld), `rcon` (Minecraft, Conan, Valheim, ARK — anything speaking Source RCON), `script`, `process`. Health checks: `httpGet`, `tcpPort`, `process`.

Passwords never need duplicating — point `passwordFromFile` at the game's own config with a regex, or use `passwordEnvVar`.

Servers are launched through `Win32_Process.Create`, not `Start-Process`. A process started with `Start-Process` from a scheduled task becomes a child of that task, and Windows tears the tree down when the task ends — which looks exactly like "the server never came up".

### Updates on reboot

An `update` block in a server's definition makes the boot path check for a new build **before** starting it — boot is the one moment the files are guaranteed not in use:

```json
"update": {
  "method": "steamcmd",
  "appId": "2394010",
  "installDir": "D:\\Steam\\steamapps\\common\\PalServer",
  "timeoutMinutes": 45
}
```

steamcmd is found automatically or installed once into `tools\steamcmd` (~5 MB from Valve's canonical URL). The first run against an install steamcmd hasn't managed before adds `validate` automatically — it checksums existing files and fetches only differences, so adopting a Steam-client install doesn't mean redownloading it. Full transcript lands in `tools\steamcmd-<name>.log`.

The failure posture is deliberate: an update that fails, times out, or can't even find steamcmd never blocks the start. A slightly stale server that is up beats a current one that is not. Crash-recovery restarts (the watchdog's path) also skip updates — when players are waiting, getting the server back wins. `method: "script"` runs your own updater instead (exit 0 = success); Minecraft's example shows the shape. `.\Start-Servers.ps1 -SkipUpdates` for a fast manual bring-up.

---

## How this fits with what you already have

`Restart-PalServer.ps1` and the Palworld watchdog are untouched and keep running.

- **01:30 Palworld restart vs 02:00 maintenance.** 30 minutes apart, fine. If you ever move either, keep the gap.
- **The maintenance lock.** While ServerOps has the servers stopped, it holds `logs\maintenance.lock`. Any external watchdog must check that before treating a missing server process as a crash — otherwise it restarts the server mid-backup and leaves it running into the reboot. `Palworld-Watchdog.ps1` honours it. A lock older than 90 minutes is treated as stale and ignored, so a maintenance run that dies without releasing it cannot permanently disable crash recovery.
- **Boot start.** The watchdog's crash recovery may start Palworld before `ServerOps Start Servers` gets there. Both check whether it's already running and skip if so, so either order is safe. The 90-second delay on the boot task makes the watchdog win deterministically.
- **The watchdog's memory thresholds are still wrong for this box** — 10/14 GB on a server that idles at 1.79 GB means it will effectively never fire on memory. Its crash recovery is still doing useful work. Reset the thresholds once `watchdog.log` has a few days of real curve in it.

---

## Design notes

Where the abstraction boundaries are, and why they're there rather than somewhere else.

**`ServerControl.psm1` is fully abstract, and that earned its keep.** It knows nothing about any game. Stop methods, start methods, health checks and credential lookup are all config-driven, which is why adding Conan is a JSON edit. The Source RCON client in it is standalone and works against Minecraft, Valheim, ARK or anything else speaking the protocol.

**`MaintenanceCore.psm1` is a utility library, not a framework.** Logging, sizing, guarded deletion, findings, HTML reporting, history. No knowledge of what's being maintained. Usable from any other script you write.

**`Invoke-Maintenance.ps1` is deliberately a long linear script, and I'd argue against "fixing" that.** It's a runbook: it reads top to bottom in execution order, which is exactly how you want to read it at 3am when something went wrong. Decomposing twenty steps into twenty functions in a module would add indirection without adding reuse — nothing else will ever call `Invoke-DiskSpaceStep`. What it *did* need was addressability, which is what the `-Only` / `-Skip` keys provide. That's the real win over decomposition: you can run one step without hunting for the function that implements it.

**One genuine trap, now documented in the code.** Each step body is a scriptblock, and PowerShell runs those in a child scope. Reading an outer variable works; assigning to one doesn't — `$x += ...` inside a step silently creates a local copy and the caller never sees it. That bit me: `$stopped` was populated inside the server-stop step and consumed outside it, so on any run that didn't reboot, servers would have been stopped and never restarted. Collectors that cross a step boundary are now `List` objects using `.Add()`, which mutates in place. The constraint is called out in `Invoke-MaintStep`'s help so the next edit doesn't reintroduce it.

**Where I chose duplication over sharing.** The debloat protection list exists twice, in the reporter and in the applier. That's not an oversight — an independent second check is the entire point. Sharing it would mean one bad edit removes the guard from both sides.

**Config over parameters.** Everything tunable lives in `maintenance.json` and `servers.json`. The scripts take parameters only for things that vary per invocation, not per installation. After the NVMe swap you'll edit `servers.json` and nothing else.

---

## Notes

**Backups on the same machine aren't backups.** They protect against corruption, a bad update, and mistakes. They do not protect against the machine dying, and right now every drive in it is suspect. Copy the `backups` folder somewhere else periodically.

**The nightly reboot is skipped** if players are online, or if the machine has been up less than 6 hours. Both are configurable under `reboot` in `maintenance.json`; `force: true` overrides the player check.

**Every step is isolated.** A step that fails gets logged, flagged in the report, and the run continues. Maintenance that aborts halfway leaves the machine worse off than maintenance that skips one thing and tells you about it.

**Everything destructive supports `-WhatIf`**, and the debloat apply script additionally requires typing `YES`.

---

## Files

```
Invoke-Maintenance.ps1        nightly job, self-escalates to deep
Start-Servers.ps1             boot-time server restore
New-DebloatReport.ps1         builds the CSV
Invoke-Debloat.ps1            consumes the edited CSV
Install-MaintenanceTasks.ps1  registers both scheduled tasks
Modules/MaintenanceCore.psm1  logging, sizing, guarded deletion, HTML reports
Modules/ServerControl.psm1    generic start/stop/health, Source RCON client
config/maintenance.json       thresholds, retention, toggles
config/servers.json           server definitions
config/state.json             deep-run cadence + drift baseline (auto-created)
logs/  reports/  backups/     auto-created
```
