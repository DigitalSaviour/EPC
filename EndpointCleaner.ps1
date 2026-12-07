<#
.SYNOPSIS
    Endpoint Cleaner - frees disk space on the local system drive.

.DESCRIPTION
    Runs with a WPF GUI by default, or headless with -NoGui for use with
    RMM tools, scheduled tasks, Intune remediation scripts, etc.

.PARAMETER NoGui
    Run without the GUI. Uses the tasks given by -Task / -All, or the default task set.

.PARAMETER Task
    One or more task IDs to run (see -ListTasks). In GUI mode these are pre-selected.

.PARAMETER All
    Run every available task, except opt-in tasks (e.g. EfiPartition) unless also named with -Task.

.PARAMETER Analyze
    Report reclaimable space only; nothing is deleted.

.PARAMETER OlderThanDays
    Only remove files last modified more than this many days ago. 0 = no age filter.

.PARAMETER LogPath
    Folder for log files. Falls back to %TEMP% if it cannot be created.

.PARAMETER ResultsPath
    Optional JSON result file for headless automation. Written even in simulation mode.

.PARAMETER ListTasks
    List available cleanup tasks and exit.

.EXAMPLE
    .\EndpointCleaner.ps1

.EXAMPLE
    .\EndpointCleaner.ps1 -NoGui -All -OlderThanDays 7

.EXAMPLE
    .\EndpointCleaner.ps1 -NoGui -Task UserTemp,RecycleBin -WhatIf
#>
#Requires -Version 5.1
[CmdletBinding(SupportsShouldProcess)]
param(
    [switch]$NoGui,
    [string[]]$Task,
    [switch]$All,
    [switch]$Analyze,
    [ValidateRange(0, 3650)]
    [int]$OlderThanDays = 0,
    [string]$LogPath = (Join-Path $env:ProgramData 'EPC\Logs'),
    [switch]$ListTasks,
    [string]$ResultsPath
)

Set-StrictMode -Version Latest

$script:Version     = '1.0.1'
$script:ScriptPath  = $PSCommandPath
$script:BoundParams = $PSBoundParameters
$script:LogFile     = $null
$script:LogQueue    = $null
$script:ResultQueue = $null
$script:IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

#region Helpers

function Initialize-Log {
    param([string]$Path)
    foreach ($dir in @($Path, $env:TEMP)) {
        try {
            if (-not (Test-Path -LiteralPath $dir)) {
                New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false -ErrorAction Stop | Out-Null
            }
            $script:LogFile = Join-Path $dir ('EndpointCleaner_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))
            return
        } catch { continue }
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    if ($script:LogFile) {
        Add-Content -LiteralPath $script:LogFile -Value $line -WhatIf:$false -ErrorAction SilentlyContinue
    }
    if ($null -ne $script:LogQueue) {
        $script:LogQueue.Enqueue($line)
    } else {
        switch ($Level) {
            'WARN'  { Write-Warning $Message }
            'ERROR' { Write-Host $line -ForegroundColor Red }
            default { Write-Host $line }
        }
    }
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Get-FreeSpace {
    ([IO.DriveInfo]::new($env:SystemDrive)).AvailableFreeSpace
}

function Get-UserProfilePath {
    # All local profiles when elevated, otherwise only the current user.
    if ($script:IsAdmin) {
        Get-ChildItem -LiteralPath "$env:SystemDrive\Users" -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -notin 'Public', 'Default', 'Default User', 'All Users' } |
            Select-Object -ExpandProperty FullName
    } else {
        $env:USERPROFILE
    }
}

function Get-FilesSafe {
    param([string]$Path)
    # Reparse points are skipped so junctions/symlinks never lead outside the target.
    $stack = [System.Collections.Generic.Stack[string]]::new()
    $stack.Push($Path)
    while ($stack.Count) {
        $dir = $stack.Pop()
        try { $entries = [IO.DirectoryInfo]::new($dir).GetFileSystemInfos() } catch { continue }
        foreach ($e in $entries) {
            if ($e.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($e -is [IO.DirectoryInfo]) { $stack.Push($e.FullName) } else { $e }
        }
    }
}

function Remove-EmptyDirectory {
    param([string]$Path)
    try {
        foreach ($d in [IO.DirectoryInfo]::new($Path).GetDirectories()) {
            if (-not ($d.Attributes -band [IO.FileAttributes]::ReparsePoint)) { Remove-EmptyDirectory -Path $d.FullName }
        }
        if (-not [IO.Directory]::EnumerateFileSystemEntries($Path).GetEnumerator().MoveNext()) {
            [IO.Directory]::Delete($Path)
        }
    } catch { }
}

#endregion

#region Cleanup task definitions
# Targets returns wildcard paths of items to remove (never the containing root folder itself).
# Optional keys: Action (replaces file deletion), PreAction / PostAction (run around deletion),
# Setup / Teardown (run around the whole task, including Analyze), ExcludeFromAll (only runs when named),
# Applicable (returns $false to skip), Measure (returns @{ Files; Bytes } instead of measuring Targets),
# FreedFromDrive (report freed space as the system drive free-space change).
# Measure and Action receive OlderThanDays as their first argument.

function Get-CleanupTaskDefinition {
$dismEstimate = {
    Write-Log 'Analyzing the component store; this can take several minutes...'
    $bytes = [long]0
    foreach ($line in Invoke-Dism '/Online', '/Cleanup-Image', '/AnalyzeComponentStore') {
        if ($line -match '^(Backups and Disabled Features|Cache and Temporary Data)\s*:\s*([\d\.]+)\s*(bytes|KB|MB|GB|TB)') {
            $unit = @{ bytes = 1; KB = 1KB; MB = 1MB; GB = 1GB; TB = 1TB }[$Matches[3]]
            $bytes += [long]([double]$Matches[2] * $unit)
        }
    }
    @{ Files = 0; Bytes = $bytes }
}

@(
    @{
        Id = 'UserTemp'; Name = 'User temporary files'; RequiresAdmin = $false; Default = $true
        Description = 'Contents of each user''s %LOCALAPPDATA%\Temp folder. Current user only when not elevated.'
        Targets = { Get-UserProfilePath | ForEach-Object { Join-Path $_ 'AppData\Local\Temp\*' } }
    }
    @{
        Id = 'WindowsTemp'; Name = 'Windows temporary files'; RequiresAdmin = $true; Default = $true
        Description = 'Contents of %WINDIR%\Temp.'
        Targets = { Join-Path $env:windir 'Temp\*' }
    }
    @{
        Id = 'RecycleBin'; Name = 'Recycle Bin'; RequiresAdmin = $false; Default = $true
        Description = 'Empties the Recycle Bin on the system drive (all users when elevated). Age filter does not apply.'
        Targets = { "$env:SystemDrive\`$Recycle.Bin\*\`$*" }
        Action = { Clear-RecycleBin -DriveLetter $env:SystemDrive.TrimEnd(':') -Force -Confirm:$false -ErrorAction SilentlyContinue }
    }
    @{
        Id = 'WindowsUpdate'; Name = 'Windows Update download cache'; RequiresAdmin = $true; Default = $false
        Description = 'Contents of %WINDIR%\SoftwareDistribution\Download. The Windows Update service is stopped during cleanup.'
        Targets = { Join-Path $env:windir 'SoftwareDistribution\Download\*' }
        PreAction = {
            $svc = Get-Service -Name wuauserv -ErrorAction SilentlyContinue
            $script:WuWasRunning = $svc -and $svc.Status -eq 'Running'
            if ($script:WuWasRunning) { Stop-Service -Name wuauserv -Force -WhatIf:$false -ErrorAction SilentlyContinue }
        }
        PostAction = {
            if ($script:WuWasRunning) { Start-Service -Name wuauserv -WhatIf:$false -ErrorAction SilentlyContinue }
        }
    }
    @{
        Id = 'WER'; Name = 'Windows Error Reporting files'; RequiresAdmin = $true; Default = $true
        Description = 'Archived and queued Windows Error Reporting data under %PROGRAMDATA%\Microsoft\Windows\WER.'
        Targets = {
            Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportArchive\*'
            Join-Path $env:ProgramData 'Microsoft\Windows\WER\ReportQueue\*'
        }
    }
    @{
        Id = 'CrashDumps'; Name = 'Memory and crash dumps'; RequiresAdmin = $true; Default = $false
        Description = 'System memory dumps, minidumps and per-user application crash dumps.'
        Targets = {
            Join-Path $env:windir 'MEMORY.DMP'
            Join-Path $env:windir 'Minidump\*'
            Get-UserProfilePath | ForEach-Object { Join-Path $_ 'AppData\Local\CrashDumps\*' }
        }
    }
    @{
        Id = 'BrowserCache'; Name = 'Browser caches (Edge, Chrome, Firefox)'; RequiresAdmin = $false; Default = $false
        Description = 'Disk caches for Edge, Chrome and Firefox. Files in use by a running browser are skipped.'
        Targets = {
            foreach ($p in Get-UserProfilePath) {
                Join-Path $p 'AppData\Local\Microsoft\Edge\User Data\*\Cache\Cache_Data\*'
                Join-Path $p 'AppData\Local\Google\Chrome\User Data\*\Cache\Cache_Data\*'
                Join-Path $p 'AppData\Local\Mozilla\Firefox\Profiles\*\cache2\*'
            }
        }
    }
    @{
        Id = 'ThumbnailCache'; Name = 'Thumbnail cache'; RequiresAdmin = $false; Default = $false
        Description = 'Explorer thumbnail cache databases. Files locked by Explorer are skipped.'
        Targets = {
            Get-UserProfilePath | ForEach-Object { Join-Path $_ 'AppData\Local\Microsoft\Windows\Explorer\thumbcache_*.db' }
        }
    }
    @{
        Id = 'ConfigMgrCache'; Name = 'Configuration Manager client cache'; RequiresAdmin = $true; Default = $false
        Description = 'ConfigMgr (SCCM) deployment content in ccmcache, removed through the client so its cache index stays consistent. Content is re-downloaded if needed. Age filter uses last-referenced time.'
        Applicable = { [bool](Get-Service -Name CcmExec -ErrorAction SilentlyContinue) }
        Measure = {
            param($OlderThanDays)
            $cache = (New-Object -ComObject UIResource.UIResourceMgr).GetCacheInfo()
            $items = @(Get-CcmCacheElement -Cache $cache -OlderThanDays $OlderThanDays)
            # ContentSize is reported in KB.
            @{ Files = $items.Count; Bytes = [long]($items | Measure-Object -Property ContentSize -Sum).Sum * 1KB }
        }
        Action = {
            param($OlderThanDays)
            $cache = (New-Object -ComObject UIResource.UIResourceMgr).GetCacheInfo()
            foreach ($e in @(Get-CcmCacheElement -Cache $cache -OlderThanDays $OlderThanDays)) {
                $cache.DeleteCacheElement($e.CacheElementID)
            }
        }
    }
    @{
        Id = 'DeliveryOptimization'; Name = 'Delivery Optimization cache'; RequiresAdmin = $true; Default = $true
        Description = 'Windows Update and Store content cached for peer sharing. Re-downloaded if needed. Age filter does not apply.'
        Applicable = { [bool](Get-Command -Name Delete-DeliveryOptimizationCache -ErrorAction SilentlyContinue) }
        Measure = {
            $snap = Get-DeliveryOptimizationPerfSnap
            @{ Files = [int]$snap.Files; Bytes = [long]$snap.CacheSizeBytes }
        }
        Action = { Delete-DeliveryOptimizationCache -Force -ErrorAction Stop }
    }
    @{
        Id = 'WindowsLogs'; Name = 'Windows servicing and setup logs'; RequiresAdmin = $true; Default = $true
        Description = 'Rotated CBS logs and archives, DISM logs, Windows Update traces and rotated SetupAPI logs. Logs in use are skipped.'
        Targets = {
            Join-Path $env:windir 'Logs\CBS\CbsPersist_*'
            Join-Path $env:windir 'Logs\CBS\*.cab'
            Join-Path $env:windir 'Logs\DISM\*'
            Join-Path $env:windir 'Logs\WindowsUpdate\*.etl'
            Join-Path $env:windir 'INF\setupapi.*_*.log'
        }
    }
    @{
        Id = 'ComponentStore'; Name = 'Component store cleanup (WinSxS)'; RequiresAdmin = $true; Default = $false
        Description = 'Runs DISM /StartComponentCleanup to remove superseded components. Slow (often 5-15 minutes). Estimate comes from DISM /AnalyzeComponentStore.'
        Measure = $dismEstimate
        FreedFromDrive = $true
        Action = {
            Write-Log 'Running DISM component cleanup; this can take 15 minutes or more...'
            Invoke-Dism '/Online', '/Cleanup-Image', '/StartComponentCleanup' | Out-Null
        }
    }
    @{
        Id = 'ComponentStoreResetBase'; Name = 'Component store cleanup with ResetBase'; RequiresAdmin = $true; Default = $false; ExcludeFromAll = $true
        Description = 'Opt-in. DISM /StartComponentCleanup /ResetBase. Frees more space, but installed updates can no longer be uninstalled.'
        Measure = $dismEstimate
        FreedFromDrive = $true
        Action = {
            Write-Log 'Running DISM component cleanup with /ResetBase; this can take 15 minutes or more...'
            Invoke-Dism '/Online', '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase' | Out-Null
        }
    }
    @{
        Id = 'PreviousWindows'; Name = 'Previous Windows installation'; RequiresAdmin = $true; Default = $false; ExcludeFromAll = $true
        Description = 'Opt-in. Removes Windows.old and upgrade leftovers using Disk Cleanup. Rolling back to the previous Windows version will no longer be possible. Do not run during an in-progress upgrade.'
        Applicable = { [bool](Get-Command -Name cleanmgr.exe -ErrorAction SilentlyContinue) }
        Targets = {
            "$env:SystemDrive\Windows.old"
            "$env:SystemDrive\`$Windows.~BT"
            "$env:SystemDrive\`$Windows.~WS"
        }
        Action = {
            $root = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
            $handlers = 'Previous Installations', 'Temporary Setup Files', 'Windows Upgrade Log Files', 'Windows ESD installation files'
            $flag = 'StateFlags0042'
            try {
                foreach ($h in $handlers) {
                    if (Test-Path -LiteralPath "$root\$h") {
                        New-ItemProperty -LiteralPath "$root\$h" -Name $flag -Value 2 -PropertyType DWord -Force -WhatIf:$false | Out-Null
                    }
                }
                Start-Process -FilePath cleanmgr.exe -ArgumentList '/sagerun:42' -Wait -WindowStyle Hidden
            } finally {
                foreach ($h in $handlers) {
                    Remove-ItemProperty -LiteralPath "$root\$h" -Name $flag -WhatIf:$false -ErrorAction SilentlyContinue
                }
            }
        }
    }
    @{
        Id = 'Hibernation'; Name = 'Hibernation file (reduce)'; RequiresAdmin = $true; Default = $false; ExcludeFromAll = $true
        Description = 'Opt-in. Shrinks hiberfil.sys to the reduced type (about 20% of RAM). Fast Startup keeps working; full hibernation is no longer available.'
        Applicable = { Test-Path -LiteralPath "$env:SystemDrive\hiberfil.sys" }
        Measure = {
            $file = Get-Item -LiteralPath "$env:SystemDrive\hiberfil.sys" -Force -ErrorAction SilentlyContinue
            if (-not $file) { return @{ Files = 0; Bytes = [long]0 } }
            $ram = [long](Get-CimInstance -ClassName Win32_ComputerSystem).TotalPhysicalMemory
            @{ Files = 1; Bytes = [Math]::Max([long]0, [long]$file.Length - [long]($ram * 0.2)) }
        }
        Action = {
            & powercfg.exe /hibernate /type reduced | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "powercfg failed (exit code $LASTEXITCODE)." }
        }
    }
    @{
        Id = 'EfiPartition'; Name = 'EFI System Partition boot fonts'; RequiresAdmin = $true; Default = $false; ExcludeFromAll = $true
        Description = 'Opt-in. Frees space on the EFI System Partition (not C:) by removing boot manager fonts - the Microsoft-documented fix for "We couldn''t update the system reserved partition".'
        Setup = {
            $script:EfiMount = $null
            $esp = Get-Partition -ErrorAction SilentlyContinue |
                Where-Object { $_.IsSystem -and $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' } |
                Select-Object -First 1
            if (-not $esp) { throw 'No EFI System Partition found (legacy BIOS installs use a System Reserved partition instead).' }

            if ($esp.DriveLetter -match '[A-Z]') {
                $script:EfiMount = @{ Letter = [string]$esp.DriveLetter; Mounted = $false }
            } else {
                $used = @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })
                $letter = [char[]](90..68) | ForEach-Object { [string]$_ } | Where-Object { $_ -notin $used } | Select-Object -First 1
                if (-not $letter) { throw 'No free drive letter available to mount the EFI System Partition.' }
                & mountvol.exe "$($letter):" /s | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "mountvol could not mount the EFI System Partition (exit code $LASTEXITCODE)." }
                $script:EfiMount = @{ Letter = $letter; Mounted = $true }
            }
            $d = [IO.DriveInfo]::new("$($script:EfiMount.Letter):")
            Write-Log ('EFI System Partition at {0}: - {1} free of {2}.' -f $script:EfiMount.Letter,
                (Format-Size $d.AvailableFreeSpace), (Format-Size $d.TotalSize))
        }
        Teardown = {
            if (-not $script:EfiMount) { return }
            $d = [IO.DriveInfo]::new("$($script:EfiMount.Letter):")
            Write-Log "EFI System Partition: $(Format-Size $d.AvailableFreeSpace) free."
            if ($script:EfiMount.Mounted) {
                & mountvol.exe "$($script:EfiMount.Letter):" /d | Out-Null
                if ($LASTEXITCODE -ne 0) { Write-Log "Could not unmount the EFI System Partition from $($script:EfiMount.Letter):." -Level WARN }
            }
            $script:EfiMount = $null
        }
        # Only the Fonts folder; bootmgfw.efi, BCD and language folders must never be touched.
        Targets = { if ($script:EfiMount) { "$($script:EfiMount.Letter):\EFI\Microsoft\Boot\Fonts\*" } }
    }
)
}

