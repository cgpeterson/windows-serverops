# Automated Maintenance

Unattended Windows maintenance for a machine that is expected to stay healthy for years
rather than to feel fast this week.

It runs nightly as SYSTEM, checks the hardware, cleans up, patches, backs up, and writes a
briefing you read in the morning. Anything else running on the box — a game server, for
instance — attaches through a small plugin contract and is a footnote here, not the
subject.

The repository **is** the install. There is no deploy step and no second copy.

```powershell
.\Maintenance.ps1 -Run                 # a maintenance run (Auto picks daily or deep)
.\Maintenance.ps1 -Run -WhatIf         # full dry run, changes nothing
.\Maintenance.ps1 -Briefing            # render the briefing from the last run
.\Maintenance.ps1 -Verify              # is this install intact?
.\Maintenance.ps1                      # no arguments: usage, and every step it knows
```

Install, or repair an install, from an elevated session:

```powershell
.\install\Install.ps1
```

---

## What it is actually for

Everything here answers one of three questions.

**Is anything failing right now?** Drive health, SMART, temperatures, hardware error
events, filesystem integrity, failed logons, configuration drift.

**Is anything degrading slowly?** This is the harder question and the reason the history
file exists. A drive at 52 °C is meaningless; a drive 6 °C warmer than it was a month ago
at the same workload is dust, a failing fan, or thermal compound at the end of its life.
The tool trends temperature, fan RPM, write endurance, corrected hardware errors, run
duration and free space against *this machine's own past*, and speaks up only when the
trend says something.

**Would tonight's unattended changes be safe?** A restore point before anything installs,
a backup before anything is stopped, driver installs off by default, firmware never
touched, and a debloat list written for review but never applied on its own.

---

## This machine

Measured, not assumed — the tool records this and the briefing shows it.

| | |
|---|---|
| CPU | Intel Core i7-8700, 6C/12T |
| Memory | 64 GB — 4 × 16 GB at 2667 MT/s, both channels populated |
| Storage | WD_BLACK SN7100 2 TB NVMe (single drive) |
| GPU | NVIDIA GeForce GTX 1080 |
| OS | Windows 11 Home, build 26200 |

There is no performance left on the table here, and the two goals pull against each other:
holding a high-performance power plan around the clock keeps clock and voltage up while
the machine idles, which is heat and wear bought for nothing. So the work is not tuning
harder. It is proving nothing has silently moved, and catching what kills hardware slowly.

**Write endurance is the number that matters most.** On a consumer NVMe doing continuous
work it is the likely limiting factor on lifespan. The tool trends the wear indicator and
projects an exhaustion date — and deliberately refuses to guess until the figure has
actually moved, which on a healthy drive takes months. "Not yet" for a year is the correct
answer; a date extrapolated from two identical readings is not.

---

## Layout

```
Maintenance.ps1              one front door
src\
  Modules\                   Paths, Config, Logging, Findings, Report, History,
                             Telemetry, Plugins, Steps, Panels, Debloat, Runner, ...
  Steps\                     one file per step, executed in filename order
  Panels\                    one file per briefing panel
  Debloat\                   candidate generator, and the separate applier
  Tools\                     Copy-BackupToUsb, Toggle-PerformanceMode
  New-Briefing.ps1           renderer: walks panels, knows nothing about their contents
  Test-Install.ps1           backs -Verify
config\maintenance.json      tracked defaults
install\Install.ps1          tasks, protocol handler, shortcut
profile\                     gitignored, and the portable bit
logs\  reports\  backups\    gitignored runtime output
```

**Adding a check means adding a file.** A step returns `@{ Key; Title; Order; DeepOnly;
Action }` and the runner discovers, orders, filters and executes it. A panel returns
tiles, cards, a table and chart series, and the renderer walks whatever it is handed. No
step key, metric name, sensor name or drive letter appears in the runner or the renderer.

`-Only` and `-Skip` keys are generated from the steps themselves. The hand-maintained list
that used to live in this file had already drifted and omitted four of them.

---

## Surviving a drive swap or a reinstall

The goal: changing a disk or reinstalling Windows costs a clone plus one restore, not an
afternoon of rediscovery.

**`Paths.psm1` is the only module allowed to produce a path.** A grep for a drive letter
anywhere else returns nothing. The tree runs from wherever it is put — this repository was
renamed and moved mid-development and needed no edit to keep working.

**Volumes are identified by `UniqueId`, never by letter.** A letter is assigned in mount
order and is not identity; re-image a machine and a letter-keyed trend silently starts
comparing two different volumes.

