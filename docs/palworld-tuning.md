# Palworld Server: Storage + Performance

For **MyServer**, running at `C:\SteamLibrary\steamapps\common\PalServer` on gamebox.

Everything here lives in `C:\ServerOps\palworld` alongside the existing `Restart-PalServer.ps1`, which stays exactly as it is.

---

## Start here

Read-only, changes nothing:

```powershell
cd C:\ServerOps\palworld
powershell -ExecutionPolicy Bypass -File .\Palworld-Diagnose.ps1
```

Report lands on the Desktop as `palworld-diagnostic-report.txt`. Send it back and the thresholds below can be set from real numbers instead of estimates. Add `-SkipDriveScan` if the largest-folders pass is taking too long.

---

## What's going on

**The RAM creep is an engine leak, not a config problem.** Palworld's Unreal build doesn't release memory it allocates for Pals, dropped items, base worker pathfinding, and AI nodes. Typical curve: fine for 4 hours, chest and inventory interactions start hitching around 6, players rubber-band around 8. Config changes flatten the slope; nothing eliminates it.

**The whole-PC slowdown follows from that.** Once the server process is big enough, Windows starts paging, and paging is what makes everything else feel like mud.

**The storage problem is separate and invisible.** Palworld writes a snapshot into `Pal\Saved\SaveGames\0\<worldid>\backup\` on *every* world save and never deletes any of them. Given the current schedule of four restarts a day plus autosaves, and a world that's been running a while, this is very likely the largest reclaimable thing on the box. Nobody finds it by accident.

---

## The gap in the current setup

`Restart-PalServer.ps1` fires at **01:30, 07:00, 12:00, 20:00**. Intervals between them:

| From | To | Gap |
|---|---|---|
| 01:30 | 07:00 | 5h 30m |
| 07:00 | 12:00 | 5h |
| 12:00 | 20:00 | **8h** |
| 20:00 | 01:30 | 5h 30m |

Three of those are comfortably inside the safe window. The noon-to-evening gap is not — 8 hours is right where degradation gets noticeable, and it covers prime evening play. That's most likely when it feels bogged down.

Two ways to close it, and they compose:

1. `Palworld-Watchdog.ps1` restarts on **memory** when the server is empty, which mostly means the afternoon lull gets used for a free restart nobody notices.
2. Optionally add a fifth scheduled restart around **16:00**. Simple, and it doesn't need the watchdog at all.

---

## Fixes, ordered by impact

### 1. Prune the backup folder

```powershell
.\Palworld-Maintenance.ps1                # dry run, reports what it would delete
.\Palworld-Maintenance.ps1 -Apply         # commit
```

Dry-run by default. It prunes Palworld's unbounded `backup\` folder (keeps 30 snapshots per world), zips current saves to `Documents\PalworldBackups` with rotation (keeps 14), and sweeps logs and crash dumps older than 7 days. Tune with `-KeepAutoBackups`, `-KeepArchives`, `-LogRetentionDays`.

The zip goes to C: on purpose — saves live on D:, so a backup on a separate physical drive is worth the copy.

Best run while the server is down, so the zip can't catch a half-written `Level.sav`. Either run it by hand after a restart completes, or schedule it for **07:10 daily** — a few minutes after the morning restart, when the server has just come up and nothing is mid-save. Use `-SkipArchive` if you only want the pruning half.

### 2. Add the watchdog

```powershell
.\Palworld-Watchdog.ps1 -RunOnce -WhatIf     # one check, decides nothing
```

That prints current memory, uptime, player count, and minutes to the next scheduled restart, and tells you whether it would act. Run it a few times across a day before arming it.

It **does not** stop or start anything itself — it calls `Restart-PalServer.ps1` and lets that do the announce, save, graceful shutdown, and detached relaunch. One code path, not two. It also reads the admin password out of `PalWorldSettings.ini`, so there's no second copy of the credential.

Guards, so it can't fight the existing schedule:

- Won't act on a server up less than 45 minutes (`-MinUptimeMinutes`)
- Won't act twice within 90 minutes (`-CooldownMinutes`)
- Won't act if a scheduled restart is due within 25 minutes (`-DeferWithinMinutes`)
- Restarts at 10 GB only when the server is empty; at 14 GB regardless (`-SoftMemoryGB`, `-HardMemoryGB`)

Set the thresholds from the diagnostic report: soft at roughly 50–60% of total RAM, hard at about 75%. The report shows what the server actually peaks at before a restart.

**Crash recovery is on by default.** If the process is gone between scheduled restarts, the watchdog brings it back — right now a crash at 12:30 leaves the server down until 20:00. A crash-loop guard (`-CrashCooldownMinutes`, default 10) stops a genuinely broken install from being relaunched every poll forever; it backs off and leaves the reason in the log instead. Disable the whole behaviour with `-NoAutoStart`.

### Arming it

```powershell
# Elevated PowerShell
.\Install-WatchdogTask.ps1 -WhatIf      # show what it would register
.\Install-WatchdogTask.ps1 -StartNow    # register and start without rebooting
```

The installer finds your existing restart task, and copies two things off it:

- **The account and logon type**, so the watchdog launches the server in the same security context your scheduled restarts already use. A mismatch here is the classic "works by hand, fails from the task" cause.
- **The trigger times**, passed through as `-ScheduledTimes`, so the deferral guard can't drift out of sync if you change the schedule later. Re-run the installer after any schedule change and it re-syncs.

Removing it later:

```powershell
Unregister-ScheduledTask -TaskName 'Palworld Watchdog' -Confirm:$false
```

It logs to `C:\ServerOps\palworld\watchdog.log` in the same format as `restart.log`.

### 3. Defender exclusion

Real-time scanning inspects every save write, which shows up as a hitch on each autosave.

```powershell
# As Administrator
Add-MpPreference -ExclusionPath "C:\SteamLibrary\steamapps\common\PalServer"
```

Server folder only, not the whole drive.

### 4. Windows-level

- **Power plan → High performance.** On a box that's idle between sessions, Balanced downclocks the CPU exactly when a save or raid spikes.
  ```powershell
  powercfg /setactive SCHEME_MIN
  ```
- **Page file: fixed size, and not on D:** if C: is a separate physical drive. Paging competing with save writes on the same spindle or NVMe queue is a real compounding effect.
- **Trim startup programs.** Anything auto-starting competes for the RAM the leak is about to eat. The diagnostic report lists them.
- **Disable Xbox Game Bar / Game DVR** if it's on — pure waste on a server box.
- **Check whether the PalServer install is on an SSD.** If the report shows `MediaType: HDD` for D:, moving it outranks everything in section 5.

### 5. Config tuning

`Pal\Saved\Config\WindowsServer\PalWorldSettings.ini`, inside the `OptionSettings=(...)` block:

| Setting | Value | What it costs you |
|---|---|---|
| `DropItemMaxNum` | `800` | Fewer simultaneous dropped items on the ground |
| `DropItemAliveMaxHours` | `0.5` | Dropped items vanish in 30 min instead of 60 |
| `BaseCampWorkerMaxNum` | `10` | Fewer Pals per base — biggest CPU saver on base-heavy worlds |
| `PalSpawnNumRate` | `0.8` | Slightly thinner wild Pal population |
| `bEnableInvaderEnemy` | `False` | No raid events — these spawn large waves and memory stays elevated after |

Change one at a time. `BaseCampWorkerMaxNum` and `bEnableInvaderEnemy` are the ones players will notice and complain about; the other three rarely get a comment. Back up the file first.

*(Skipping the Engine.ini garbage-collection block as discussed — the evidence for it is anecdotal anyway.)*

---

## Worth flagging

`Restart-PalServer.ps1` has the admin password as a plaintext default on line 16, and that's the same credential the REST API and in-game admin commands use. Fine for a LAN box, worth moving to an environment variable or a scheduled-task argument if the machine is ever shared or the folder ends up in a repo. The watchdog deliberately reads from `PalWorldSettings.ini` instead of hardcoding a second copy.

---

## Reference

| Script | Safe to run blind? | Does |
|---|---|---|
| `Palworld-Diagnose.ps1` | Yes, read-only | Hardware, disks, largest folders, save/backup sizes, process memory, Windows settings, recent crash events |
| `Palworld-Maintenance.ps1` | Yes, dry run by default | Archive saves, rotate archives, prune the backup folder, sweep logs |
| `Palworld-Watchdog.ps1` | Yes with `-RunOnce -WhatIf` | Memory-triggered restarts and crash recovery, delegated to `Restart-PalServer.ps1` |
| `Install-WatchdogTask.ps1` | Yes with `-WhatIf` | Registers the watchdog as a startup task, mirroring the existing task's account and times |
| `Restart-PalServer.ps1` | Existing, unchanged | Scheduled restarts at 01:30 / 07:00 / 12:00 / 20:00 |

Override auto-detection anywhere with `-ServerRoot "C:\SteamLibrary\steamapps\common\PalServer"`.