$script:CleanupTasks = Get-CleanupTaskDefinition

#endregion

#region Cleanup engine

function Get-TaskFiles {
    param([hashtable]$CleanupTask, [int]$OlderThanDays)
    $applyAge = $OlderThanDays -gt 0 -and -not $CleanupTask['Action']
    $cutoff = (Get-Date).AddDays(-$OlderThanDays)

    & $CleanupTask['Targets'] |
        ForEach-Object { Get-Item -Path $_ -Force -ErrorAction SilentlyContinue } |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        ForEach-Object { if ($_.PSIsContainer) { Get-FilesSafe -Path $_.FullName } else { $_ } } |
        Where-Object { -not $applyAge -or $_.LastWriteTime -lt $cutoff }
}

function Measure-CleanupTask {
    param([hashtable]$CleanupTask, [int]$OlderThanDays)
    if ($CleanupTask['Measure']) {
        $m = & $CleanupTask['Measure'] $OlderThanDays
        return @{ Files = [int]$m.Files; Bytes = [long]$m.Bytes; Items = @() }
    }
    if (-not $CleanupTask['Targets']) { return @{ Files = 0; Bytes = [long]0; Items = @() } }
    $items = @(Get-TaskFiles -CleanupTask $CleanupTask -OlderThanDays $OlderThanDays)
    @{ Files = $items.Count; Bytes = [long]($items | Measure-Object -Property Length -Sum).Sum; Items = $items }
}

function Invoke-Dism {
    # Streams DISM output to the log (minus progress bars) and returns it for parsing.
    param([string[]]$Arguments)
    & dism.exe /English @Arguments 2>&1 | ForEach-Object {
        $line = "$_".Trim()
        if ($line -and -not $line.StartsWith('[')) { Write-Log "  DISM: $line" }
        $line
    }
    if ($LASTEXITCODE -notin 0, 3010) { throw "DISM exited with code $LASTEXITCODE." }
    if ($LASTEXITCODE -eq 3010) { Write-Log 'DISM: a restart is required to complete the operation.' -Level WARN }
}

function Get-CcmCacheElement {
    param($Cache, [int]$OlderThanDays)
    $cutoff = (Get-Date).AddDays(-$OlderThanDays)
    @($Cache.GetCacheElements()) | Where-Object { $OlderThanDays -eq 0 -or $_.LastReferenceTime -lt $cutoff }
}

function Invoke-CleanupTask {
    param(
        [hashtable]$CleanupTask,
        [int]$OlderThanDays,
        [switch]$Simulate,
        [switch]$AnalyzeOnly
    )
    $result = [pscustomobject]@{
        Id = $CleanupTask.Id; Name = $CleanupTask.Name; Status = ''; Files = 0; Bytes = [long]0; Failed = 0
    }

    if ($CleanupTask.RequiresAdmin -and -not $script:IsAdmin) {
        $result.Status = 'Skipped (requires admin)'
        Write-Log "$($CleanupTask.Name): skipped, requires administrator rights." -Level WARN
        return $result
    }

    if ($CleanupTask['Applicable'] -and -not (& $CleanupTask['Applicable'])) {
        $result.Status = 'Not applicable'
        Write-Log "$($CleanupTask.Name): not applicable on this device, skipped."
        return $result
    }

    $estimateOnly = $AnalyzeOnly -or $Simulate
    $fromDrive = [bool]$CleanupTask['FreedFromDrive']
    try {
        if ($CleanupTask['Setup']) { & $CleanupTask['Setup'] }
        # FreedFromDrive tasks skip the (slow) estimate when actually cleaning.
        $before = $null
        if ($estimateOnly -or -not $fromDrive) {
            $before = Measure-CleanupTask -CleanupTask $CleanupTask -OlderThanDays $OlderThanDays
            $result.Files = $before.Files
            $result.Bytes = $before.Bytes
        }

        if ($estimateOnly) {
            $result.Status = if ($AnalyzeOnly) { 'Analyzed' } else { 'Simulated' }
            Write-Log ('{0}: {1} item(s), {2} reclaimable.' -f $CleanupTask.Name, $result.Files, (Format-Size $result.Bytes))
            return $result
        }

        Write-Log "$($CleanupTask.Name): cleaning..."
        # Optional keys use indexer syntax; StrictMode throws on missing keys accessed as properties.
        if ($CleanupTask['PreAction']) { & $CleanupTask['PreAction'] }
        try {
            if ($CleanupTask['Action']) {
                $freeBefore = Get-FreeSpace
                & $CleanupTask['Action'] $OlderThanDays
                if ($fromDrive -or -not ($CleanupTask['Measure'] -or $CleanupTask['Targets'])) {
                    $result.Bytes = [Math]::Max([long]0, [long]((Get-FreeSpace) - $freeBefore))
                } else {
                    $after = Measure-CleanupTask -CleanupTask $CleanupTask -OlderThanDays $OlderThanDays
                    $result.Bytes = [Math]::Max([long]0, [long]($before.Bytes - $after.Bytes))
                }
            } else {
                foreach ($f in $before.Items) {
                    try {
                        $f.Attributes = [IO.FileAttributes]::Normal
                        $f.Delete()
                    } catch {
                        $result.Failed++
                        $result.Bytes -= $f.Length
                    }
                }
                & $CleanupTask['Targets'] |
                    ForEach-Object { Get-Item -Path $_ -Force -ErrorAction SilentlyContinue } |
                    Where-Object { $_.PSIsContainer -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                    ForEach-Object { Remove-EmptyDirectory -Path $_.FullName }
            }
        } finally {
            if ($CleanupTask['PostAction']) { & $CleanupTask['PostAction'] }
        }

        $result.Status = if ($result.Failed) { 'Completed with errors' } else { 'Completed' }
        Write-Log ('{0}: freed {1}; {2} file(s) could not be removed.' -f $CleanupTask.Name, (Format-Size $result.Bytes), $result.Failed)
    } catch {
        $result.Status = 'Failed'
        $result.Bytes = 0
        Write-Log "$($CleanupTask.Name): $($_.Exception.Message)" -Level ERROR
    } finally {
        if ($CleanupTask['Teardown']) {
            try { & $CleanupTask['Teardown'] } catch { Write-Log "$($CleanupTask.Name): teardown failed: $($_.Exception.Message)" -Level WARN }
        }
    }
    return $result
}

function Invoke-Cleanup {
    param(
        [hashtable[]]$Tasks,
        [int]$OlderThanDays,
        [switch]$Simulate,
        [switch]$AnalyzeOnly,
        [scriptblock]$OnTaskComplete
    )
    $mode = if ($AnalyzeOnly) { 'Analyze' } elseif ($Simulate) { 'Simulate' } else { 'Clean' }
    Write-Log ('Starting run. Mode: {0}; Tasks: {1}; OlderThanDays: {2}; Elevated: {3}' -f
        $mode, ($Tasks.Id -join ', '), $OlderThanDays, $script:IsAdmin)
    $freeBefore = Get-FreeSpace

    $results = foreach ($t in $Tasks) {
        $r = Invoke-CleanupTask -CleanupTask $t -OlderThanDays $OlderThanDays -Simulate:$Simulate -AnalyzeOnly:$AnalyzeOnly
        if ($OnTaskComplete) { & $OnTaskComplete $r }
        $r
    }

    $total = [long]($results | Measure-Object -Property Bytes -Sum).Sum
    if ($mode -eq 'Clean') {
        Write-Log ('Run complete. Freed {0} (drive free space change: {1}).' -f
            (Format-Size $total), (Format-Size ((Get-FreeSpace) - $freeBefore)))
    } else {
        Write-Log ('Run complete. Total reclaimable: {0}.' -f (Format-Size $total))
    }
    $results
}

#region Orphaned apps engine

function Expand-UserPath {
    # ProfilePath re-targets per-user variables when evaluating another user's registry entries.
    param([string]$Value, [string]$ProfilePath)
    if ($ProfilePath) {
        $p = $ProfilePath -replace '\$', '$$$$'
        $Value = $Value -replace '%USERPROFILE%', $p -replace '%LOCALAPPDATA%', "$p\AppData\Local" -replace '%APPDATA%', "$p\AppData\Roaming"
    }
    [Environment]::ExpandEnvironmentVariables($Value)
}

function Get-CommandPath {
    # Extracts a rooted executable path from an UninstallString/DisplayIcon/ImagePath-style command line.
    param([string]$CommandLine, [string]$ProfilePath)
    if (-not $CommandLine) { return $null }
    $cmd = (Expand-UserPath -Value $CommandLine.Trim() -ProfilePath $ProfilePath) -replace '^\\\?\?\\', ''
    $path = if ($cmd.StartsWith('"')) { $cmd.Substring(1).Split('"')[0] }
            elseif ($cmd -match '^(.+?\.(exe|cmd|bat|dll|sys))(\s|,|$)') { $Matches[1] }
            else { $cmd.Split(' ')[0] }
    try { if ([IO.Path]::IsPathRooted($path)) { return $path } } catch { }
    $null
}

function Get-MsiProductState {
    # -1 = unknown product, 2 = absent, 5 = installed. Errors are treated as installed to stay safe.
    param($Installer, [string]$ProductCode)
    try {
        [int]$Installer.GetType().InvokeMember('ProductState', [Reflection.BindingFlags]::GetProperty, $null, $Installer, @($ProductCode))
    } catch { 5 }
}

function Get-MsiInstalledProductCode {
    # Product codes registered for every user and context; returns $null if they cannot be enumerated.
    param($Installer)
    $flags = [Reflection.BindingFlags]::GetProperty
    $codes = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    try {
        # Contexts 7 = per-user managed + per-user unmanaged + machine. 's-1-1-0' = all users (requires admin).
        $userSid = if ($script:IsAdmin) { 's-1-1-0' } else { '' }
        $products = $Installer.GetType().InvokeMember('ProductsEx', $flags, $null, $Installer, @('', $userSid, 7))
        $count = [int]$products.GetType().InvokeMember('Count', $flags, $null, $products, $null)
        for ($i = 0; $i -lt $count; $i++) {
            $p = $products.GetType().InvokeMember('Item', $flags, $null, $products, @($i))
            [void]$codes.Add([string]$p.GetType().InvokeMember('ProductCode', $flags, $null, $p, $null))
        }
    } catch {
        Write-Log "Orphaned apps: could not enumerate Windows Installer products ($($_.Exception.Message)); falling back to per-product checks." -Level WARN
        return $null
    }
    if (-not $codes.Count) { return $null }
    , $codes
}

function Get-FolderStats {
    param([string]$Path)
    $bytes = [long]0
    $count = 0
    $last = [datetime]::MinValue
    $binaries = $false
    foreach ($f in Get-FilesSafe -Path $Path) {
        $bytes += $f.Length
        $count++
        if ($f.LastWriteTime -gt $last) { $last = $f.LastWriteTime }
        if (-not $binaries -and $f.Extension -in '.exe', '.dll', '.sys') { $binaries = $true }
    }
    if (-not $count) { $last = (Get-Item -LiteralPath $Path -Force).LastWriteTime }
    @{ Bytes = $bytes; Files = $count; LastWrite = $last; HasBinaries = $binaries }
}

function Get-OrphanExclusionPath {
    Join-Path $env:ProgramData 'EPC\OrphanExclusions.txt'
}

function Get-OrphanExclusion {
    $set = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $file = Get-OrphanExclusionPath
    if (Test-Path -LiteralPath $file) {
        foreach ($line in Get-Content -LiteralPath $file) { if ($line.Trim()) { [void]$set.Add($line.Trim()) } }
    }
    , $set
}

function Add-OrphanExclusion {
    param($Item)
    $file = Get-OrphanExclusionPath
    $dir = Split-Path -Parent $file
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force -WhatIf:$false -ErrorAction Stop | Out-Null }
    Add-Content -LiteralPath $file -Value "$($Item.Type)|$($Item.Path)" -WhatIf:$false -ErrorAction Stop
}

