# EPC — Endpoint Cleaner

Windows endpoint disk-space maintenance using PowerShell, with an interactive GUI, headless command-line execution and Microsoft Intune Remediations deployment.

**Endpoint Cleaner version:** 1.0.1

> [!CAUTION]
> **DISCLAIMER — USE AT YOUR OWN RISK.** This software deletes files and can change registry entries, Windows servicing, hibernation and EFI configuration. Some changes are irreversible. The software is provided AS IS, without warranty; the author and contributors accept no liability for loss, damage, downtime or unbootable devices arising from its use. By using it you accept responsibility for its operation. Test on non-production devices, review simulated results, maintain backups and recovery media, and review orphaned-app findings before removing anything. If you do not accept these terms, do not use the software.

## Contents

- [Features](#features)
- [Repository files](#repository-files)
- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Command-line reference](#command-line-reference)
- [Cleanup tasks](#cleanup-tasks)
- [Microsoft Intune deployment](#microsoft-intune-deployment)
- [Other deployment examples](#other-deployment-examples)
- [Orphaned apps](#orphaned-apps)
- [Logs and backups](#logs-and-backups)
- [Safety and limitations](#safety-and-limitations)
- [Troubleshooting](#troubleshooting)

## Release

Version 1.0.0 is the first formal release. See [release notes](CHANGELOG.md) and [GitHub releases](https://github.com/DigitalSaviour/EPC/releases).

## Features

- WPF graphical interface for technicians, with progress, activity log, free-space and reclaimable-space summaries.
- Headless operation for endpoint management tools and scheduled maintenance.
- 16 independently selectable maintenance tasks, including Windows caches, component store and EFI boot fonts.
- Analysis and simulation, age filtering and explicit opt-in for higher-impact operations.
- Interactive orphaned application discovery, exclusions and registry backups.
- Intune wrapper with configurable task selection, remote payload retrieval, local logs and bounded console output.

## Repository files

| File | Purpose |
|---|---|
| [EndpointCleaner.ps1](EndpointCleaner.ps1) | Core GUI and command-line cleanup engine. |
| [Intune-Wrapper.ps1](Intune-Wrapper.ps1) | Configurable headless Intune launcher that downloads the engine. |
| README.md | Usage and deployment documentation. |
| CHANGELOG.md | Release history. |

The detection examples below are supplied inline; a separate detection script is not currently included in the repository.

## Requirements

| Requirement | Notes |
|---|---|
| Windows 10 / 11 x64 | Most standalone tasks also work on Windows Server; some Windows utilities may be unavailable. |
| Windows PowerShell 5.1 | Required by the wrapper. The GUI can relaunch in Windows PowerShell when started from PowerShell 7. |
| Administrative rights | Required for system-level tasks; use elevated PowerShell or SYSTEM. |
| .NET Framework / WPF | GUI only. |
| Intune Remediations | Eligible licensing, supported Entra joined or hybrid joined managed devices, Intune Management Extension and appropriate administrator permissions. |
| Network connectivity | Wrapper requires HTTPS access to the configured payload URL from SYSTEM context. |

## Quick start

Download `EndpointCleaner.ps1`, review the script and open an elevated Windows PowerShell session in its folder.

```powershell
Unblock-File .\EndpointCleaner.ps1
.\EndpointCleaner.ps1
```

Select the desired tasks, use **Analyze** to estimate reclaimable space, then use **Clean** after reviewing results. Enable the simulation toggle to preview cleanup without deleting target files. The GUI includes an elevation button, task cards, age slider, progress indicator, log access and an orphaned-app review window.

## Command-line reference

```powershell
.\EndpointCleaner.ps1 [-NoGui] [-Task <string[]>] [-All] [-Analyze] [-OlderThanDays <int>] [-LogPath <string>] [-ListTasks] [-WhatIf]
```

| Parameter | Purpose |
|---|---|
| `-NoGui` | Headless operation; uses default tasks if no selection is provided. |
| `-Task` | Explicit task IDs, supplied as an array or comma-separated names. |
| `-All` | All ordinary tasks; higher-impact tasks require explicit selection. |
| `-Analyze` | Estimate reclaimable space without cleanup. |
| `-OlderThanDays` | File modification age threshold, 0–3650; zero means unrestricted. Not every task honours this filter. |
| `-LogPath` | Log directory; defaults to `%ProgramData%\EPC\Logs`, with a temporary-folder fallback. |
| `-ListTasks` | Display task catalogue. |
| `-WhatIf` | Simulate cleanup; also enables simulation when starting the GUI. |

```powershell
.\EndpointCleaner.ps1 -ListTasks
.\EndpointCleaner.ps1 -NoGui -Analyze
.\EndpointCleaner.ps1 -NoGui -Task UserTemp,WindowsTemp -OlderThanDays 7 -WhatIf
.\EndpointCleaner.ps1 -NoGui -Task UserTemp,WindowsTemp -OlderThanDays 7
.\EndpointCleaner.ps1 -NoGui -All -OlderThanDays 14 -WhatIf
.\EndpointCleaner.ps1 -Task ComponentStore,WindowsLogs
```

Headless exit code `0` indicates completion; `1` indicates a failure. Completion does not guarantee that all files were removed or that a disk-space target was reached. Inspect logs for skipped items and errors.

## Cleanup tasks

All wrapper switches start disabled, irrespective of the core engine's default selection.

| Task ID | Wrapper switch | Core default | In `-All` | Behaviour |
|---|---|---|---|---|
| UserTemp | `$CleanUserTemp` | Yes | Yes | User profile temporary files. |
| WindowsTemp | `$CleanWindowsTemp` | Yes | Yes | Windows temporary files. |
| RecycleBin | `$CleanRecycleBin` | Yes | Yes | Empties system-drive Recycle Bin; ignores age. |
| BrowserCache | `$CleanBrowserCache` | No | Yes | Edge, Chrome and Firefox disk caches. |
| ThumbnailCache | `$CleanThumbnailCache` | No | Yes | Explorer thumbnail databases. |
| WindowsUpdate | `$CleanWindowsUpdate` | No | Yes | Update downloads; may stop and restart Windows Update service. |
| WER | `$CleanWER` | Yes | Yes | Windows Error Reporting archives and queues. |
| CrashDumps | `$CleanCrashDumps` | No | Yes | System and user crash dumps. |
| DeliveryOptimization | `$CleanDeliveryOptimization` | Yes | Yes | Delivery Optimization content; ignores age. |
| WindowsLogs | `$CleanWindowsLogs` | Yes | Yes | Selected servicing and setup logs. |
| ComponentStore | `$CleanComponentStore` | No | Yes | DISM component cleanup; potentially lengthy. |
| ConfigMgrCache | `$CleanConfigMgrCache` | No | Yes | ConfigMgr content via client API, using last reference age. |
| ComponentStoreResetBase | `$CleanComponentStoreResetBase` | No | Opt-in | Prevents uninstalling existing updates. |
| PreviousWindows | `$CleanPreviousWindows` | No | Opt-in | Removes previous installation and rollback capability. |
| Hibernation | `$CleanHibernation` | No | Opt-in | Reduces hibernation file; disables full hibernation. |
| EfiPartition | `$CleanEfiPartition` | No | Opt-in | Removes EFI Microsoft boot fonts; frees EFI space, not C: space. |

System maintenance tasks require elevation. Keep the final four switches disabled for routine automated maintenance unless separately reviewed and approved. Do not remove previous Windows installations during upgrades; do not delete diagnostic logs or dumps needed for investigations.

## Microsoft Intune deployment

### How the wrapper works

1. Validates the configured age threshold and builds the list of enabled tasks.
2. Exits successfully without downloading or cleaning if none are enabled.
3. Downloads `EndpointCleaner.ps1` from `$ScriptUrl` into `%ProgramData%\EndpointCleaner`.
4. Starts Windows PowerShell with `-NoGui`, explicit task IDs, the configured age and log directory; adds `-WhatIf` when simulation is enabled.
5. Captures standard output and error output, writes local logs and returns a compact structured cleanup summary (up to 2,048 characters) to Intune.
6. Removes the downloaded engine and temporary output files, then returns the child process exit code (or 1 on a caught wrapper error).

### Step 1 — Configure the remediation wrapper

Download [Intune-Wrapper.ps1](Intune-Wrapper.ps1) and save an editable local copy, for example `Remediate-EPC.ps1`. Modify the configuration section near the top of the file.

Recommended initial pilot configuration (all other task switches remain false):

```powershell
$EnableWhatIf = $true
$OlderThanDays = 7
$CleanUserTemp = $true
$CleanWindowsTemp = $true
```

| Setting | Meaning |
|---|---|
| `$EnableWhatIf` | `$true` (default): simulate; `$false`: perform cleanup. |
| `$OlderThanDays` | Default 0; set an appropriate age for file-based cleanup. |
| `$Clean...` | Every task is disabled by default; explicitly enable only approved tasks. |
| `$ScriptUrl` | Download source for the core script. |
| `$BaseDirectory` | Defaults to `%ProgramData%\EndpointCleaner`. |
| `$LogDirectory` | Defaults to the `Logs` subfolder. |
| `$MaxIntuneOutput` | Defaults to 2048 characters. |

> [!IMPORTANT]
> The v1.0.1 wrapper is intended to point to the `v1.0.1` release tag. Publish the tag before deploying the wrapper. Tags can be moved; an immutable commit SHA is stronger. The wrapper downloads and executes it as SYSTEM without validating a signature or expected hash. For production, use a reviewed commit-pinned URL or controlled internal HTTPS hosting, restrict write access to the working directory, and consider adding hash/signature validation before execution. The release tag is a version reference, not cryptographic verification. Do not allow overlapping wrapper runs.

### Option A — Detection-only deployment (recommended for one-time cleanup)

1. Configure `Intune-Wrapper.ps1` as described above. Keep simulation enabled for the pilot.
2. In the [Intune admin center](https://intune.microsoft.com/), open **Devices > Manage devices > Scripts and remediations > Remediations** and create a script package named **EPC - Endpoint Cleaner v1.0.1**.
3. Upload the configured wrapper as the **Detection script**. Leave the remediation script blank.
4. Set **Run using logged-on credentials** to **No**, **Run script in 64-bit PowerShell** to **Yes**, and configure signature checking according to your signing policy (No for unsigned scripts).
5. Assign to a pilot device group and select **Once** for a one-time cleanup, or Daily/Hourly for approved recurring maintenance. Devices that miss a scheduled run can execute when next online.
6. Review output and local logs. After validating simulation, deploy a separately configured live package with `$EnableWhatIf = $false` and a new Once assignment. Do not assume editing a completed one-time package will rerun it.

The detection script itself performs the cleanup. There is no separate remediation stage or post-remediation detection in this mode. Exit 0 means the wrapper completed or had no enabled tasks; exit 1 indicates a reported failure, not a request for a second cleanup. Intune's detection status is not a measure of reclaimed space. Use the local logs for task-level results. Once is a scheduling option, not a permanent per-device execution lock; on-demand execution or reassignment can cause further runs.

### Option B — Conditional detection and remediation

#### Step 2 — Create the detection script

In this option, the wrapper is the remediation component, not a detector of low disk space. Its success code does not tell Intune whether cleanup is needed. Save the following **example** as `Detect-EPC.ps1` (UTF-8). It checks the Windows system drive against a configurable free-space threshold without changing files.

```powershell
# Example: trigger EPC when system-drive free space is below 20 GiB.
# Adjust the threshold to match your endpoint policy.
$MinimumFreeGB = 20
try {
    $drive = [System.IO.DriveInfo]::new($env:SystemDrive)
    if (-not $drive.IsReady) { throw 'System drive is not ready.' }
    $freeBytes = $drive.AvailableFreeSpace
    $freeGB = [math]::Round($freeBytes / 1GB, 2)
    if ($freeBytes -lt ($MinimumFreeGB * 1GB)) {
        Write-Output "Cleanup required: $freeGB GB free; target $MinimumFreeGB GB."
        exit 1
    }
    Write-Output "No cleanup required: $freeGB GB free."
    exit 0
} catch {
    Write-Output "Detection error: $($_.Exception.Message)"
    exit 2
}
```

| Detection exit | Meaning |
|---|---|
| 0 | Threshold satisfied; no remediation. |
| 1 | Below threshold; Intune invokes the wrapper. |
| 2 | Detection error; do not trigger cleanup. Investigate the error. |

The example is a proposed policy, not a file already in the repository. It does not measure reclaimable files or EFI free space. A device may remain below the threshold even after all selected tasks finish successfully.

For scheduled maintenance regardless of free space, an alternative detector is:

```powershell
Write-Output 'Scheduled EPC maintenance requested.'
exit 1
```

This deliberately requests remediation every detection run, including post-remediation detection, so Intune can continue to report an issue. Prefer threshold-based detection when meaningful issue-resolution reporting is required.

#### Step 3 — Create the Intune script package

1. Sign in to the [Microsoft Intune admin center](https://intune.microsoft.com/).
2. Open **Devices > Manage devices > Scripts and remediations** and select the Remediations area.
3. Create a script package. Suggested name: **EPC - Endpoint Cleaner - Low Disk Space**.
4. Upload `Detect-EPC.ps1` as the detection script and the configured `Remediate-EPC.ps1` as the remediation script.
5. Configure the following settings:

| Intune setting | Recommended value |
|---|---|
| Run this script using the logged-on credentials | No (SYSTEM) |
| Enforce script signature check | No for unsigned reviewed scripts; Yes if appropriately signed and trusted |
| Run script in 64-bit PowerShell | Yes |
| Scope tags | As required by your organisation |
| Assignment | Pilot device group initially |
| Schedule | Daily initially; adjust to workload and maintenance policy |

6. Review the package and create it. Ensure devices can reach the configured source URL through their SYSTEM-context proxy/firewall.

#### Step 4 — Test and roll out

- Use a non-production device with low free space, or temporarily adjust the detector threshold in the pilot only to trigger simulation.
- Review the Intune output and local logs, and confirm that the expected tasks ran in simulation mode. Simulation still downloads files and writes logs; certain task setup operations may also occur.
- Confirm that no target files were deleted and review potential side effects before approving live cleanup.
- Set `$EnableWhatIf = $false` in the reviewed remediation copy, upload the updated script and test on the pilot group again.
- Verify free space before and after execution, application functionality and Windows servicing. Expand assignments gradually only after successful validation.
- Avoid resource-heavy tasks during servicing or feature updates and avoid unnecessarily frequent schedules.

Local pilot commands (run in elevated 64-bit Windows PowerShell; repeat using SYSTEM context before production):

```powershell
powershell.exe -NoProfile -File .\Detect-EPC.ps1
$LASTEXITCODE
powershell.exe -NoProfile -File .\Remediate-EPC.ps1
$LASTEXITCODE
```

Use your organisation's approved execution policy and signing process.

#### Step 5 — Monitor results

Open the EPC script package in Intune and review device status, detection output before and after remediation, remediation output and failures. A successful wrapper exit does not guarantee that the detector's threshold has been met. During simulation, it is normal for a low-space issue to remain detected.

Full console output is retained locally during normal wrapper execution; Intune receives only structured cleanup results, with mode, total, task status, item counts, sizes and failure counts. If necessary the summary is shortened with an explicit notice. See [Microsoft's Remediations documentation](https://learn.microsoft.com/en-us/intune/device-management/tools/deploy-remediations) for licensing, assignments and reporting.

## Other deployment examples

Stage the core script on the device first for these standalone examples:

```powershell
# RMM or scheduled task: explicit cleanup selection
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\EndpointCleaner.ps1 -NoGui -Task UserTemp,WindowsTemp -OlderThanDays 7
# ConfigMgr: analyze ordinary tasks
powershell.exe -NoProfile -ExecutionPolicy Bypass -File .\EndpointCleaner.ps1 -NoGui -All -Analyze
```

The analysis command is a reporting operation, not an Intune issue detector. Running as SYSTEM allows supported per-user cleanup to cover local profiles. Allow sufficient execution time for DISM.

## Orphaned apps

Open the finder from the GUI header. It examines machine uninstall registry entries (32-bit and 64-bit), current-user entries and other loaded user hives. Evidence includes missing MSI registrations (+2), missing uninstall executables (+2) and missing installation folders (+1). A score of 3 or more indicates high confidence, 2 medium and 1 low.

Unreferenced directories in Program Files, ProgramData and user AppData may be flagged if they lack installed-app, process, service, driver, startup, shortcut or scheduled-task references and pass name, protection and age checks (30 days for Program Files, 180 for ProgramData/AppData). This is heuristic, not proof that a directory is unused.

Review the high-confidence preselection and use Open to inspect items. Ignore and Reset ignore list manage exclusions. Registry entries are backed up before removal; folders are sent to the Recycle Bin, subject to Windows limitations. Restore registry entries using their reviewed `.reg` backup and folders via the Recycle Bin if available. Orphaned-app removal is not exposed by the Intune wrapper.

## Logs and backups

| Location | Contents |
|---|---|
| `%ProgramData%\EPC\Logs` | Standalone engine logs. |
| `%ProgramData%\EndpointCleaner\Logs` | Wrapper capture and engine logs when deployed using default wrapper settings. |
| `EndpointCleaner_<timestamp>.log` | Timestamped log filenames used by both components. |
| `<log folder>\OrphanBackups\<timestamp>` | Registry backup files. |
| `%ProgramData%\EPC\OrphanExclusions.txt` | Saved orphaned-app exclusions. |
| `%ProgramData%\Microsoft\IntuneManagementExtension\Logs\HealthScripts.log` | Intune Management Extension remediation diagnostics. |

The wrapper normally removes the downloaded script and temporary stdout/stderr and JSON result files in its finally block. The v1.0.1 wrapper uses a separate EPC-IntuneWrapper log filename to avoid overwriting the engine log. Log rotation is not implemented by the wrapper; establish an appropriate retention policy. Review logs and Intune output for personal data before sharing.

## Safety and limitations

- The engine is designed to restrict deletion to selected targets, skip reparse points during file traversal, and skip locked files. These protections are not a substitute for testing or securing the execution environment.
- Admin-only and non-applicable operations may be skipped. Some tasks ignore file age. DISM estimates are approximate, and servicing processes may outlive an interrupted run.
- EFI maintenance modifies boot files, not the Windows drive; recoverability must be verified before use. Do not enable it as part of generic low-space remediation.
- Orphaned-app detection cannot examine unloaded user registry hives. Large folders may not be recoverable via the Recycle Bin.
- The wrapper does not check the free-space threshold itself, retry downloads, enforce a payload hash, rotate logs or guarantee that enough space is reclaimed.
- The engine version is 1.0.0. Use the matching release wrapper and avoid mutable main-branch URLs for production.

## Troubleshooting

| Problem | Recommended action |
|---|---|
| No cleanup tasks enabled | Set the desired `$Clean...` switches to true. The default wrapper intentionally does nothing. |
| No remediation runs | Review detection output; only exit 1 triggers remediation. Check assignment, schedule, licensing and IME health. |
| No disk space freed | Check simulation setting, file age, selected tasks, skipped files and local logs. |
| Download fails | Test HTTPS connectivity to the configured URL under SYSTEM and check proxy/TLS policy. |
| Remediation succeeds but issue persists | Recheck free space and threshold; selected tasks may not reclaim sufficient space. |
| Intune output incomplete | Inspect local logs; portal output is limited. |
| DISM appears slow | Allow servicing to complete; inspect servicing logs and avoid overlapping runs. |
| GUI tasks unavailable | Run elevated; verify task prerequisites. |
| Script blocked | Review execution policy, file trust and signature requirements. |
| Device cannot boot after EFI change | Use approved Windows recovery media and recovery procedures; verify the correct Windows and EFI volumes before rebuilding boot files. |



### Intune results-only reporting (v1.0.1)

The wrapper passes `-ResultsPath` to the matching engine and reads the JSON result file after execution. Timestamped logs, warnings and PowerShell WhatIf messages stay in local logs, not the normal Intune report. Missing or invalid results produce a short error instead. The standalone GUI and default CLI output are unchanged. Publish the v1.0.1 tag before deployment.

```text
Mode: Simulation
Total reclaimable: 29.7 MB

Windows Update download cache: Simulated; 2 items; 16.6 MB; 0 failed
EFI System Partition boot fonts: Simulated; 16 items; 13.1 MB; 0 failed
```
