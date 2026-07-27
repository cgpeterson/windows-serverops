# Security notes

## Credentials are never stored in this repo

No script in here contains a password, token, or key, and none should ever gain one.
Server credentials are **resolved at runtime**, in this order:

1. an explicit parameter, if you pass one
2. an environment variable — `passwordEnvVar` in `servers.json`, read from the machine scope
3. the game server's own config file — `passwordFromFile` plus a `passwordPattern` regex

Option 3 is the default and usually the right one: the password already exists in
`PalWorldSettings.ini` or `server.properties`, so pointing at it means one copy rather
than two, and nothing to leak when you share a config.

`config/servers.json` is gitignored for this reason. `config/servers.example.json` is
the tracked template — copy it, then edit the copy.

## What the scripts touch

These are maintenance scripts for a machine you own. They run elevated and they are not
subtle about it. Before scheduling anything, read what it does:

- **installs Windows updates and drivers unattended** — a System Restore checkpoint is
  taken first, and the run aborts the checkpoint (loudly) if the system drive is too
  full for one to be reliable
- **reboots the machine** on a schedule, after gracefully stopping any configured servers
- **deletes files** — temp directories, caches, old logs, superseded backups. Everything
  destructive honours `-WhatIf`
- **uninstalls programs**, but only ones you have explicitly listed in an edited CSV, and
  never anything on the protected list
- **reads the Security event log** for failed logon analysis
- **records a baseline** of local administrators, startup entries, Defender exclusions and
  listening ports, and reports anything that changes between runs

## Things worth knowing before you run it

- Everything is dry-runnable. Start with `.\Invoke-Maintenance.ps1 -WhatIf`.
- The debloat applier requires you to type `YES`, and creates a restore point first.
- `config/state.json` holds the drift baseline, which describes your machine's accounts
  and open ports. It is gitignored. Keep it that way.
- Debloat CSVs enumerate every program installed. Also gitignored.
- The scheduled tasks run as SYSTEM because the work requires it. The briefing task
  deliberately does not — it runs as the logged-on user, so a browser window is visible.

## Reporting a problem

Open an issue. If it is something you would rather not post publicly, say so in the issue
without the details and we can work out where to take it.