function Test-SafeOrphanFolder {
    # Only folders below Program Files, ProgramData or user AppData, never system, shared-vendor or user-data ones.
    param([string]$Path)
    $protected = '^(Common Files|Microsoft[^\\]*|Windows[^\\]*|WindowsApps|ModifiableWindowsApps|Internet Explorer|Uninstall Information|' +
        'Reference Assemblies|MSBuild|dotnet|PowerShell|Package Cache|Packages|Temp|Programs|regid\.[^\\]*|USOPrivate|USOShared|ssh|' +
        'Intel|NVIDIA[^\\]*|AMD|Realtek|Dell|HP|Lenovo|VMware|EPC|Comms|ConnectedDevicesPlatform|D3DSCache|CrashDumps|Publishers|' +
        'Application Data|Desktop|Documents|Start Menu|Templates|History|IsolatedStorage|VirtualStore|PeerDistRepub|SoftwareDistribution|' +
        'OneDrive|Mozilla|Google|Apple[^\\]*|Adobe|Oracle|Sun|Java|NuGet|npm|npm-cache|pip|Docker)(\\|$)'
    try { $full = [IO.Path]::GetFullPath($Path).TrimEnd('\') } catch { return $false }
    $roots = @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:ProgramData) +
        @(Get-UserProfilePath | ForEach-Object { Join-Path $_ 'AppData\Local'; Join-Path $_ 'AppData\Roaming' })
    foreach ($root in $roots) {
        if (-not $root) { continue }
        $root = $root.TrimEnd('\')
        if ($full.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) {
            return $full.Substring($root.Length + 1) -notmatch $protected
        }
    }
    $false
}

function Find-OrphanedApp {
    $normalize = { param($s) ("$s" -replace '[^a-zA-Z0-9]', '').ToLowerInvariant() }
    $knownDirs = [Collections.Generic.List[string]]::new()
    $knownNames = [Collections.Generic.List[string]]::new()
    $leftovers = [Collections.Generic.List[object]]::new()
    $findings = [Collections.Generic.List[object]]::new()
    $excluded = Get-OrphanExclusion
    $counter = @{ Ignored = 0 }

    $addFinding = {
        param([string]$Type, [string]$Name, [string]$Path, [string]$Reason, [long]$Bytes, [string]$Confidence, [bool]$RequiresAdmin)
        if ($excluded.Contains("$Type|$Path")) { $counter.Ignored++; return }
        $findings.Add([pscustomobject]@{
            Id = [guid]::NewGuid().ToString(); Type = $Type; Name = $Name; Path = $Path; Reason = $Reason
            Bytes = $Bytes; Confidence = $Confidence; RequiresAdmin = $RequiresAdmin
        })
    }
    $addKnown = {
        param([string]$Path)
        if (-not $Path) { return }
        try { $knownDirs.Add($(if (Test-Path -LiteralPath $Path -PathType Container) { $Path } else { Split-Path -Parent $Path })) } catch { }
    }
    $evidence = {
        param($Stats)
        '{0} file(s), last modified {1:yyyy-MM-dd}{2}.' -f $Stats.Files, $Stats.LastWrite, $(if ($Stats.HasBinaries) { ', contains programs' } else { '' })
    }

    # Other users' entries must resolve %LOCALAPPDATA% etc. against their own profile.
    $profiles = @{}
    Get-ChildItem -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' -ErrorAction SilentlyContinue | ForEach-Object {
        $profiles[$_.PSChildName] = [Environment]::ExpandEnvironmentVariables([string]$_.GetValue('ProfileImagePath'))
    }
    $currentSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    $uninstallSubKey = 'Software\Microsoft\Windows\CurrentVersion\Uninstall'
    $roots = [Collections.Generic.List[string]]@(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
        "HKCU:\$uninstallSubKey"
    )
    Get-ChildItem -Path 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue |
        Where-Object { $_.PSChildName -match '^S-1-5-21-[\d-]+$' -and $_.PSChildName -ne $currentSid } |
        ForEach-Object { $roots.Add("Registry::HKEY_USERS\$($_.PSChildName)\$uninstallSubKey") }

    Write-Log 'Orphaned apps: reading Windows Installer product registrations for all users...'
    $msi = try { New-Object -ComObject WindowsInstaller.Installer } catch { $null }
    $msiCodes = if ($msi) { Get-MsiInstalledProductCode -Installer $msi } else { $null }

    Write-Log "Orphaned apps: scanning uninstall entries in $($roots.Count) registry location(s)..."
    foreach ($key in Get-ChildItem -Path $roots -ErrorAction SilentlyContinue) {
        try {
            $name = [string]$key.GetValue('DisplayName')
            if (-not $name -or $key.GetValue('ParentKeyName')) { continue }
            $profilePath = $null
            $owner = ''
            if ($key.Name -match '^HKEY_USERS\\(S-[^\\]+)\\' -and $profiles.ContainsKey($Matches[1])) {
                $profilePath = $profiles[$Matches[1]]
                $owner = " (installed for user $(Split-Path -Leaf $profilePath))"
            }
            $uninstall = [string]$key.GetValue('UninstallString')
            $uninstallExe = Get-CommandPath -CommandLine $uninstall -ProfilePath $profilePath
            $location = (Expand-UserPath -Value ([string]$key.GetValue('InstallLocation')) -ProfilePath $profilePath).Trim().Trim('"')
            $icon = Get-CommandPath -CommandLine ([string]$key.GetValue('DisplayIcon') -replace ',\s*-?\d+$', '') -ProfilePath $profilePath

            $reasons = [Collections.Generic.List[string]]::new()
            $score = 0
            $isMsi = $key.GetValue('WindowsInstaller') -eq 1 -or $uninstall -match 'msiexec'
            if ($isMsi -and $key.PSChildName -match '^\{[0-9A-Fa-f-]{36}\}$') {
                $msiMissing = if ($null -ne $msiCodes) { -not $msiCodes.Contains($key.PSChildName) }
                              elseif ($msi) { (Get-MsiProductState -Installer $msi -ProductCode $key.PSChildName) -in -1, 2 }
                              else { $false }
                if ($msiMissing) {
                    $reasons.Add('Windows Installer no longer recognises this product')
                    $score += 2
                }
            } elseif ($uninstallExe -and -not (Test-Path -LiteralPath $uninstallExe)) {
                $reasons.Add("Uninstaller missing: $uninstallExe")
                $score += 2
            }
            if ($location -and -not (Test-Path -LiteralPath $location)) {
                $reasons.Add("Install folder missing: $location")
                $score += 1
            }

            if ($score -lt 2) {
                # Likely still installed: its folders and names stop related folders from being flagged.
                & $addKnown $location
                & $addKnown $uninstallExe
                & $addKnown $icon
                $knownNames.Add((& $normalize $name))
                $knownNames.Add((& $normalize $key.GetValue('Publisher')))
                if ($score -eq 0) { continue }
            }

            & $addFinding -Type 'Registry' -Name $name -Path $key.Name -Reason (($reasons -join '; ') + $owner) -Bytes 0 `
                -Confidence $(if ($score -ge 3) { 'High' } elseif ($score -ge 2) { 'Medium' } else { 'Low' }) `
                -RequiresAdmin ($key.Name -notlike 'HKEY_CURRENT_USER\*')
            if ($score -ge 2 -and $location -and (Test-Path -LiteralPath $location -PathType Container) -and (Test-SafeOrphanFolder -Path $location)) {
                $leftovers.Add(@{ Path = $location; Name = $name })
            }
        } catch {
            Write-Log "Orphaned apps: could not evaluate $($key.Name): $($_.Exception.Message)" -Level WARN
        }
    }

    Write-Log 'Orphaned apps: collecting references from services, drivers, scheduled tasks, startup entries, shortcuts and processes...'
    foreach ($class in 'Win32_Service', 'Win32_SystemDriver') {
        Get-CimInstance -ClassName $class -ErrorAction SilentlyContinue | ForEach-Object { & $addKnown (Get-CommandPath $_.PathName) }
    }
    Get-ScheduledTask -ErrorAction SilentlyContinue | ForEach-Object {
        foreach ($action in @($_.Actions)) {
            if ($action.PSObject.Properties['Execute']) { & $addKnown (Get-CommandPath ([string]$action.Execute)) }
        }
    }
    $runKeys = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
        'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
    ) + @($roots | Where-Object { $_ -like 'Registry::HKEY_USERS*' } | ForEach-Object { $_ -replace 'Uninstall$', 'Run' })
    foreach ($rk in $runKeys) {
        $k = Get-Item -LiteralPath $rk -ErrorAction SilentlyContinue
        if ($k) { foreach ($v in $k.GetValueNames()) { & $addKnown (Get-CommandPath ([string]$k.GetValue($v))) } }
    }
    $shell = try { New-Object -ComObject WScript.Shell } catch { $null }
    if ($shell) {
        $linkRoots = @("$env:ProgramData\Microsoft\Windows\Start Menu", "$env:PUBLIC\Desktop") +
            @(Get-UserProfilePath | ForEach-Object { Join-Path $_ 'AppData\Roaming\Microsoft\Windows\Start Menu'; Join-Path $_ 'Desktop' })
        foreach ($lr in $linkRoots) {
            Get-ChildItem -LiteralPath $lr -Filter '*.lnk' -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object {
                try { & $addKnown ($shell.CreateShortcut($_.FullName).TargetPath) } catch { }
            }
        }
    }
    Get-Process -ErrorAction SilentlyContinue | ForEach-Object { try { & $addKnown $_.Path } catch { } }

    $known = @($knownDirs | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') + '\' })
    $names = @($knownNames | Where-Object { $_.Length -ge 4 })
    $isReferenced = {
        param([string]$Folder)
        $prefix = $Folder.TrimEnd('\') + '\'
        [bool]($known | Where-Object { $_.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1)
    }
    $isOwnProfile = { param([string]$Path) $Path.StartsWith("$env:USERPROFILE\", [StringComparison]::OrdinalIgnoreCase) }

    $reported = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($l in $leftovers) {
        if ((& $isReferenced $l.Path) -or -not $reported.Add($l.Path.TrimEnd('\'))) { continue }
        $stats = Get-FolderStats -Path $l.Path
        & $addFinding -Type 'Folder' -Name (Split-Path -Leaf $l.Path) -Path $l.Path -Bytes $stats.Bytes -Confidence 'Medium' `
            -Reason ("Leftover install folder of orphaned entry '$($l.Name)'. " + (& $evidence $stats)) `
            -RequiresAdmin (-not (& $isOwnProfile $l.Path))
    }

    Write-Log 'Orphaned apps: checking Program Files, ProgramData and user AppData for unreferenced folders...'
    # AppData/ProgramData hold settings for apps that may be reinstalled, so they must be stale for longer.
    $scanRoots = @(
        @{ Path = $env:ProgramFiles; MinAgeDays = 30; Admin = $true }
        @{ Path = ${env:ProgramFiles(x86)}; MinAgeDays = 30; Admin = $true }
        @{ Path = $env:ProgramData; MinAgeDays = 180; Admin = $true }
    ) + @(Get-UserProfilePath | ForEach-Object {
        $admin = -not (& $isOwnProfile "$_\")
        @{ Path = Join-Path $_ 'AppData\Local'; MinAgeDays = 180; Admin = $admin }
        @{ Path = Join-Path $_ 'AppData\Roaming'; MinAgeDays = 180; Admin = $admin }
    })
    $seenRoots = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($sr in $scanRoots) {
        if (-not $sr.Path -or -not $seenRoots.Add($sr.Path)) { continue }
        foreach ($dir in Get-ChildItem -LiteralPath $sr.Path -Directory -Force -ErrorAction SilentlyContinue) {
            if ($dir.Attributes -band [IO.FileAttributes]::ReparsePoint) { continue }
            if ($reported.Contains($dir.FullName) -or -not (Test-SafeOrphanFolder -Path $dir.FullName)) { continue }
            if (& $isReferenced $dir.FullName) { continue }
            $n = & $normalize $dir.Name
            if ($n.Length -lt 3) { continue }
            if ($names | Where-Object { $_.Contains($n) -or $n.Contains($_) } | Select-Object -First 1) { continue }

            $stats = Get-FolderStats -Path $dir.FullName
            $age = ((Get-Date) - $stats.LastWrite).TotalDays
            if ($age -lt $sr.MinAgeDays) { continue }
            $confidence = if ($stats.Files -eq 0 -or ($age -ge 365 -and -not $stats.HasBinaries)) { 'Medium' } else { 'Low' }
            & $addFinding -Type 'Folder' -Name $dir.Name -Path $dir.FullName -Bytes $stats.Bytes -Confidence $confidence `
                -Reason ('Not referenced by any installed app, service, driver, scheduled task, startup entry, shortcut or process. ' + (& $evidence $stats)) `
                -RequiresAdmin $sr.Admin
        }
    }

    Write-Log ("Orphaned apps: scan complete, {0} possible orphan(s) found, {1} ignored." -f $findings.Count, $counter.Ignored)
    $findings
}

function Remove-OrphanedItem {
    param([object[]]$Items, [string]$BackupDir)
    Add-Type -AssemblyName Microsoft.VisualBasic
    foreach ($item in $Items) {
        $status = 'Removed'
        try {
            if ($item.Type -eq 'Registry') {
                if ($item.Path -notmatch '\\Microsoft\\Windows\\CurrentVersion\\Uninstall\\[^\\]+$') { throw 'Not an uninstall entry; not removed.' }
                if (-not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Path $BackupDir -Force -WhatIf:$false | Out-Null }
                $file = Join-Path $BackupDir ('{0}_{1}.reg' -f ($item.Name -replace '[^\w\.-]', '_'), $item.Id.Substring(0, 8))
                & reg.exe export $item.Path $file /y 2>&1 | Out-Null
                if ($LASTEXITCODE -ne 0) { throw "Backup failed (reg export exit code $LASTEXITCODE); entry not removed." }
                Remove-Item -LiteralPath "Registry::$($item.Path)" -Recurse -Force -WhatIf:$false -ErrorAction Stop
                Write-Log "Orphaned apps: removed registry entry '$($item.Name)' ($($item.Path)). Backup: $file"
            } else {
                if (-not (Test-SafeOrphanFolder -Path $item.Path)) { throw 'Folder failed the safety check; not removed.' }
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteDirectory($item.Path,
                    [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs, [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
                Write-Log "Orphaned apps: moved folder '$($item.Path)' to the Recycle Bin."
            }
        } catch {
            $status = 'Failed'
            Write-Log "Orphaned apps: could not remove '$($item.Name)': $($_.Exception.Message)" -Level ERROR
        }
        [pscustomobject]@{ Id = $item.Id; Status = $status }
    }
}

#endregion

$script:EngineFunctions = @(
    'Write-Log', 'Format-Size', 'Get-FreeSpace', 'Get-UserProfilePath', 'Get-FilesSafe', 'Remove-EmptyDirectory',
    'Get-CleanupTaskDefinition', 'Get-TaskFiles', 'Measure-CleanupTask', 'Invoke-Dism', 'Get-CcmCacheElement',
    'Invoke-CleanupTask', 'Invoke-Cleanup',
    'Expand-UserPath', 'Get-CommandPath', 'Get-MsiProductState', 'Get-MsiInstalledProductCode', 'Get-FolderStats',
    'Get-OrphanExclusionPath', 'Get-OrphanExclusion', 'Test-SafeOrphanFolder', 'Find-OrphanedApp', 'Remove-OrphanedItem'
)

function Start-EngineJob {
    # Runs a script in its own runspace (with the engine functions loaded) so the GUI thread stays responsive.
    param([scriptblock]$Script, [object[]]$Arguments = @(), [switch]$Sta)

    $iss = [Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    foreach ($name in $script:EngineFunctions) {
        $iss.Commands.Add([Management.Automation.Runspaces.SessionStateFunctionEntry]::new(
            $name, (Get-Item -Path "function:$name").Definition))
    }
    foreach ($var in 'IsAdmin', 'LogFile', 'LogQueue', 'ResultQueue') {
        $iss.Variables.Add([Management.Automation.Runspaces.SessionStateVariableEntry]::new(
            $var, (Get-Variable -Name $var -Scope Script -ValueOnly), $null))
    }

    $runspace = [runspacefactory]::CreateRunspace($iss)
    if ($Sta) { $runspace.ApartmentState = 'STA' }
    $runspace.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $runspace
    [void]$ps.AddScript($Script.ToString())
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    @{ PowerShell = $ps; Runspace = $runspace; Handle = $ps.BeginInvoke() }
}

function Receive-EngineJob {
    param([hashtable]$Job)
    try {
        $Job.PowerShell.EndInvoke($Job.Handle)
    } catch {
        Write-Log "Background job failed: $($_.Exception.GetBaseException().Message)" -Level ERROR
    } finally {
        foreach ($err in $Job.PowerShell.Streams.Error) { Write-Log "$err" -Level ERROR }
        $Job.PowerShell.Dispose()
        $Job.Runspace.Dispose()
    }
}

function Start-CleanupJob {
    param([string[]]$TaskIds, [int]$OlderThanDays, [bool]$Simulate, [bool]$AnalyzeOnly)
    $worker = {
        param($TaskIds, $OlderThanDays, $Simulate, $AnalyzeOnly)
        Set-StrictMode -Version Latest
        $tasks = @(Get-CleanupTaskDefinition | Where-Object { $_.Id -in $TaskIds })
        Invoke-Cleanup -Tasks $tasks -OlderThanDays $OlderThanDays -Simulate:$Simulate -AnalyzeOnly:$AnalyzeOnly -OnTaskComplete {
            param($r)
            $ResultQueue.Enqueue($r)
        } | Out-Null
    }
    Start-EngineJob -Script $worker -Arguments @([string[]]$TaskIds, $OlderThanDays, $Simulate, $AnalyzeOnly)
}

#endregion

#region GUI

$script:StylesXaml = @'
<ResourceDictionary>
    <SolidColorBrush x:Key="AccentBrush" Color="#2563EB"/>
    <SolidColorBrush x:Key="AccentHoverBrush" Color="#1D4ED8"/>
    <SolidColorBrush x:Key="DangerBrush" Color="#DC2626"/>
    <SolidColorBrush x:Key="DangerHoverBrush" Color="#B91C1C"/>
    <SolidColorBrush x:Key="TextBrush" Color="#111827"/>
    <SolidColorBrush x:Key="MutedBrush" Color="#6B7280"/>
    <SolidColorBrush x:Key="LineBrush" Color="#E5E7EB"/>
    <FontFamily x:Key="IconFont">Segoe Fluent Icons, Segoe MDL2 Assets</FontFamily>

    <!-- Tag holds the hover background so each variant only needs setters. -->
    <Style x:Key="PrimaryButton" TargetType="Button">
        <Setter Property="Foreground" Value="White"/>
        <Setter Property="Background" Value="{StaticResource AccentBrush}"/>
        <Setter Property="Tag" Value="{StaticResource AccentHoverBrush}"/>
        <Setter Property="BorderBrush" Value="Transparent"/>
        <Setter Property="BorderThickness" Value="1"/>
        <Setter Property="Padding" Value="16,8"/>
        <Setter Property="FontWeight" Value="SemiBold"/>
        <Setter Property="Cursor" Value="Hand"/>
        <Setter Property="Template">
            <Setter.Value>
                <ControlTemplate TargetType="Button">
                    <Border x:Name="bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                            BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="6" Padding="{TemplateBinding Padding}">
                        <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True">
                            <Setter TargetName="bd" Property="Background" Value="{Binding Tag, RelativeSource={RelativeSource TemplatedParent}}"/>
                        </Trigger>
                        <Trigger Property="IsPressed" Value="True">
                            <Setter TargetName="bd" Property="Opacity" Value="0.85"/>
                        </Trigger>
                        <Trigger Property="IsEnabled" Value="False">
                            <Setter Property="Opacity" Value="0.45"/>
                        </Trigger>
                    </ControlTemplate.Triggers>
                </ControlTemplate>
            </Setter.Value>
        </Setter>
    </Style>
    <Style x:Key="DangerButton" TargetType="Button" BasedOn="{StaticResource PrimaryButton}">
        <Setter Property="Background" Value="{StaticResource DangerBrush}"/>
        <Setter Property="Tag" Value="{StaticResource DangerHoverBrush}"/>
    </Style>
    <Style x:Key="SecondaryButton" TargetType="Button" BasedOn="{StaticResource PrimaryButton}">
        <Setter Property="Foreground" Value="{StaticResource TextBrush}"/>
        <Setter Property="Background" Value="White"/>
        <Setter Property="BorderBrush" Value="#D1D5DB"/>
        <Setter Property="Tag" Value="#F3F4F6"/>
    </Style>
    <Style x:Key="HeaderButton" TargetType="Button" BasedOn="{StaticResource PrimaryButton}">
        <Setter Property="Background" Value="#26FFFFFF"/>
        <Setter Property="BorderBrush" Value="#40FFFFFF"/>
        <Setter Property="Tag" Value="#40FFFFFF"/>
        <Setter Property="Padding" Value="14,6"/>
    </Style>
    <Style x:Key="LinkButton" TargetType="Button" BasedOn="{StaticResource PrimaryButton}">
        <Setter Property="Foreground" Value="{StaticResource AccentBrush}"/>
        <Setter Property="Background" Value="Transparent"/>
        <Setter Property="Tag" Value="#EFF6FF"/>
        <Setter Property="Padding" Value="10,4"/>
    </Style>

    <Style x:Key="ModernCheck" TargetType="CheckBox">
        <Setter Property="Cursor" Value="Hand"/>
        <Setter Property="Template">
            <Setter.Value>
                <ControlTemplate TargetType="CheckBox">
                    <Border x:Name="box" Width="20" Height="20" CornerRadius="5" BorderThickness="1.5" BorderBrush="#9CA3AF" Background="White">
                        <TextBlock x:Name="mark" Text="&#xE73E;" FontFamily="{StaticResource IconFont}" FontSize="12" Foreground="White"
                                   HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
                    </Border>
                    <ControlTemplate.Triggers>
                        <Trigger Property="IsMouseOver" Value="True">
                            <Setter TargetName="box" Property="BorderBrush" Value="{StaticResource AccentBrush}"/>
                        </Trigger>
                        <Trigger Property="IsChecked" Value="True">
                            <Setter TargetName="box" Property="Background" Value="{StaticResource AccentBrush}"/>
                            <Setter TargetName="box" Property="BorderBrush" Value="{StaticResource AccentBrush}"/>
                            <Setter TargetName="mark" Property="Visibility" Value="Visible"/>
                        </Trigger>
                        <Trigger Property="IsEnabled" Value="False">
                            <Setter TargetName="box" Property="Opacity" Value="0.5"/>
                        </Trigger>
                    </ControlTemplate.Triggers>
                </ControlTemplate>
            </Setter.Value>
        </Setter>
    </Style>

    <Style x:Key="ToggleSwitch" TargetType="CheckBox">
        <Setter Property="Cursor" Value="Hand"/>
        <Setter Property="Template">
            <Setter.Value>
                <ControlTemplate TargetType="CheckBox">
                    <StackPanel Orientation="Horizontal" Background="Transparent">
                        <Border x:Name="track" Width="42" Height="22" CornerRadius="11" Background="#D1D5DB">
                            <Ellipse x:Name="thumb" Width="16" Height="16" Fill="White" HorizontalAlignment="Left" Margin="3,0"/>
                        </Border>
                        <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center"/>
                    </StackPanel>
                    <ControlTemplate.Triggers>
                        <Trigger Property="IsChecked" Value="True">
                            <Setter TargetName="track" Property="Background" Value="{StaticResource AccentBrush}"/>
                            <Setter TargetName="thumb" Property="HorizontalAlignment" Value="Right"/>
                        </Trigger>
                        <Trigger Property="IsEnabled" Value="False">
                            <Setter Property="Opacity" Value="0.5"/>
                        </Trigger>
                    </ControlTemplate.Triggers>
                </ControlTemplate>
            </Setter.Value>
        </Setter>
    </Style>

    <Style x:Key="ModernProgress" TargetType="ProgressBar">
        <Setter Property="Height" Value="8"/>
        <Setter Property="Foreground" Value="{StaticResource AccentBrush}"/>
        <Setter Property="Background" Value="#E5E7EB"/>
        <Setter Property="Template">
            <Setter.Value>
                <ControlTemplate TargetType="ProgressBar">
                    <Grid>
                        <Border x:Name="PART_Track" Background="{TemplateBinding Background}" CornerRadius="4"/>
                        <Border x:Name="PART_Indicator" Background="{TemplateBinding Foreground}" CornerRadius="4" HorizontalAlignment="Left"/>
                    </Grid>
                </ControlTemplate>
            </Setter.Value>
        </Setter>
    </Style>

    <Style x:Key="Card" TargetType="Border">
        <Setter Property="Background" Value="White"/>
        <Setter Property="CornerRadius" Value="10"/>
        <Setter Property="BorderBrush" Value="{StaticResource LineBrush}"/>
        <Setter Property="BorderThickness" Value="1"/>
        <Setter Property="Padding" Value="16"/>
    </Style>
</ResourceDictionary>
'@

$script:MainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Endpoint Cleaner" Width="960" Height="820" MinWidth="800" MinHeight="720"
        WindowStartupLocation="CenterScreen" Background="#F3F5F9"
        FontFamily="Segoe UI" FontSize="13" Foreground="#111827" UseLayoutRounding="True">
    <Window.Resources>__STYLES__</Window.Resources>
    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <!-- Header -->
        <Border Grid.Row="0" Padding="24,18">
            <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                    <GradientStop Color="#1E40AF" Offset="0"/>
                    <GradientStop Color="#0F172A" Offset="1"/>
                </LinearGradientBrush>
            </Border.Background>
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Border Width="46" Height="46" CornerRadius="12" Background="#26FFFFFF">
                    <TextBlock Text="&#xEDA2;" FontFamily="{StaticResource IconFont}" FontSize="22" Foreground="White"
                               HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Border>
                <StackPanel Grid.Column="1" Margin="14,0,0,0" VerticalAlignment="Center">
                    <TextBlock Text="Endpoint Cleaner" FontSize="21" FontWeight="SemiBold" Foreground="White"/>
                    <TextBlock x:Name="TxtSubtitle" FontSize="12" Foreground="#BFDBFE" Margin="0,2,0,0"/>
                </StackPanel>
                <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                    <Border x:Name="AdminBadge" CornerRadius="13" Padding="12,5" VerticalAlignment="Center">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock x:Name="AdminIcon" Text="&#xEA18;" FontFamily="{StaticResource IconFont}" FontSize="12"
                                       VerticalAlignment="Center" Margin="0,0,6,0"/>
                            <TextBlock x:Name="AdminText" FontSize="12" FontWeight="SemiBold" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Border>
                    <Button x:Name="BtnOrphans" Style="{StaticResource HeaderButton}" Margin="10,0,0,0" ToolTip="Find apps that were removed but still appear installed">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE71D;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="Orphaned apps" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnElevate" Style="{StaticResource HeaderButton}" Margin="10,0,0,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xEA18;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="Restart as Admin" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                </StackPanel>
            </Grid>
        </Border>

        <!-- Summary cards -->
        <UniformGrid Grid.Row="1" Columns="3" Margin="16,16,16,0">
            <Border Style="{StaticResource Card}" Margin="4,0">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <Border Width="42" Height="42" CornerRadius="21" Background="#DBEAFE" VerticalAlignment="Top">
                        <TextBlock Text="&#xEDA2;" FontFamily="{StaticResource IconFont}" FontSize="18" Foreground="#2563EB"
                                   HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <StackPanel Grid.Column="1" Margin="14,0,0,0">
                        <TextBlock x:Name="DriveLabel" FontSize="12" Foreground="{StaticResource MutedBrush}"/>
                        <TextBlock x:Name="DriveFree" FontSize="20" FontWeight="SemiBold" Margin="0,2,0,0"/>
                        <ProgressBar x:Name="DriveBar" Style="{StaticResource ModernProgress}" Height="6" Maximum="100" Margin="0,8,0,6"/>
                        <TextBlock x:Name="DriveDetail" FontSize="11.5" Foreground="{StaticResource MutedBrush}"/>
                    </StackPanel>
                </Grid>
            </Border>
            <Border Style="{StaticResource Card}" Margin="4,0">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <Border Width="42" Height="42" CornerRadius="21" Background="#EDE9FE" VerticalAlignment="Top">
                        <TextBlock Text="&#xE721;" FontFamily="{StaticResource IconFont}" FontSize="18" Foreground="#7C3AED"
                                   HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <StackPanel Grid.Column="1" Margin="14,0,0,0">
                        <TextBlock Text="Reclaimable space" FontSize="12" Foreground="{StaticResource MutedBrush}"/>
                        <TextBlock x:Name="TxtReclaim" Text="&#x2014;" FontSize="20" FontWeight="SemiBold" Margin="0,2,0,0"/>
                        <TextBlock x:Name="TxtReclaimDetail" Text="Run Analyze to estimate" FontSize="11.5" Margin="0,8,0,0"
                                   Foreground="{StaticResource MutedBrush}" TextTrimming="CharacterEllipsis"/>
                    </StackPanel>
                </Grid>
            </Border>
            <Border Style="{StaticResource Card}" Margin="4,0">
                <Grid>
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <Border Width="42" Height="42" CornerRadius="21" Background="#DCFCE7" VerticalAlignment="Top">
                        <TextBlock Text="&#xE74D;" FontFamily="{StaticResource IconFont}" FontSize="18" Foreground="#16A34A"
                                   HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <StackPanel Grid.Column="1" Margin="14,0,0,0">
                        <TextBlock Text="Freed this session" FontSize="12" Foreground="{StaticResource MutedBrush}"/>
                        <TextBlock x:Name="TxtFreed" Text="0 B" FontSize="20" FontWeight="SemiBold" Margin="0,2,0,0"/>
                        <TextBlock x:Name="TxtFreedDetail" Text="No cleanup run yet" FontSize="11.5" Margin="0,8,0,0"
                                   Foreground="{StaticResource MutedBrush}" TextTrimming="CharacterEllipsis"/>
                    </StackPanel>
                </Grid>
            </Border>
        </UniformGrid>

        <!-- Tasks -->
        <Border Grid.Row="2" Style="{StaticResource Card}" Margin="20,12,20,0" Padding="16,14,6,8">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>
                <DockPanel Margin="0,0,10,10" LastChildFill="False">
                    <StackPanel DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center">
                        <TextBlock Text="Cleanup tasks" FontSize="15" FontWeight="SemiBold" VerticalAlignment="Center"/>
                        <Border Background="#EFF6FF" CornerRadius="10" Padding="8,2" Margin="10,0,0,0" VerticalAlignment="Center">
                            <TextBlock x:Name="TxtSelection" FontSize="11.5" Foreground="#1D4ED8" FontWeight="SemiBold"/>
                        </Border>
                    </StackPanel>
                    <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
                        <Button x:Name="BtnSelectAll" Style="{StaticResource LinkButton}">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE8B3;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Select all" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="BtnSelectNone" Style="{StaticResource LinkButton}" Margin="4,0,0,0">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE8E6;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Select none" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                    </StackPanel>
                </DockPanel>
                <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="0,0,10,0">
                    <StackPanel x:Name="TaskList"/>
                </ScrollViewer>
            </Grid>
        </Border>

        <!-- Options and actions -->
        <Border Grid.Row="3" Style="{StaticResource Card}" Margin="20,12,20,0">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <WrapPanel VerticalAlignment="Center">
                    <StackPanel Orientation="Horizontal" Margin="0,4,28,4">
                        <TextBlock Text="&#xE787;" FontFamily="{StaticResource IconFont}" Foreground="{StaticResource MutedBrush}"
                                   VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <TextBlock Text="Age filter" Foreground="{StaticResource MutedBrush}" VerticalAlignment="Center" Margin="0,0,10,0"/>
                        <Slider x:Name="AgeSlider" Width="160" Minimum="0" Maximum="365" IsSnapToTickEnabled="True" TickFrequency="1"
                                SmallChange="1" LargeChange="7" VerticalAlignment="Center"/>
                        <TextBlock x:Name="AgeText" Text="All files" FontWeight="SemiBold" MinWidth="130" Margin="10,0,0,0" VerticalAlignment="Center"/>
                    </StackPanel>
                    <CheckBox x:Name="ChkSimulate" Style="{StaticResource ToggleSwitch}" Content="Simulate (no files deleted)"
                              VerticalAlignment="Center" Margin="0,4"/>
                </WrapPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnLog" Style="{StaticResource SecondaryButton}" ToolTip="Open the log file">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE8A5;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="Log file" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnAnalyze" Style="{StaticResource PrimaryButton}" Margin="8,0,0,0" ToolTip="Estimate reclaimable space">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE721;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="Analyze" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnClean" Style="{StaticResource DangerButton}" Margin="8,0,0,0" ToolTip="Delete files for the selected tasks">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE74D;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock x:Name="BtnCleanText" Text="Clean" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                </StackPanel>
                <Grid Grid.Row="1" Grid.ColumnSpan="2" Margin="0,14,0,0">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="*"/>
                        <ColumnDefinition Width="2*"/>
                    </Grid.ColumnDefinitions>
                    <TextBlock x:Name="TxtStatus" Foreground="{StaticResource MutedBrush}" VerticalAlignment="Center"
                               TextTrimming="CharacterEllipsis" Margin="0,0,12,0"/>
                    <ProgressBar x:Name="Progress" Grid.Column="1" Style="{StaticResource ModernProgress}" VerticalAlignment="Center"/>
                </Grid>
            </Grid>
        </Border>

        <!-- Activity log -->
        <Grid Grid.Row="4" Margin="20,10,20,16">
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="Auto"/>
            </Grid.RowDefinitions>
            <DockPanel LastChildFill="False">
                <StackPanel DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center">
                    <TextBlock Text="&#xE81C;" FontFamily="{StaticResource IconFont}" Foreground="{StaticResource MutedBrush}"
                               VerticalAlignment="Center" Margin="0,0,8,0"/>
                    <TextBlock Text="Activity log" FontWeight="SemiBold" VerticalAlignment="Center"/>
                </StackPanel>
                <Button x:Name="BtnToggleLog" DockPanel.Dock="Right" Style="{StaticResource LinkButton}" Content="Hide"/>
            </DockPanel>
            <Border x:Name="LogPanel" Grid.Row="1" Background="#0F172A" CornerRadius="8" Padding="12,8" Margin="0,6,0,0" Height="140">
                <TextBox x:Name="TxtLog" Background="Transparent" BorderThickness="0" Foreground="#CBD5E1" CaretBrush="#CBD5E1"
                         FontFamily="Cascadia Mono, Consolas" FontSize="12" IsReadOnly="True" TextWrapping="NoWrap"
                         VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto"/>
            </Border>
        </Grid>
    </Grid>
</Window>
'@

# Row resources resolve via DynamicResource once the row is added to the main window.
$script:TaskRowXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Padding="12,10" Margin="0,0,0,8" CornerRadius="8" Background="White" BorderBrush="#E5E7EB" BorderThickness="1" Cursor="Hand">
    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="90"/>
            <ColumnDefinition Width="170"/>
        </Grid.ColumnDefinitions>
        <CheckBox x:Name="Chk" Style="{DynamicResource ModernCheck}" VerticalAlignment="Center"/>
        <StackPanel Grid.Column="1" Margin="14,0,12,0" VerticalAlignment="Center">
            <TextBlock x:Name="Title" FontWeight="SemiBold" FontSize="13.5" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="Desc" Foreground="#6B7280" FontSize="12" TextWrapping="Wrap" Margin="0,2,0,0"/>
        </StackPanel>
        <Border x:Name="AdminChip" Grid.Column="2" Background="#FEF3C7" CornerRadius="10" Padding="8,2" Margin="0,0,12,0" VerticalAlignment="Center">
            <StackPanel Orientation="Horizontal">
                <TextBlock Text="&#xEA18;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" FontSize="11" Foreground="#92400E"
                           VerticalAlignment="Center" Margin="0,0,4,0"/>
                <TextBlock Text="Admin" FontSize="11" FontWeight="SemiBold" Foreground="#92400E"/>
            </StackPanel>
        </Border>
        <TextBlock x:Name="Size" Grid.Column="3" HorizontalAlignment="Right" VerticalAlignment="Center" FontWeight="SemiBold" FontSize="13.5"/>
        <Border x:Name="Chip" Grid.Column="4" CornerRadius="10" Padding="10,3" HorizontalAlignment="Right" VerticalAlignment="Center" Visibility="Hidden">
            <TextBlock x:Name="Status" FontSize="11.5" FontWeight="SemiBold"/>
        </Border>
    </Grid>
</Border>
'@

$script:DialogXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None" AllowsTransparency="True" Background="Transparent" ResizeMode="NoResize"
        SizeToContent="Height" Width="480" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Foreground="#111827" UseLayoutRounding="True">
    <Window.Resources>__STYLES__</Window.Resources>
    <Grid Margin="20">
        <Border CornerRadius="12" Background="White">
            <Border.Effect>
                <DropShadowEffect BlurRadius="24" ShadowDepth="4" Direction="270" Opacity="0.3"/>
            </Border.Effect>
        </Border>
        <Border CornerRadius="12" Background="White" BorderBrush="#E5E7EB" BorderThickness="1">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>
                <Border x:Name="AccentBar" Height="4" VerticalAlignment="Top" CornerRadius="12,12,0,0"/>
                <Grid Margin="24,26,24,22">
                    <Grid.ColumnDefinitions>
                        <ColumnDefinition Width="Auto"/>
                        <ColumnDefinition Width="*"/>
                    </Grid.ColumnDefinitions>
                    <Border x:Name="IconCircle" Width="44" Height="44" CornerRadius="22" VerticalAlignment="Top">
                        <TextBlock x:Name="IconGlyph" FontFamily="{StaticResource IconFont}" FontSize="20"
                                   HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <StackPanel Grid.Column="1" Margin="16,0,0,0">
                        <TextBlock x:Name="TitleText" FontSize="16" FontWeight="SemiBold" TextWrapping="Wrap"/>
                        <TextBlock x:Name="MessageText" Margin="0,6,0,0" TextWrapping="Wrap" Foreground="#4B5563" LineHeight="20"/>
                    </StackPanel>
                </Grid>
                <Border Grid.Row="1" Background="#F9FAFB" CornerRadius="0,0,12,12" BorderBrush="#E5E7EB" BorderThickness="0,1,0,0" Padding="16,12">
                    <StackPanel x:Name="ButtonPanel" Orientation="Horizontal" HorizontalAlignment="Right"/>
                </Border>
            </Grid>
        </Border>
    </Grid>
</Window>
'@

function ConvertTo-Brush {
    param([string]$Color)
    [Windows.Media.BrushConverter]::new().ConvertFromString($Color)
}

function New-XamlView {
    # Returns the parsed root element plus a map of every x:Name element.
    param([string]$Xaml)
    $Xaml = $Xaml.Replace('__STYLES__', $script:StylesXaml)
    $root = [Windows.Markup.XamlReader]::Parse($Xaml)
    $names = @{}
    foreach ($m in [regex]::Matches($Xaml, 'x:Name="(\w+)"')) {
        $names[$m.Groups[1].Value] = $root.FindName($m.Groups[1].Value)
    }
    @{ Root = $root; Ui = $names }
}

function Show-ModernDialog {
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('Info', 'Warning', 'Error', 'Success', 'Question')][string]$Type = 'Info',
        [string[]]$Buttons = @('OK'),
        [string]$PrimaryButton = $Buttons[-1],
        [switch]$Danger,
        [Windows.Window]$Owner
    )
    $icons = @{
        Info     = @(0xE946, '#2563EB', '#DBEAFE')
        Warning  = @(0xE7BA, '#D97706', '#FEF3C7')
        Error    = @(0xEA39, '#DC2626', '#FEE2E2')
        Success  = @(0xE930, '#16A34A', '#DCFCE7')
        Question = @(0xE9CE, '#2563EB', '#DBEAFE')
    }
    $view = New-XamlView $script:DialogXaml
    $dlg = $view.Root
    $dui = $view.Ui
    $icon = $icons[$Type]

    $dlg.Title = $Title
    $dui.TitleText.Text = $Title
    $dui.MessageText.Text = $Message
    $dui.IconGlyph.Text = [string][char]$icon[0]
    $dui.IconGlyph.Foreground = ConvertTo-Brush $icon[1]
    $dui.AccentBar.Background = ConvertTo-Brush $icon[1]
    $dui.IconCircle.Background = ConvertTo-Brush $icon[2]
    if ($Owner -and $Owner.IsVisible) { $dlg.Owner = $Owner } else { $dlg.WindowStartupLocation = 'CenterScreen' }

    $dlg.Tag = $Buttons[0]
    foreach ($label in $Buttons) {
        $isPrimary = $label -eq $PrimaryButton
        $styleKey = if (-not $isPrimary) { 'SecondaryButton' } elseif ($Danger) { 'DangerButton' } else { 'PrimaryButton' }
        $btn = [Windows.Controls.Button]::new()
        $btn.Content = $label
        $btn.MinWidth = 96
        $btn.Margin = [Windows.Thickness]::new(8, 0, 0, 0)
        $btn.Style = $dlg.FindResource($styleKey)
        $btn.IsDefault = $isPrimary
        $btn.IsCancel = $label -eq $Buttons[0]
        $btn.Add_Click({
            param($s)
            $w = [Windows.Window]::GetWindow($s)
            $w.Tag = $s.Content
            $w.Close()
        })
        [void]$dui.ButtonPanel.Children.Add($btn)
    }
    $dlg.Add_MouseLeftButtonDown({ param($s) $s.DragMove() })
    [void]$dlg.ShowDialog()
    [string]$dlg.Tag
}

function Set-TaskRowStatus {
    param([hashtable]$Row, [string]$Status)
    $palette = @{
        'Pending'               = '#F3F4F6', '#4B5563'
        'Working...'            = '#DBEAFE', '#1E40AF'
        'Analyzed'              = '#EDE9FE', '#5B21B6'
        'Simulated'             = '#EDE9FE', '#5B21B6'
        'Completed'             = '#DCFCE7', '#166534'
        'Completed with errors' = '#FEF3C7', '#92400E'
        'Failed'                = '#FEE2E2', '#991B1B'
        'Not run'               = '#FEE2E2', '#991B1B'
        'Removing...'           = '#DBEAFE', '#1E40AF'
        'Removed'               = '#DCFCE7', '#166534'
    }
    $colors = if ($palette.ContainsKey($Status)) { $palette[$Status] } else { @('#F3F4F6', '#374151') }
    $Row.Chip.Background = ConvertTo-Brush $colors[0]
    $Row.StatusText.Foreground = ConvertTo-Brush $colors[1]
    $Row.StatusText.Text = $Status
    $Row.Chip.Visibility = 'Visible'
}

$script:OrphanXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Orphaned apps" Width="960" Height="700" MinWidth="780" MinHeight="540"
        WindowStartupLocation="CenterOwner" ShowInTaskbar="False" Background="#F3F5F9"
        FontFamily="Segoe UI" FontSize="13" Foreground="#111827" UseLayoutRounding="True">
    <Window.Resources>__STYLES__</Window.Resources>
    <Grid>
        <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="*"/>
            <RowDefinition Height="Auto"/>
        </Grid.RowDefinitions>

        <Border Grid.Row="0" Padding="24,16">
            <Border.Background>
                <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                    <GradientStop Color="#5B21B6" Offset="0"/>
                    <GradientStop Color="#0F172A" Offset="1"/>
                </LinearGradientBrush>
            </Border.Background>
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <Border Width="42" Height="42" CornerRadius="10" Background="#26FFFFFF">
                    <TextBlock Text="&#xE71D;" FontFamily="{StaticResource IconFont}" FontSize="20" Foreground="White"
                               HorizontalAlignment="Center" VerticalAlignment="Center"/>
                </Border>
                <StackPanel Grid.Column="1" Margin="14,0,0,0" VerticalAlignment="Center">
                    <TextBlock Text="Orphaned apps" FontSize="18" FontWeight="SemiBold" Foreground="White"/>
                    <TextBlock Text="Uninstall entries and folders left behind by apps that are no longer installed"
                               FontSize="12" Foreground="#DDD6FE" Margin="0,2,0,0"/>
                </StackPanel>
                <Button x:Name="BtnScan" Grid.Column="2" Style="{StaticResource HeaderButton}" VerticalAlignment="Center">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock Text="&#xE72C;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                        <TextBlock Text="Rescan" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
            </Grid>
        </Border>

        <Border Grid.Row="1" Margin="20,16,20,0" Padding="14,10" CornerRadius="8" Background="#FFFBEB" BorderBrush="#FDE68A" BorderThickness="1">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                </Grid.ColumnDefinitions>
                <TextBlock Text="&#xE946;" FontFamily="{StaticResource IconFont}" Foreground="#B45309" Margin="0,2,10,0" VerticalAlignment="Top"/>
                <TextBlock x:Name="InfoText" Grid.Column="1" TextWrapping="Wrap" Foreground="#92400E" FontSize="12.5"/>
            </Grid>
        </Border>

        <Border Grid.Row="2" Style="{StaticResource Card}" Margin="20,12,20,0" Padding="16,14,6,8">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                </Grid.RowDefinitions>
                <DockPanel Margin="0,0,10,10" LastChildFill="False">
                    <StackPanel DockPanel.Dock="Left" Orientation="Horizontal" VerticalAlignment="Center">
                        <TextBlock Text="Findings" FontSize="15" FontWeight="SemiBold" VerticalAlignment="Center"/>
                        <Border Background="#F5F3FF" CornerRadius="10" Padding="8,2" Margin="10,0,0,0" VerticalAlignment="Center">
                            <TextBlock x:Name="TxtSummary" FontSize="11.5" Foreground="#5B21B6" FontWeight="SemiBold"/>
                        </Border>
                    </StackPanel>
                    <StackPanel DockPanel.Dock="Right" Orientation="Horizontal">
                        <Button x:Name="BtnResetIgnored" Style="{StaticResource LinkButton}" Margin="0,0,4,0" ToolTip="Show previously ignored items again">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE7A7;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Reset ignore list" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="BtnSelectHigh" Style="{StaticResource LinkButton}">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE8B3;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Select high confidence" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                        <Button x:Name="BtnSelectNone" Style="{StaticResource LinkButton}" Margin="4,0,0,0">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="&#xE8E6;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,6,0"/>
                                <TextBlock Text="Select none" VerticalAlignment="Center"/>
                            </StackPanel>
                        </Button>
                    </StackPanel>
                </DockPanel>
                <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Padding="0,0,10,0">
                    <StackPanel x:Name="OrphanList"/>
                </ScrollViewer>
                <StackPanel x:Name="EmptyState" Grid.Row="1" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed">
                    <Border Width="56" Height="56" CornerRadius="28" Background="#DCFCE7" HorizontalAlignment="Center">
                        <TextBlock Text="&#xE930;" FontFamily="{StaticResource IconFont}" FontSize="26" Foreground="#16A34A"
                                   HorizontalAlignment="Center" VerticalAlignment="Center"/>
                    </Border>
                    <TextBlock Text="No orphaned apps found" FontSize="15" FontWeight="SemiBold" Margin="0,12,0,0" HorizontalAlignment="Center"/>
                    <TextBlock Text="Every uninstall entry checked out." Foreground="{StaticResource MutedBrush}" HorizontalAlignment="Center"/>
                </StackPanel>
            </Grid>
        </Border>

        <Border Grid.Row="3" Style="{StaticResource Card}" Margin="20,12,20,16">
            <Grid>
                <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="Auto"/>
                </Grid.ColumnDefinitions>
                <StackPanel VerticalAlignment="Center" Margin="0,0,24,0">
                    <TextBlock x:Name="TxtStatus" Foreground="{StaticResource MutedBrush}" TextTrimming="CharacterEllipsis"/>
                    <ProgressBar x:Name="Busy" IsIndeterminate="True" Height="4" Margin="0,8,0,0" BorderThickness="0"
                                 Foreground="{StaticResource AccentBrush}" Background="#E5E7EB" Visibility="Collapsed"/>
                </StackPanel>
                <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                    <Button x:Name="BtnBackups" Style="{StaticResource SecondaryButton}" ToolTip="Open the registry backup folder">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE8B7;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="Backups" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnRemove" Style="{StaticResource DangerButton}" Margin="8,0,0,0">
                        <StackPanel Orientation="Horizontal">
                            <TextBlock Text="&#xE74D;" FontFamily="{StaticResource IconFont}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <TextBlock Text="Remove selected" VerticalAlignment="Center"/>
                        </StackPanel>
                    </Button>
                    <Button x:Name="BtnClose" Style="{StaticResource SecondaryButton}" Content="Close" Margin="8,0,0,0" MinWidth="80"/>
                </StackPanel>
            </Grid>
        </Border>
    </Grid>
</Window>
'@

$script:OrphanRowXaml = @'
<Border xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Padding="12,10" Margin="0,0,0,8" CornerRadius="8" Background="White" BorderBrush="#E5E7EB" BorderThickness="1" Cursor="Hand">
    <Grid>
        <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="90"/>
            <ColumnDefinition Width="110"/>
        </Grid.ColumnDefinitions>
        <CheckBox x:Name="Chk" Style="{DynamicResource ModernCheck}" VerticalAlignment="Center"/>
        <StackPanel Grid.Column="1" Margin="14,0,12,0" VerticalAlignment="Center">
            <TextBlock x:Name="Title" FontWeight="SemiBold" FontSize="13.5" TextTrimming="CharacterEllipsis"/>
            <TextBlock x:Name="Detail" Foreground="#6B7280" FontSize="12" TextWrapping="Wrap" Margin="0,2,0,0"/>
            <TextBlock x:Name="PathText" Foreground="#9CA3AF" FontSize="11" FontFamily="Cascadia Mono, Consolas"
                       TextTrimming="CharacterEllipsis" Margin="0,3,0,0"/>
            <StackPanel Orientation="Horizontal" Margin="-8,2,0,0">
                <Button x:Name="BtnOpen" Style="{DynamicResource LinkButton}" Padding="8,2" FontSize="11.5" ToolTip="Open in Explorer or Registry Editor to review">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock Text="&#xE8A7;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" VerticalAlignment="Center" Margin="0,0,5,0"/>
                        <TextBlock Text="Open" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
                <Button x:Name="BtnIgnore" Style="{DynamicResource LinkButton}" Padding="8,2" FontSize="11.5" ToolTip="Hide this item from future scans">
                    <StackPanel Orientation="Horizontal">
                        <TextBlock Text="&#xE7BA;" FontFamily="Segoe Fluent Icons, Segoe MDL2 Assets" VerticalAlignment="Center" Margin="0,0,5,0"/>
                        <TextBlock Text="Ignore" VerticalAlignment="Center"/>
                    </StackPanel>
                </Button>
            </StackPanel>
        </StackPanel>
        <Border x:Name="TypeChip" Grid.Column="2" CornerRadius="10" Padding="8,2" Margin="0,0,6,0" VerticalAlignment="Center">
            <TextBlock x:Name="TypeText" FontSize="11" FontWeight="SemiBold"/>
        </Border>
        <Border x:Name="ConfChip" Grid.Column="3" CornerRadius="10" Padding="8,2" Margin="0,0,12,0" VerticalAlignment="Center">
            <TextBlock x:Name="ConfText" FontSize="11" FontWeight="SemiBold"/>
        </Border>
        <TextBlock x:Name="Size" Grid.Column="4" HorizontalAlignment="Right" VerticalAlignment="Center" FontWeight="SemiBold"/>
        <Border x:Name="Chip" Grid.Column="5" CornerRadius="10" Padding="10,3" HorizontalAlignment="Right" VerticalAlignment="Center" Visibility="Hidden">
            <TextBlock x:Name="Status" FontSize="11.5" FontWeight="SemiBold"/>
        </Border>
    </Grid>
</Border>
'@

function Show-OrphanedAppsDialog {
    param([Windows.Window]$Owner)

    $view = New-XamlView $script:OrphanXaml
    $dlg  = $view.Root
    $oui  = $view.Ui
    $dlg.Owner = $Owner
    $logDir = if ($script:LogFile) { Split-Path -Parent $script:LogFile } else { $env:TEMP }
    # Distinct names from Show-CleanerGui's locals, which are also visible to these handlers via dynamic scope.
    $os = @{
        Job = $null; Mode = ''; Rows = [ordered]@{}
        BackupDir = Join-Path $logDir ('OrphanBackups\{0:yyyyMMdd_HHmmss}' -f (Get-Date))
    }
    $confOrder = @{ High = 0; Medium = 1; Low = 2 }
    $chipColors = @{
        Registry = @('#DBEAFE', '#1E40AF'); Folder = @('#EDE9FE', '#5B21B6')
        High = @('#FEE2E2', '#991B1B'); Medium = @('#FEF3C7', '#92400E'); Low = @('#F3F4F6', '#374151')
    }

    $oui.InfoText.Text = 'Registry entries are exported to .reg backups before removal, and folders are moved to the Recycle Bin. ' +
        'Folders are only flagged when nothing references them (apps, services, drivers, scheduled tasks, startup entries, shortcuts, processes) ' +
        'and they have not changed recently. Use Open to review an item and Ignore to hide items you want to keep from future scans.'
    if (-not $script:IsAdmin) {
        $oui.InfoText.Text += ' Not running as administrator: machine-wide entries and Program Files folders can be reviewed but not removed.'
    }

    $setOrphanBusy = {
        param([bool]$Busy, [string]$Message)
        foreach ($c in @($oui.BtnScan, $oui.BtnRemove, $oui.BtnSelectHigh, $oui.BtnSelectNone, $oui.BtnResetIgnored)) { $c.IsEnabled = -not $Busy }
        foreach ($row in $os.Rows.Values) {
            $row.Chk.IsEnabled = $row.Allowed -and -not $Busy
            $row.Ignore.IsEnabled = -not $Busy -and -not $row.Removed
        }
        $oui.Busy.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
        if ($Message) { $oui.TxtStatus.Text = $Message }
        $dlg.Cursor = if ($Busy) { [Windows.Input.Cursors]::AppStarting } else { $null }
    }

    $updateSummary = {
        $selected = @($os.Rows.Values | Where-Object { $_.Chk.IsChecked }).Count
        $oui.TxtSummary.Text = "$selected of $($os.Rows.Count) selected"
    }

    $onOrphanCheck = {
        param($s)
        $on = [bool]$s.IsChecked
        $s.Tag.Background  = ConvertTo-Brush $(if ($on) { '#FAF5FF' } else { '#FFFFFF' })
        $s.Tag.BorderBrush = ConvertTo-Brush $(if ($on) { '#C4B5FD' } else { '#E5E7EB' })
        & $updateSummary
    }

    $startScan = {
        $oui.OrphanList.Children.Clear()
        $os.Rows.Clear()
        $oui.EmptyState.Visibility = 'Collapsed'
        & $updateSummary
        & $setOrphanBusy $true 'Scanning uninstall entries, services and Program Files. This can take a minute...'
        $os.Mode = 'Scan'
        try {
            $os.Job = Start-EngineJob -Script { Set-StrictMode -Version Latest; Find-OrphanedApp }
        } catch {
            & $setOrphanBusy $false "Scan could not start: $($_.Exception.Message)"
        }
    }

    $openItem = {
        param($s)
        $item = $os.Rows[[string]$s.Tag].Item
        try {
            if ($item.Type -eq 'Folder') {
                if (-not (Test-Path -LiteralPath $item.Path)) { throw "The folder no longer exists: $($item.Path)" }
                Start-Process -FilePath explorer.exe -ArgumentList "`"$($item.Path)`"" -WhatIf:$false
            } else {
                # Registry Editor opens at the LastKey value it saved on exit.
                $applet = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Applets\Regedit'
                if (-not (Test-Path -LiteralPath $applet)) { New-Item -Path $applet -Force -WhatIf:$false | Out-Null }
                Set-ItemProperty -LiteralPath $applet -Name LastKey -Value "Computer\$($item.Path)" -WhatIf:$false
                Start-Process -FilePath regedit.exe -ArgumentList '-m' -WhatIf:$false
            }
        } catch {
            Show-ModernDialog -Owner $dlg -Type Error -Title 'Could not open item' -Message $_.Exception.Message | Out-Null
        }
    }

    $ignoreItem = {
        param($s)
        $id = [string]$s.Tag
        $row = $os.Rows[$id]
        try {
            Add-OrphanExclusion -Item $row.Item
        } catch {
            Show-ModernDialog -Owner $dlg -Type Error -Title 'Could not update the ignore list' -Message $_.Exception.Message | Out-Null
            return
        }
        $oui.OrphanList.Children.Remove($row.Root)
        $os.Rows.Remove($id)
        & $updateSummary
        $oui.TxtStatus.Text = "'$($row.Item.Name)' will be ignored in future scans."
        Write-Log "Orphaned apps: added $($row.Item.Type) '$($row.Item.Path)' to the ignore list."
    }

    $showFindings = {
        param([object[]]$Items)
        foreach ($item in @($Items | Sort-Object @{ Expression = { $confOrder[$_.Confidence] } }, Name)) {
            $rv = New-XamlView $script:OrphanRowXaml
            $r = $rv.Ui
            $r.Title.Text = $item.Name
            $r.Detail.Text = $item.Reason
            $r.PathText.Text = $item.Path
            $r.PathText.ToolTip = $item.Path
            $r.TypeText.Text = $item.Type
            $r.TypeChip.Background = ConvertTo-Brush $chipColors[$item.Type][0]
            $r.TypeText.Foreground = ConvertTo-Brush $chipColors[$item.Type][1]
            $r.ConfText.Text = "$($item.Confidence) confidence"
            $r.ConfChip.Background = ConvertTo-Brush $chipColors[$item.Confidence][0]
            $r.ConfText.Foreground = ConvertTo-Brush $chipColors[$item.Confidence][1]
            $r.Size.Text = if ($item.Bytes -gt 0) { Format-Size $item.Bytes } else { '' }

            $allowed = $script:IsAdmin -or -not $item.RequiresAdmin
            if (-not $allowed) {
                $rv.Root.Opacity = 0.55
                $rv.Root.Cursor = [Windows.Input.Cursors]::Arrow
                $rv.Root.ToolTip = 'Requires administrator rights. Use Restart as Admin to enable.'
                $r.Chk.IsEnabled = $false
            }
            $r.Chk.Tag = $rv.Root
            $rv.Root.Tag = $r.Chk
            $r.Chk.Add_Checked($onOrphanCheck)
            $r.Chk.Add_Unchecked($onOrphanCheck)
            $rv.Root.Add_MouseLeftButtonUp({
                param($s)
                if ($s.Tag.IsEnabled) { $s.Tag.IsChecked = -not $s.Tag.IsChecked }
            })
            $r.BtnOpen.Tag = $item.Id
            $r.BtnOpen.Add_Click($openItem)
            $r.BtnIgnore.Tag = $item.Id
            $r.BtnIgnore.Add_Click($ignoreItem)
            $os.Rows[$item.Id] = @{
                Item = $item; Root = $rv.Root; Chk = $r.Chk; Chip = $r.Chip; StatusText = $r.Status; Ignore = $r.BtnIgnore
                Allowed = $allowed; Removed = $false
            }
            [void]$oui.OrphanList.Children.Add($rv.Root)
            $r.Chk.IsChecked = $allowed -and $item.Confidence -eq 'High'
        }

        if (-not $os.Rows.Count) {
            $oui.EmptyState.Visibility = 'Visible'
            $oui.TxtStatus.Text = 'Scan complete. No orphaned apps found.'
        } else {
            $high = @($Items | Where-Object { $_.Confidence -eq 'High' }).Count
            $oui.TxtStatus.Text = "Scan complete: $($os.Rows.Count) possible orphan(s), $high high confidence."
        }
        & $updateSummary
    }

    $startRemove = {
        $selected = @($os.Rows.Values | Where-Object { $_.Allowed -and $_.Chk.IsChecked } | ForEach-Object { $_.Item })
        if (-not $selected.Count) {
            Show-ModernDialog -Owner $dlg -Type Info -Title 'Nothing selected' -Message 'Select at least one orphaned item to remove.' | Out-Null
            return
        }
        $regCount = @($selected | Where-Object { $_.Type -eq 'Registry' }).Count
        $message = "$($selected.Count) item(s) will be removed: $regCount registry entr(ies) and $($selected.Count - $regCount) folder(s).`n`n" +
            "Registry entries are backed up to:`n$($os.BackupDir)`n`nFolders are moved to the Recycle Bin."
        $answer = Show-ModernDialog -Owner $dlg -Type Warning -Danger -Title 'Remove orphaned items?' -Message $message -Buttons 'Cancel', 'Remove'
        if ($answer -ne 'Remove') { return }

        foreach ($item in $selected) { Set-TaskRowStatus -Row $os.Rows[$item.Id] -Status 'Removing...' }
        & $setOrphanBusy $true "Removing $($selected.Count) item(s)..."
        $os.Mode = 'Remove'
        try {
            # STA so the Recycle Bin shell operation can run.
            $os.Job = Start-EngineJob -Sta -Arguments @($selected, $os.BackupDir) -Script {
                param($Items, $BackupDir)
                Set-StrictMode -Version Latest
                Remove-OrphanedItem -Items $Items -BackupDir $BackupDir
            }
        } catch {
            & $setOrphanBusy $false "Removal could not start: $($_.Exception.Message)"
        }
    }

    $showRemoval = {
        param([object[]]$Results)
        foreach ($res in $Results) {
            $row = $os.Rows[$res.Id]
            Set-TaskRowStatus -Row $row -Status $res.Status
            if ($res.Status -eq 'Removed') {
                $row.Allowed = $false
                $row.Removed = $true
                $row.Chk.IsChecked = $false
                $row.Chk.IsEnabled = $false
                $row.Ignore.IsEnabled = $false
                $row.Root.Opacity = 0.6
            }
        }
        & $updateSummary
        $removed = @($Results | Where-Object { $_.Status -eq 'Removed' }).Count
        $failed = @($Results).Count - $removed
        if ($failed) {
            $oui.TxtStatus.Text = "Removed $removed item(s); $failed failed. See the activity log for details."
            Show-ModernDialog -Owner $dlg -Type Warning -Title 'Some items were not removed' `
                -Message "Removed $removed item(s). $failed item(s) could not be removed; see the activity log for details." | Out-Null
        } else {
            $oui.TxtStatus.Text = "Removed $removed item(s)."
            Show-ModernDialog -Owner $dlg -Type Success -Title 'Orphaned items removed' `
                -Message "Removed $removed item(s). Registry backups (if any) are in:`n$($os.BackupDir)" | Out-Null
        }
    }

    $orphanTimer = [Windows.Threading.DispatcherTimer]::new()
    $orphanTimer.Interval = [TimeSpan]::FromMilliseconds(200)
    $orphanTimer.Add_Tick({
        if (-not $os.Job -or -not $os.Job.Handle.IsCompleted) { return }
        $job = $os.Job
        $os.Job = $null
        $output = @(Receive-EngineJob -Job $job)
        & $setOrphanBusy $false
        if ($os.Mode -eq 'Scan') { & $showFindings $output } else { & $showRemoval $output }
    })

    $oui.BtnScan.Add_Click({ & $startScan })
    $oui.BtnRemove.Add_Click({ & $startRemove })
    $oui.BtnSelectHigh.Add_Click({
        foreach ($row in $os.Rows.Values) { $row.Chk.IsChecked = $row.Allowed -and $row.Item.Confidence -eq 'High' }
    })
    $oui.BtnSelectNone.Add_Click({ foreach ($row in $os.Rows.Values) { $row.Chk.IsChecked = $false } })
    $oui.BtnResetIgnored.Add_Click({
        $file = Get-OrphanExclusionPath
        $count = if (Test-Path -LiteralPath $file) { @(Get-Content -LiteralPath $file | Where-Object { $_.Trim() }).Count } else { 0 }
        if (-not $count) {
            Show-ModernDialog -Owner $dlg -Type Info -Title 'Ignore list is empty' -Message 'No items are currently being ignored.' | Out-Null
            return
        }
        $answer = Show-ModernDialog -Owner $dlg -Type Question -Title 'Reset the ignore list?' -Buttons 'Cancel', 'Reset' `
            -Message "$count ignored item(s) will appear in scans again. A new scan will start."
        if ($answer -ne 'Reset') { return }
        try {
            Remove-Item -LiteralPath $file -Force -WhatIf:$false -ErrorAction Stop
            Write-Log 'Orphaned apps: ignore list reset.'
            & $startScan
        } catch {
            Show-ModernDialog -Owner $dlg -Type Error -Title 'Could not reset the ignore list' -Message $_.Exception.Message | Out-Null
        }
    })
    $oui.BtnBackups.Add_Click({
        if (Test-Path -LiteralPath $os.BackupDir) {
            Invoke-Item -LiteralPath $os.BackupDir
        } else {
            Show-ModernDialog -Owner $dlg -Type Info -Title 'No backups yet' `
                -Message "Registry backups from this session will be saved to:`n$($os.BackupDir)" | Out-Null
        }
    })
    $oui.BtnClose.Add_Click({ $dlg.Close() })
    $dlg.Add_Closing({
        param($s, $e)
        if ($os.Job) {
            $e.Cancel = $true
            Show-ModernDialog -Owner $dlg -Type Info -Title 'Please wait' `
                -Message 'A scan or removal is still running. You can close this window when it finishes.' | Out-Null
        }
    })
    $dlg.Add_ContentRendered({ & $startScan })

    $orphanTimer.Start()
    try {
        [void]$dlg.ShowDialog()
    } finally {
        $orphanTimer.Stop()
    }
}

function Get-RelaunchArgument {
    $list = [Collections.Generic.List[string]]@('-NoProfile', '-STA', '-File', "`"$script:ScriptPath`"")
    foreach ($kv in $script:BoundParams.GetEnumerator()) {
        if ($kv.Value -is [switch]) {
            if ($kv.Value.IsPresent) { $list.Add("-$($kv.Key)") }
            continue
        }
        $list.Add("-$($kv.Key)")
        $list.Add('"{0}"' -f (@($kv.Value) -join ','))
    }
    $list.ToArray()
}

function Show-CleanerGui {
    param([string[]]$PreselectedIds, [int]$OlderThanDays, [bool]$Simulate)

    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    $script:LogQueue    = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()
    $script:ResultQueue = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()

    $view   = New-XamlView $script:MainXaml
    $window = $view.Root
    $ui     = $view.Ui
    $rows   = [ordered]@{}
    # Handlers share state through this hashtable; assigning plain variables in a handler would only create locals.
    $state  = @{
        Job = $null; Order = @(); Done = 0; Results = @(); RunBytes = [long]0; SessionFreed = [long]0
        AnalyzeOnly = $false; Simulate = $false; Verb = ''
    }

    $window.Title = "Endpoint Cleaner v$script:Version"
    $ui.TxtSubtitle.Text = "Version $script:Version   |   $env:COMPUTERNAME   |   $env:USERDOMAIN\$env:USERNAME"
    if ($script:IsAdmin) {
        $ui.AdminBadge.Background = ConvertTo-Brush '#3322C55E'
        $ui.AdminText.Text = 'Administrator'
        $ui.AdminText.Foreground = ConvertTo-Brush '#BBF7D0'
        $ui.AdminIcon.Foreground = ConvertTo-Brush '#BBF7D0'
        $ui.BtnElevate.Visibility = 'Collapsed'
    } else {
        $ui.AdminBadge.Background = ConvertTo-Brush '#33F59E0B'
        $ui.AdminText.Text = 'Standard user'
        $ui.AdminText.Foreground = ConvertTo-Brush '#FDE68A'
        $ui.AdminIcon.Foreground = ConvertTo-Brush '#FDE68A'
    }
    $ui.TxtStatus.Text = 'Ready. Select tasks, then Analyze to estimate reclaimable space.'

    #region UI actions

    $updateDrive = {
        $d = [IO.DriveInfo]::new($env:SystemDrive)
        $usedPct = 100 * ($d.TotalSize - $d.AvailableFreeSpace) / $d.TotalSize
        $ui.DriveLabel.Text = "System drive ($($d.Name.TrimEnd('\')))"
        $ui.DriveFree.Text = "$(Format-Size $d.AvailableFreeSpace) free"
        $ui.DriveBar.Value = $usedPct
        $ui.DriveBar.Foreground = ConvertTo-Brush $(if ($usedPct -ge 90) { '#DC2626' } elseif ($usedPct -ge 75) { '#F59E0B' } else { '#2563EB' })
        $ui.DriveDetail.Text = '{0:N0}% used of {1}' -f $usedPct, (Format-Size $d.TotalSize)
    }

    $updateSelection = {
        $n = @($rows.Values | Where-Object { $_.Chk.IsChecked }).Count
        $ui.TxtSelection.Text = "$n of $($rows.Count) selected"
    }

    $onCheckChanged = {
        param($s)
        $on = [bool]$s.IsChecked
        $s.Tag.Background  = ConvertTo-Brush $(if ($on) { '#F5F9FF' } else { '#FFFFFF' })
        $s.Tag.BorderBrush = ConvertTo-Brush $(if ($on) { '#93C5FD' } else { '#E5E7EB' })
        & $updateSelection
    }

    $setBusy = {
        param([bool]$Busy)
        foreach ($c in @($ui.BtnAnalyze, $ui.BtnClean, $ui.BtnSelectAll, $ui.BtnSelectNone, $ui.AgeSlider, $ui.ChkSimulate, $ui.BtnElevate, $ui.BtnOrphans)) {
            $c.IsEnabled = -not $Busy
        }
        foreach ($r in $rows.Values) { $r.Chk.IsEnabled = $r.Available -and -not $Busy }
        $window.Cursor = if ($Busy) { [Windows.Input.Cursors]::AppStarting } else { $null }
    }

    $drainQueues = {
        $line = $null
        $sb = [Text.StringBuilder]::new()
        while ($script:LogQueue.TryDequeue([ref]$line)) { [void]$sb.AppendLine($line) }
        if ($sb.Length) {
            $ui.TxtLog.AppendText($sb.ToString())
            $ui.TxtLog.ScrollToEnd()
        }

        $r = $null
        while ($script:ResultQueue.TryDequeue([ref]$r)) {
            $row = $rows[$r.Id]
            $row.Size.Text = Format-Size $r.Bytes
            Set-TaskRowStatus -Row $row -Status $r.Status
            $state.Results += $r
            $state.RunBytes += $r.Bytes
            $state.Done++
            $ui.Progress.Value = $state.Done
            if ($state.Done -lt $state.Order.Count) {
                $next = $rows[$state.Order[$state.Done]]
                Set-TaskRowStatus -Row $next -Status 'Working...'
                $ui.TxtStatus.Text = '{0} {1} of {2}: {3}' -f $state.Verb, ($state.Done + 1), $state.Order.Count, $next.Name
            }
        }
    }

    $startRun = {
        param([bool]$AnalyzeOnly)
        $ids = @($rows.Keys | Where-Object { $rows[$_].Chk.IsChecked })
        if (-not $ids.Count) {
            Show-ModernDialog -Owner $window -Type Info -Title 'No tasks selected' -Message 'Select at least one cleanup task first.' | Out-Null
            return
        }
        $simulate = [bool]$ui.ChkSimulate.IsChecked
        if (-not $AnalyzeOnly -and -not $simulate) {
            $answer = Show-ModernDialog -Owner $window -Type Warning -Title 'Permanently delete files?' -Danger `
                -Message "Files for $($ids.Count) selected task(s) will be permanently deleted. This cannot be undone." `
                -Buttons 'Cancel', 'Delete files'
            if ($answer -ne 'Delete files') { return }
        }

        foreach ($id in $ids) {
            $rows[$id].Size.Text = ''
            Set-TaskRowStatus -Row $rows[$id] -Status 'Pending'
        }
        $state.Order = $ids
        $state.Done = 0
        $state.Results = @()
        $state.RunBytes = [long]0
        $state.AnalyzeOnly = $AnalyzeOnly
        $state.Simulate = $simulate
        $state.Verb = if ($AnalyzeOnly) { 'Analyzing' } elseif ($simulate) { 'Simulating' } else { 'Cleaning' }
        $ui.Progress.Maximum = $ids.Count
        $ui.Progress.Value = 0
        Set-TaskRowStatus -Row $rows[$ids[0]] -Status 'Working...'
        $ui.TxtStatus.Text = '{0} 1 of {1}: {2}' -f $state.Verb, $ids.Count, $rows[$ids[0]].Name
        & $setBusy $true

        try {
            $state.Job = Start-CleanupJob -TaskIds $ids -OlderThanDays ([int]$ui.AgeSlider.Value) -Simulate $simulate -AnalyzeOnly $AnalyzeOnly
        } catch {
            & $setBusy $false
            Show-ModernDialog -Owner $window -Type Error -Title 'Could not start' -Message $_.Exception.Message | Out-Null
        }
    }

    $completeRun = {
        & $drainQueues
        $job = $state.Job
        $state.Job = $null
        Receive-EngineJob -Job $job | Out-Null
        & $drainQueues

        $doneIds = @($state.Results | ForEach-Object { $_.Id })
        foreach ($id in $state.Order) {
            if ($id -notin $doneIds) { Set-TaskRowStatus -Row $rows[$id] -Status 'Not run' }
        }
        & $setBusy $false
        & $updateDrive

        $size = Format-Size $state.RunBytes
        $problems = @($state.Results | Where-Object { $_.Status -in 'Failed', 'Completed with errors' }).Count
        if ($state.AnalyzeOnly -or $state.Simulate) {
            $ui.TxtReclaim.Text = $size
            $ui.TxtReclaimDetail.Text = "From $($state.Order.Count) task(s) at $(Get-Date -Format t)$(if ($state.Simulate) { ' (simulated)' })"
            $ui.TxtStatus.Text = "Analysis complete: $size can be reclaimed."
            return
        }

        $state.SessionFreed += $state.RunBytes
        $ui.TxtFreed.Text = Format-Size $state.SessionFreed
        $ui.TxtFreedDetail.Text = "Last run: $size at $(Get-Date -Format t)"
        $ui.TxtReclaim.Text = [string][char]0x2014
        $ui.TxtReclaimDetail.Text = 'Run Analyze to estimate'
        $ui.TxtStatus.Text = "Cleanup complete: freed $size."
        $message = "Freed $size across $($state.Order.Count) task(s)."
        if ($problems) {
            $message += " $problems task(s) could not remove every file (files in use are skipped). See the activity log for details."
            Show-ModernDialog -Owner $window -Type Warning -Title 'Cleanup finished with warnings' -Message $message | Out-Null
        } else {
            Show-ModernDialog -Owner $window -Type Success -Title 'Cleanup complete' -Message $message | Out-Null
        }
    }

    #endregion

    foreach ($t in $script:CleanupTasks) {
        $rv = New-XamlView $script:TaskRowXaml
        $r = $rv.Ui
        $available = $script:IsAdmin -or -not $t.RequiresAdmin
        $r.Title.Text = $t.Name
        $r.Desc.Text = $t.Description
        if (-not $t.RequiresAdmin) { $r.AdminChip.Visibility = 'Collapsed' }
        if (-not $available) {
            $rv.Root.Opacity = 0.55
            $rv.Root.Cursor = [Windows.Input.Cursors]::Arrow
            $rv.Root.ToolTip = 'Requires administrator rights. Use Restart as Admin to enable.'
            $r.Chk.IsEnabled = $false
        }
        $r.Chk.Tag = $rv.Root
        $rv.Root.Tag = $r.Chk
        $r.Chk.Add_Checked($onCheckChanged)
        $r.Chk.Add_Unchecked($onCheckChanged)
        $rv.Root.Add_MouseLeftButtonUp({
            param($s)
            if ($s.Tag.IsEnabled) { $s.Tag.IsChecked = -not $s.Tag.IsChecked }
        })
        $rows[$t.Id] = @{
            Name = $t.Name; Root = $rv.Root; Chk = $r.Chk; Size = $r.Size; Chip = $r.Chip; StatusText = $r.Status; Available = $available
            ExcludeFromAll = [bool]$t['ExcludeFromAll']
        }
        [void]$ui.TaskList.Children.Add($rv.Root)
        $r.Chk.IsChecked = $available -and $(if ($PreselectedIds) { $t.Id -in $PreselectedIds } else { $t.Default })
    }

    $ui.AgeSlider.Maximum = [Math]::Max(365, $OlderThanDays)
    $ui.AgeSlider.Add_ValueChanged({
        $d = [int]$ui.AgeSlider.Value
        $ui.AgeText.Text = if ($d -eq 0) { 'All files' } elseif ($d -eq 1) { 'Older than 1 day' } else { "Older than $d days" }
    })
    $ui.AgeSlider.Value = $OlderThanDays

    $updateCleanLabel = { $ui.BtnCleanText.Text = if ($ui.ChkSimulate.IsChecked) { 'Simulate' } else { 'Clean' } }
    $ui.ChkSimulate.Add_Checked($updateCleanLabel)
    $ui.ChkSimulate.Add_Unchecked($updateCleanLabel)
    $ui.ChkSimulate.IsChecked = $Simulate

    $ui.BtnSelectAll.Add_Click({ foreach ($r in $rows.Values) { if ($r.Available -and -not $r.ExcludeFromAll) { $r.Chk.IsChecked = $true } } })
    $ui.BtnSelectNone.Add_Click({ foreach ($r in $rows.Values) { $r.Chk.IsChecked = $false } })
    $ui.BtnAnalyze.Add_Click({ & $startRun $true })
    $ui.BtnClean.Add_Click({ & $startRun $false })
    $ui.BtnOrphans.Add_Click({
        Show-OrphanedAppsDialog -Owner $window
        & $updateDrive
    })
    $ui.BtnLog.Add_Click({
        if ($script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) { Invoke-Item -LiteralPath $script:LogFile }
    })
    $ui.BtnToggleLog.Add_Click({
        $show = $ui.LogPanel.Visibility -ne 'Visible'
        $ui.LogPanel.Visibility = if ($show) { 'Visible' } else { 'Collapsed' }
        $ui.BtnToggleLog.Content = if ($show) { 'Hide' } else { 'Show' }
    })
    $ui.BtnElevate.Add_Click({
        try {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList (Get-RelaunchArgument) -ErrorAction Stop
            $window.Close()
        } catch {
            Show-ModernDialog -Owner $window -Type Error -Title 'Elevation cancelled' -Message $_.Exception.Message | Out-Null
        }
    })

    $timer = [Windows.Threading.DispatcherTimer]::new()
    $timer.Interval = [TimeSpan]::FromMilliseconds(150)
    $timer.Add_Tick({
        & $drainQueues
        if ($state.Job -and $state.Job.Handle.IsCompleted) { & $completeRun }
    })

    $window.Add_Closing({
        param($s, $e)
        if (-not $state.Job) { return }
        $answer = Show-ModernDialog -Owner $window -Type Warning -Title 'Cleanup in progress' -Danger `
            -Message 'A run is still in progress. Stop it and close Endpoint Cleaner?' -Buttons 'Keep running', 'Stop and close'
        if ($answer -ne 'Stop and close') {
            $e.Cancel = $true
            return
        }
        $state.Job.PowerShell.Stop()
        $state.Job.PowerShell.Dispose()
        $state.Job.Runspace.Dispose()
        $state.Job = $null
    })

    & $updateDrive
    & $updateSelection
    Write-Log "Endpoint Cleaner v$script:Version started. Log file: $script:LogFile"
    $timer.Start()
    try {
        [void]$window.ShowDialog()
    } finally {
        $timer.Stop()
        $script:LogQueue = $null
        $script:ResultQueue = $null
    }
}

#endregion

#region Main

if ($ListTasks) {
    $script:CleanupTasks | ForEach-Object {
        [pscustomobject]@{
            Id = $_.Id; Name = $_.Name; RequiresAdmin = $_.RequiresAdmin; Default = $_.Default; InAll = -not $_['ExcludeFromAll']
        }
    } | Format-Table -AutoSize
    return
}

$Task = @($Task | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$unknown = @($Task | Where-Object { $_ -notin $script:CleanupTasks.Id })
if ($unknown) {
    throw "Unknown task(s): $($unknown -join ', '). Valid IDs: $($script:CleanupTasks.Id -join ', ')"
}

Initialize-Log -Path $LogPath
$simulate = [bool]$WhatIfPreference

if ($NoGui) {
    $selected = if ($All) { $script:CleanupTasks | Where-Object { -not $_['ExcludeFromAll'] -or $_.Id -in $Task } }
                elseif ($Task) { $script:CleanupTasks | Where-Object { $_.Id -in $Task } }
                else { $script:CleanupTasks | Where-Object { $_.Default } }

    $results = Invoke-Cleanup -Tasks $selected -OlderThanDays $OlderThanDays -Simulate:$simulate -AnalyzeOnly:$Analyze
    if ($ResultsPath) {
        # Structured result transport for Intune; do not parse human-readable logs.
        # Direct file I/O intentionally writes reporting data even under -WhatIf.
        $report = [ordered]@{
            Version = $script:Version
            Mode = $(if ($Analyze) { 'Analyze' } elseif ($simulate) { 'Simulate' } else { 'Clean' })
            TotalBytes = [long]($results | Measure-Object -Property Bytes -Sum).Sum
            Tasks = @($results)
        }
        $json = $report | ConvertTo-Json -Depth 5
        [IO.File]::WriteAllText($ResultsPath, $json, [Text.UTF8Encoding]::new($false))
    }
    $results | Format-Table Name, Status, Files, @{ n = 'Size'; e = { Format-Size $_.Bytes } }, Failed -AutoSize |
        Out-String | Write-Host
    exit $(if ($results | Where-Object { $_.Status -eq 'Failed' }) { 1 } else { 0 })
}

$preselect = if ($All) {
    $script:CleanupTasks | Where-Object { -not $_['ExcludeFromAll'] -or $_.Id -in $Task } | ForEach-Object { $_.Id }
} else { $Task }
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    Write-Host 'The GUI requires an STA thread; relaunching in a new Windows PowerShell window...'
    Start-Process -FilePath 'powershell.exe' -ArgumentList (Get-RelaunchArgument)
    return
}
Show-CleanerGui -PreselectedIds $preselect -OlderThanDays $OlderThanDays -Simulate $simulate

#endregion
