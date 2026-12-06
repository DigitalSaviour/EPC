# EPC - Endpoint Cleaner

> [!CAUTION]
> **DISCLAIMER - USE AT YOUR OWN RISK**
>
> This software deletes files, removes registry entries, changes system configuration (hibernation, Windows component store,
> Windows Update and Delivery Optimization caches) and can modify the EFI System Partition. These actions are **permanent**
> and some cannot be undone (for example, `ComponentStoreResetBase` and `PreviousWindows`).
>
> This software is provided **"AS IS", without warranty of any kind**, express or implied, including but not limited to the
> warranties of merchantability, fitness for a particular purpose and non-infringement. **In no event shall the author or
> contributors be liable for any claim, damages, data loss, unbootable devices, downtime or other liability**, whether in an
> action of contract, tort or otherwise, arising from, out of or in connection with the software or its use.
>
> By downloading, running or deploying this script **you accept full responsibility** for its use. Always:
> - test on a non-production device first,
> - run **Analyze** or `-WhatIf` before cleaning,
> - make sure you have a working backup and recovery media,
> - review every item before removing it in **Orphaned apps**.
>
> If you do not accept these terms, do not use this software.

Endpoint Cleaner (`EndpointCleaner.ps1`) is a single PowerShell script that frees disk space on Windows devices. It runs with a
modern GUI for technicians, or fully headless from the command line for RMM tools, Intune, ConfigMgr and scheduled tasks.

**Version:** 0.4.0

---

## Contents