**History knows when the hardware changed.** Every record carries a machine fingerprint
built from disk and motherboard serials. When it changes, trends stop at the boundary
instead of averaging across it. This repository's own history contains exactly that
discontinuity — three volumes on 2026-07-27, one NVMe on every run since — and it is now
drawn as a boundary rather than as a cliff.

**`profile\` is the whole setup.** Local overrides, plugin registrations, run state and the
drift baseline. It is gitignored and backs itself up nightly by default. Restore it onto a
fresh clone and the machine is configured.

**Checks are drift-tolerant.** A configured path that no longer exists is retired with an
Info finding, not an error. The debloat list regenerates when stale rather than on a
fortnightly cadence. `-Verify` reports what is wrong and what would fix it.

---

## The plugin contract

Maintenance has no knowledge of game servers. Anything that wants to participate drops a
manifest into `profile\plugins\`:

```json
{
  "name": "Game Servers",
  "enabled": true,
  "root": "C:\\PalServerTools",
  "hooks": {
    "beforeMaintenance": "bin\\hooks\\Stop-Servers.ps1",
    "afterMaintenance":  "bin\\hooks\\Start-Servers.ps1",
    "blocksReboot":      "bin\\hooks\\Test-RebootSafe.ps1",
    "protectedPaths":    "bin\\hooks\\Get-ProtectedPaths.ps1",
    "cleanupPaths":      "bin\\hooks\\Get-CleanupPaths.ps1",
    "backupSets":        "bin\\hooks\\Get-BackupSets.ps1",
    "briefingPanel":     "bin\\hooks\\Get-BriefingPanel.ps1"
  }
}
```

| Hook | Returns |
|---|---|
| `beforeMaintenance` / `afterMaintenance` | `{ ok, message }` |
| `blocksReboot` | `{ blocked, reason }` |
| `protectedPaths` | paths debloat must never propose removing |
| `cleanupPaths` | `[{ path, olderThanDays }]` |
| `backupSets` | `[{ name, paths }]` |
| `briefingPanel` | tiles, cards and rows for the briefing |

Rules, kept deliberately small:

- Hook paths are **relative to `root`**. No absolute paths in a manifest, ever.
- Each hook is a plain `.ps1` that writes JSON to stdout. Nothing to import.
- Every hook is optional. A manifest declaring only `protectedPaths` is valid.
- A hook that throws, times out or exits non-zero becomes a Warning finding and the run
  **continues**. A broken plugin must never be able to stop PC maintenance.
- `Plugins.psm1` is the only file that knows plugins exist.

Each hook runs in its own process with a timeout. That isolation is what makes the promise
above real: a hook that hangs is killed, and one that corrupts its own session cannot
corrupt the run.

One caution learned the hard way: a hook's stdout carries its JSON result, so a hook that
logs to the console corrupts its own reply. The parser now falls back to the last line
that parses, but hooks should still stay quiet.

---

## Deliberate duplication — do not "clean" these

**The debloat protected list is duplicated** across the report generator and the applier.
It is an independent second check: a stale, hand-edited or swapped CSV still cannot talk
the applier into removing the Store. Merging them means one bad edit disarms both sides.

**`ServerControl.psm1` keeps its own `Get-ConfigValue`.** The canonical one lives in
`Config.psm1`. The plugin keeps a private copy so it stays runnable standalone — the
watchdog runs at boot whether or not this suite is installed. A plugin that cannot run
without its host is not a plugin.

---

## Notes worth keeping

**LibreHardwareMonitor is the gap in the telemetry story.** Without it, CPU package
temperature is fuzzy or missing and fan RPM is unavailable entirely — which removes one of
the two best early-warning signals, since falling RPM at an unchanged temperature is a
bearing wearing out and it *leads* the temperature creep it eventually causes. Everything
degrades gracefully without it.

**The NVMe uses the Microsoft inbox `stornvme` driver** rather than the vendor's. That is
usually the right choice and is not a problem; it is noted only because the driver step
now reports it.

**Drivers can be held back from nightly installs** with `drivers.hold`, even when
`installFromWindowsUpdate` is on. A GPU driver is the usual case: it is the one most
likely to break something that was working (a CUDA stack, a card whose support ends in a
newer branch), and the vendor's own tool often updates it anyway. Each rule is
`{ match, class, reason }`; a held update is still listed in the report, with the reason,
so a hold is never invisible. The tracked default is empty; this machine holds NVIDIA in
its local override.

**A drive's `TemperatureMax` is its rated ceiling, not a high-water mark.** This one
reports 90 °C while sitting at 31 °C, which is why the report labels it "rated max".

**Elevation changes what is visible.** SMART counters, the Security event log and restore
points all need it. The scheduled task runs as SYSTEM and has it; a hand-run session
usually does not, and the run says so rather than reporting an unreadable counter as a
clean bill of health.