- [Features](#features)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Command-line reference](#command-line-reference)
- [Cleanup tasks](#cleanup-tasks)
- [Orphaned apps](#orphaned-apps)
- [Logs, backups and files written](#logs-backups-and-files-written)
- [Deployment examples](#deployment-examples)
- [Safety design](#safety-design)
- [Known limitations](#known-limitations)
- [Troubleshooting](#troubleshooting)

---

## Features

- **GUI and command line** from the same script.
- **16 cleanup tasks**, from temp files to WinSxS, Delivery Optimization, ConfigMgr cache, `Windows.old` and the EFI System Partition.
- **Analyze / Simulate** mode to see reclaimable space before anything is deleted.
- **Age filter** to only remove files older than _N_ days.
- **Opt-in tasks** for higher-impact actions; they are never run by `-All` unless named explicitly.
- **Orphaned apps** finder: detects uninstall entries and folders left behind by apps that are no longer installed, with
  `.reg` backups and Recycle Bin removal.
- **Responsive UI**: all work runs in the background with live progress and an activity log.
- **Detailed log file** for every run.

## Requirements

| Requirement | Notes |
|---|---|
| Windows 10 / 11 (x64) | Windows Server works for most tasks; Disk Cleanup (`PreviousWindows`) may not be installed on Server. |
| Windows PowerShell 5.1 | PowerShell 7 can launch the script; the GUI relaunches itself in Windows PowerShell if needed. |
| Administrator rights | Optional. Without elevation, admin-only tasks are shown but disabled. Use **Restart as Admin** in the GUI. |
| .NET Framework 4.x / WPF | Included with Windows. Required for the GUI only. |

## Quick start

1. Download `EndpointCleaner.ps1`.
2. If it was downloaded from the internet, unblock it:
   ```powershell
   Unblock-File .\EndpointCleaner.ps1
   ```
3. Open **Windows PowerShell as Administrator** and run:
   ```powershell
   .\EndpointCleaner.ps1
   ```
4. Tick the tasks you want, click **Analyze** to see how much space can be freed, then **Clean**.

> [!TIP]
> Turn on **Simulate (no files deleted)** to do a full dry run. The **Clean** button changes to **Simulate** while it is on.

### The GUI

| Area | Description |
|---|---|
| Header | Computer/user, administrator status, **Orphaned apps** and **Restart as Admin** buttons. |
| Summary cards | System drive free space, reclaimable space from the last Analyze, and space freed this session. |
| Cleanup tasks | Click a card to tick it. `Admin` and `Opt-in` tasks are labelled. Size and status update live. |
| Options | Age filter slider and Simulate toggle. |
| Actions | **Log file**, **Analyze**, **Clean**, plus progress bar and status. |
| Activity log | Live log output; can be hidden. |

## Command-line reference

```powershell
.\EndpointCleaner.ps1 [-NoGui] [-Task <string[]>] [-All] [-Analyze] [-OlderThanDays <int>]
                      [-LogPath <string>] [-ListTasks] [-WhatIf]
```

| Parameter | Description |
|---|---|
| `-NoGui` | Run without the GUI. Uses `-Task`/`-All`, or the default task set if neither is given. |
| `-Task` | One or more task IDs (comma-separated or array). In GUI mode these are pre-selected. |
| `-All` | Run every task **except opt-in tasks**, unless they are also named with `-Task`. |
| `-Analyze` | Report reclaimable space only. Nothing is deleted. |
| `-OlderThanDays` | Only remove files last modified more than _N_ days ago (0-3650, default `0` = no filter). Some tasks ignore this (see below). |
| `-LogPath` | Log folder. Default `%ProgramData%\EPC\Logs`, falls back to `%TEMP%`. |
| `-ListTasks` | List all task IDs and exit. |
| `-WhatIf` | Simulate: measure everything, delete nothing. In the GUI, starts with Simulate turned on. |

### Examples

```powershell
# List available tasks
.\EndpointCleaner.ps1 -ListTasks

# Report reclaimable space for the default tasks
.\EndpointCleaner.ps1 -NoGui -Analyze

# Clean the default tasks
.\EndpointCleaner.ps1 -NoGui

# Clean everything (non opt-in), only files older than 7 days
.\EndpointCleaner.ps1 -NoGui -All -OlderThanDays 7

# Specific tasks
.\EndpointCleaner.ps1 -NoGui -Task UserTemp,RecycleBin,DeliveryOptimization

# Everything plus an opt-in task
.\EndpointCleaner.ps1 -NoGui -All -Task EfiPartition

# Dry run
.\EndpointCleaner.ps1 -NoGui -All -WhatIf

# Open the GUI with specific tasks pre-selected
.\EndpointCleaner.ps1 -Task ComponentStore,WindowsLogs
```

### Exit codes (`-NoGui`)

| Code | Meaning |
|---|---|
| `0` | Completed. Individual files that were in use may have been skipped. |
| `1` | At least one task failed. See the log for details. |

## Cleanup tasks

**Default** = ticked by default and run by `-NoGui` with no task selection. **In `-All`** = included when `-All` is used.

| ID | Name | Admin | Default | In `-All` | What it does |
|---|---|:-:|:-:|:-:|---|
| `UserTemp` | User temporary files | | Yes | Yes | Contents of `%LOCALAPPDATA%\Temp` (all profiles when elevated). |
| `WindowsTemp` | Windows temporary files | Yes | Yes | Yes | Contents of `%WINDIR%\Temp`. |
| `RecycleBin` | Recycle Bin | | Yes | Yes | Empties the Recycle Bin on the system drive. Age filter not applied. |
| `WindowsUpdate` | Windows Update download cache | Yes | | Yes | `%WINDIR%\SoftwareDistribution\Download`. Stops/restarts the Windows Update service. |
| `WER` | Windows Error Reporting files | Yes | Yes | Yes | WER report archive and queue. |
| `CrashDumps` | Memory and crash dumps | Yes | | Yes | `MEMORY.DMP`, minidumps and per-user crash dumps. |
| `BrowserCache` | Browser caches | | | Yes | Edge, Chrome and Firefox disk caches. |
| `ThumbnailCache` | Thumbnail cache | | | Yes | Explorer `thumbcache_*.db`. |
| `ConfigMgrCache` | Configuration Manager client cache | Yes | | Yes | Removes `ccmcache` content via the ConfigMgr client API. Age filter uses last-referenced time. Skipped if the client is not installed. |
| `DeliveryOptimization` | Delivery Optimization cache | Yes | Yes | Yes | `Delete-DeliveryOptimizationCache`. Age filter not applied. |
| `WindowsLogs` | Windows servicing and setup logs | Yes | Yes | Yes | Rotated CBS logs/cabs, DISM logs, Windows Update ETL traces, rotated SetupAPI logs. |
| `ComponentStore` | Component store cleanup (WinSxS) | Yes | | Yes | `DISM /StartComponentCleanup`. Slow (often 5-15 minutes). |
| `ComponentStoreResetBase` | Component store cleanup with ResetBase | Yes | | **Opt-in** | Adds `/ResetBase`. **Installed updates can no longer be uninstalled.** |
| `PreviousWindows` | Previous Windows installation | Yes | | **Opt-in** | Removes `Windows.old`, `$Windows.~BT`, `$Windows.~WS` via Disk Cleanup. **Rollback to the previous Windows version is no longer possible.** Do not run during an upgrade. |
| `Hibernation` | Hibernation file (reduce) | Yes | | **Opt-in** | `powercfg /h /type reduced` (~20% of RAM). Fast Startup keeps working; full hibernation does not. |
| `EfiPartition` | EFI System Partition boot fonts | Yes | | **Opt-in** | Temporarily mounts the ESP and removes `\EFI\Microsoft\Boot\Fonts\*` to fix "We couldn't update the system reserved partition". Frees space on the ESP, **not** on C:. |

> [!WARNING]
> Opt-in tasks make changes that are hard or impossible to reverse. Read the description for each one before running it.

## Orphaned apps

Click **Orphaned apps** in the GUI header to open the finder. It scans automatically when it opens.

### What it detects

**Registry uninstall entries** (machine 64-bit and 32-bit, current user, and other signed-in users):

| Evidence | Score |
|---|:-:|
| Windows Installer no longer recognises the product (checked against all users when elevated) | +2 |
| Uninstaller executable is missing | +2 |
| Install folder is missing | +1 |

Score 3 = **High**, 2 = **Medium**, 1 = **Low** confidence.

**Folders**

- **Leftover install folders** of orphaned registry entries (Medium).
- **Unreferenced folders** at the top level of `Program Files`, `Program Files (x86)`, `ProgramData` and each user's
  `AppData\Local` / `AppData\Roaming`. A folder is only flagged when **all** of the following are true:
  - no installed app, service, driver, scheduled task, startup (Run) entry, Start Menu/Desktop shortcut or running process references it,
  - its name does not match any installed app's name or publisher,
  - nothing in it has been modified for 30 days (Program Files) or 180 days (ProgramData / AppData),
  - it is not on the protected list (Windows, Microsoft, driver vendors, shared runtimes, browser profiles, etc.).

### Reviewing and removing

- Only **High** confidence items are pre-selected.
- **Open** shows a folder in Explorer or a registry key in Registry Editor.
- **Ignore** hides an item from future scans; **Reset ignore list** brings them back.
- **Remove selected**:
  - registry entries are **exported to a `.reg` backup first** and are only deleted if the backup succeeds,
  - folders are **moved to the Recycle Bin**.
- Machine-wide items and other users' items require administrator rights.

To restore a registry entry, double-click its `.reg` file in the backup folder (**Backups** button). To restore a folder,
use the Recycle Bin.

## Logs, backups and files written

| Path | Purpose |
|---|---|
| `%ProgramData%\EPC\Logs\EndpointCleaner_<timestamp>.log` | Log for each run (or `-LogPath`). |
| `<log folder>\OrphanBackups\<timestamp>\*.reg` | Registry backups made before orphaned entries are removed. |
| `%ProgramData%\EPC\OrphanExclusions.txt` | Orphaned apps ignore list (`Type\|Path` per line). |

The script also temporarily writes Disk Cleanup `StateFlags0042` values (removed afterwards) and Registry Editor's `LastKey`
value when **Open** is used on a registry item.

## Deployment examples

**Intune / RMM / scheduled task (runs as SYSTEM):**

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\EndpointCleaner.ps1 -NoGui -OlderThanDays 7
```

**ConfigMgr package/program:**

```cmd
powershell.exe -NoProfile -ExecutionPolicy Bypass -File EndpointCleaner.ps1 -NoGui -All -OlderThanDays 14
```

**Report only, for compliance or remediation detection:**

```powershell
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\EndpointCleaner.ps1 -NoGui -All -Analyze
```

> [!NOTE]
> When running as SYSTEM, `UserTemp`, `BrowserCache` and `ThumbnailCache` cover all user profiles. `ComponentStore` can take
> a long time; allow for it in your deployment timeout.

## Safety design

- Tasks only delete **inside** their target folders, never the target folder itself.
- **Junctions and symbolic links are never followed**, so cleanup can't escape a target folder.
- Files that are in use are skipped and counted; they don't stop the run.
- Admin-only tasks are skipped (not failed) when not elevated. Tasks that don't apply to the device report **Not applicable**.
- The EFI task only touches the `Fonts` folder and always unmounts the partition afterwards.
- Orphaned-apps removal re-checks every folder against the protected list and only deletes registry keys located under an
  `Uninstall` key.
- A confirmation dialog is shown before any deletion in the GUI.

## Known limitations

- **DISM estimates** are approximate (based on `/AnalyzeComponentStore`). Closing the GUI during a DISM run stops the script
  job but `dism.exe` may continue until finished.
- Logs that are in use (e.g. `dism.log` during a DISM run) are skipped, so `WindowsLogs` may report _Completed with errors_.
- `cleanmgr` may briefly show its own progress window.
- **Orphaned apps:** registry entries of users who are **not signed in** are not scanned (their AppData folders are). Folders
  too large for the Recycle Bin may be deleted permanently by Windows. Low-confidence items are heuristic; always review them.
- Space freed by `EfiPartition` is on the EFI partition, so it isn't reflected in the C: drive card.

## Troubleshooting

| Problem | Fix |
|---|---|
| "running scripts is disabled on this system" | Run `Unblock-File .\EndpointCleaner.ps1`, or start with `powershell.exe -ExecutionPolicy Bypass -File .\EndpointCleaner.ps1`. |
| GUI opens in a new window | Expected when the current host isn't STA (e.g. some editor terminals). The script relaunches itself in Windows PowerShell. |
| Tasks are greyed out | They require administrator rights. Click **Restart as Admin**. |
| A task shows **Failed** | Check the activity log or log file for the error message. |
| Device won't boot after an EFI change | Boot from Windows recovery media and run `bcdboot C:\Windows /s <ESP letter>: /f UEFI`. See the disclaimer above. |
