<#
.SYNOPSIS
    Endpoint Cleaner - frees disk space on the local system drive.

.DESCRIPTION
    Runs with a Windows Forms GUI by default, or headless with -NoGui for use with
    RMM tools, scheduled tasks, Intune remediation scripts, etc.

.PARAMETER NoGui
    Run without the GUI. Uses the tasks given by -Task / -All, or the default task set.

.PARAMETER Task
    One or more task IDs to run (see -ListTasks). In GUI mode these are pre-selected.

.PARAMETER All
    Run every available task.

.PARAMETER Analyze
    Report reclaimable space only; nothing is deleted.

.PARAMETER OlderThanDays
    Only remove files last modified more than this many days ago. 0 = no age filter.

.PARAMETER LogPath
    Folder for log files. Falls back to %TEMP% if it cannot be created.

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
    [switch]$ListTasks
)

Set-StrictMode -Version Latest

$script:Version = '0.1.0'
$script:LogFile = $null
$script:LogBox  = $null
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
    if ($script:LogBox) {
        $script:LogBox.AppendText($line + [Environment]::NewLine)
        [System.Windows.Forms.Application]::DoEvents()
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
# Optional keys: Action (replaces file deletion), PreAction / PostAction (run around deletion).

$script:CleanupTasks = @(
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
)

#endregion

#region Cleanup engine

function Get-TaskFiles {
    param([hashtable]$CleanupTask, [int]$OlderThanDays)
    $applyAge = $OlderThanDays -gt 0 -and -not $CleanupTask.Action
    $cutoff = (Get-Date).AddDays(-$OlderThanDays)

    & $CleanupTask.Targets |
        ForEach-Object { Get-Item -Path $_ -Force -ErrorAction SilentlyContinue } |
        Where-Object { -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
        ForEach-Object { if ($_.PSIsContainer) { Get-FilesSafe -Path $_.FullName } else { $_ } } |
        Where-Object { -not $applyAge -or $_.LastWriteTime -lt $cutoff }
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

    try {
        $files = @(Get-TaskFiles -CleanupTask $CleanupTask -OlderThanDays $OlderThanDays)
        $result.Files = $files.Count
        $result.Bytes = [long]($files | Measure-Object -Property Length -Sum).Sum

        if ($AnalyzeOnly -or $Simulate) {
            $result.Status = if ($AnalyzeOnly) { 'Analyzed' } else { 'Simulated' }
            Write-Log ('{0}: {1} file(s), {2} reclaimable.' -f $CleanupTask.Name, $result.Files, (Format-Size $result.Bytes))
            return $result
        }

        Write-Log "$($CleanupTask.Name): cleaning $($result.Files) file(s)..."
        if ($CleanupTask.PreAction) { & $CleanupTask.PreAction }
        try {
            if ($CleanupTask.Action) {
                & $CleanupTask.Action
            } else {
                foreach ($f in $files) {
                    try {
                        $f.Attributes = [IO.FileAttributes]::Normal
                        $f.Delete()
                    } catch {
                        $result.Failed++
                        $result.Bytes -= $f.Length
                    }
                }
                & $CleanupTask.Targets |
                    ForEach-Object { Get-Item -Path $_ -Force -ErrorAction SilentlyContinue } |
                    Where-Object { $_.PSIsContainer -and -not ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) } |
                    ForEach-Object { Remove-EmptyDirectory -Path $_.FullName }
            }
        } finally {
            if ($CleanupTask.PostAction) { & $CleanupTask.PostAction }
        }

        $result.Status = if ($result.Failed) { 'Completed with errors' } else { 'Completed' }
        Write-Log ('{0}: freed {1}; {2} file(s) could not be removed.' -f $CleanupTask.Name, (Format-Size $result.Bytes), $result.Failed)
    } catch {
        $result.Status = 'Failed'
        Write-Log "$($CleanupTask.Name): $($_.Exception.Message)" -Level ERROR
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

#endregion

#region GUI

function Show-CleanerGui {
    param([string[]]$PreselectedIds, [int]$OlderThanDays, [bool]$Simulate)

    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $taskMap = @{}
    foreach ($t in $script:CleanupTasks) { $taskMap[$t.Id] = $t }

    $form = New-Object System.Windows.Forms.Form -Property @{
        Text          = "Endpoint Cleaner v$script:Version"
        ClientSize    = [System.Drawing.Size]::new(764, 600)
        MinimumSize   = [System.Drawing.Size]::new(780, 640)
        StartPosition = 'CenterScreen'
        Font          = [System.Drawing.Font]::new('Segoe UI', 9)
    }

    $lblTitle = New-Object System.Windows.Forms.Label -Property @{
        Text = 'Endpoint Cleaner'; Location = '12,8'; AutoSize = $true
        Font = [System.Drawing.Font]::new('Segoe UI', 14, [System.Drawing.FontStyle]::Bold)
    }
    $lblDrive = New-Object System.Windows.Forms.Label -Property @{ Location = '14,42'; Size = '560,18' }
    $lblAdmin = New-Object System.Windows.Forms.Label -Property @{ Location = '14,62'; Size = '560,18' }
    if ($script:IsAdmin) {
        $lblAdmin.Text = 'Running as administrator.'
        $lblAdmin.ForeColor = [System.Drawing.Color]::DarkGreen
    } else {
        $lblAdmin.Text = 'Not elevated - tasks marked as requiring admin are unavailable.'
        $lblAdmin.ForeColor = [System.Drawing.Color]::DarkOrange
    }
    $btnElevate = New-Object System.Windows.Forms.Button -Property @{
        Text = 'Restart as Admin'; Location = '622,40'; Size = '130,28'; Anchor = 'Top,Right'
        Visible = -not $script:IsAdmin
    }

    $lvTasks = New-Object System.Windows.Forms.ListView -Property @{
        Location = '12,90'; Size = '740,220'; Anchor = 'Top,Left,Right'
        View = 'Details'; CheckBoxes = $true; FullRowSelect = $true; MultiSelect = $false; HideSelection = $false
    }
    [void]$lvTasks.Columns.Add('Task', 300)
    [void]$lvTasks.Columns.Add('Requires Admin', 100)
    [void]$lvTasks.Columns.Add('Size', 110)
    [void]$lvTasks.Columns.Add('Status', 200)

    foreach ($t in $script:CleanupTasks) {
        $item = New-Object System.Windows.Forms.ListViewItem($t.Name)
        $item.Name = $t.Id
        [void]$item.SubItems.Add($(if ($t.RequiresAdmin) { 'Yes' } else { 'No' }))
        [void]$item.SubItems.Add('')
        [void]$item.SubItems.Add('')
        $available = $script:IsAdmin -or -not $t.RequiresAdmin
        if (-not $available) { $item.ForeColor = [System.Drawing.Color]::Gray }
        $item.Checked = $available -and $(if ($PreselectedIds) { $t.Id -in $PreselectedIds } else { $t.Default })
        [void]$lvTasks.Items.Add($item)
    }

    $lblDesc = New-Object System.Windows.Forms.Label -Property @{
        Location = '12,316'; Size = '740,36'; Anchor = 'Top,Left,Right'
        Text = 'Select a task to see its description.'
    }

    $lblAge = New-Object System.Windows.Forms.Label -Property @{
        Text = 'Only remove files older than (days, 0 = all):'; Location = '12,362'; AutoSize = $true
    }
    $numAge = New-Object System.Windows.Forms.NumericUpDown -Property @{
        Location = '270,359'; Width = 60; Minimum = 0; Maximum = 3650; Value = $OlderThanDays
    }
    $chkSim = New-Object System.Windows.Forms.CheckBox -Property @{
        Text = 'Simulate only (nothing is deleted)'; Location = '360,360'; AutoSize = $true; Checked = $Simulate
    }

    $btnAll     = New-Object System.Windows.Forms.Button -Property @{ Text = 'Select All';  Location = '12,392';  Size = '95,28' }
    $btnNone    = New-Object System.Windows.Forms.Button -Property @{ Text = 'Select None'; Location = '112,392'; Size = '95,28' }
    $btnAnalyze = New-Object System.Windows.Forms.Button -Property @{ Text = 'Analyze'; Location = '457,392'; Size = '95,28'; Anchor = 'Top,Right' }
    $btnClean   = New-Object System.Windows.Forms.Button -Property @{ Text = 'Clean';   Location = '557,392'; Size = '95,28'; Anchor = 'Top,Right' }
    $btnClose   = New-Object System.Windows.Forms.Button -Property @{ Text = 'Close';   Location = '657,392'; Size = '95,28'; Anchor = 'Top,Right' }

    $progress = New-Object System.Windows.Forms.ProgressBar -Property @{
        Location = '12,428'; Size = '740,18'; Anchor = 'Top,Left,Right'; Step = 1
    }
    $txtLog = New-Object System.Windows.Forms.TextBox -Property @{
        Location = '12,454'; Size = '740,134'; Anchor = 'Top,Bottom,Left,Right'
        Multiline = $true; ReadOnly = $true; ScrollBars = 'Vertical'; WordWrap = $false
        Font = [System.Drawing.Font]::new('Consolas', 9)
    }

    $form.Controls.AddRange(@(
        $lblTitle, $lblDrive, $lblAdmin, $btnElevate, $lvTasks, $lblDesc, $lblAge, $numAge, $chkSim,
        $btnAll, $btnNone, $btnAnalyze, $btnClean, $btnClose, $progress, $txtLog))
    $form.AcceptButton = $btnAnalyze
    $form.CancelButton = $btnClose

    $updateDrive = {
        $d = [IO.DriveInfo]::new($env:SystemDrive)
        $lblDrive.Text = '{0} {1} free of {2} ({3:P0} free)' -f $d.Name, (Format-Size $d.AvailableFreeSpace),
            (Format-Size $d.TotalSize), ($d.AvailableFreeSpace / $d.TotalSize)
    }

    $runCleanup = {
        param([bool]$AnalyzeOnly)
        $tasks = @(foreach ($i in $lvTasks.CheckedItems) { $taskMap[$i.Name] })
        if (-not $tasks) {
            [void][System.Windows.Forms.MessageBox]::Show('Select at least one task.', 'Endpoint Cleaner', 'OK', 'Information')
            return
        }
        if (-not $AnalyzeOnly -and -not $chkSim.Checked) {
            $answer = [System.Windows.Forms.MessageBox]::Show(
                "Permanently delete files for $($tasks.Count) selected task(s)?", 'Confirm cleanup', 'YesNo', 'Warning')
            if ($answer -ne 'Yes') { return }
        }

        $controls = @($btnAll, $btnNone, $btnAnalyze, $btnClean, $btnClose, $lvTasks, $numAge, $chkSim)
        $controls | ForEach-Object { $_.Enabled = $false }
        $form.UseWaitCursor = $true
        $progress.Maximum = $tasks.Count
        $progress.Value = 0
        foreach ($i in $lvTasks.CheckedItems) { $i.SubItems[2].Text = ''; $i.SubItems[3].Text = 'Pending' }

        try {
            Invoke-Cleanup -Tasks $tasks -OlderThanDays ([int]$numAge.Value) -Simulate:$chkSim.Checked -AnalyzeOnly:$AnalyzeOnly -OnTaskComplete {
                param($r)
                $item = $lvTasks.Items[$r.Id]
                $item.SubItems[2].Text = Format-Size $r.Bytes
                $item.SubItems[3].Text = $r.Status
                $progress.PerformStep()
            } | Out-Null
        } catch {
            Write-Log $_.Exception.Message -Level ERROR
        } finally {
            $controls | ForEach-Object { $_.Enabled = $true }
            $form.UseWaitCursor = $false
            & $updateDrive
        }
    }

    $lvTasks.Add_ItemCheck({
        param($s, $e)
        if ($taskMap[$s.Items[$e.Index].Name].RequiresAdmin -and -not $script:IsAdmin) {
            $e.NewValue = [System.Windows.Forms.CheckState]::Unchecked
        }
    })
    $lvTasks.Add_SelectedIndexChanged({
        if ($lvTasks.SelectedItems.Count) { $lblDesc.Text = $taskMap[$lvTasks.SelectedItems[0].Name].Description }
    })
    $btnAll.Add_Click({ foreach ($i in $lvTasks.Items) { $i.Checked = $true } })
    $btnNone.Add_Click({ foreach ($i in $lvTasks.Items) { $i.Checked = $false } })
    $btnAnalyze.Add_Click({ & $runCleanup $true })
    $btnClean.Add_Click({ & $runCleanup $false })
    $btnClose.Add_Click({ $form.Close() })
    $btnElevate.Add_Click({
        try {
            Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList @('-NoProfile', '-File', "`"$PSCommandPath`"")
            $form.Close()
        } catch {
            Write-Log "Elevation cancelled or failed: $($_.Exception.Message)" -Level WARN
        }
    })

    $script:LogBox = $txtLog
    & $updateDrive
    Write-Log "Endpoint Cleaner v$script:Version started. Log file: $script:LogFile"
    try {
        [void]$form.ShowDialog()
    } finally {
        $script:LogBox = $null
        $form.Dispose()
    }
}

#endregion

#region Main

if ($ListTasks) {
    $script:CleanupTasks | ForEach-Object {
        [pscustomobject]@{ Id = $_.Id; Name = $_.Name; RequiresAdmin = $_.RequiresAdmin; Default = $_.Default }
    } | Format-Table -AutoSize
    return
}

$unknown = @($Task | Where-Object { $_ -and $_ -notin $script:CleanupTasks.Id })
if ($unknown) {
    throw "Unknown task(s): $($unknown -join ', '). Valid IDs: $($script:CleanupTasks.Id -join ', ')"
}

Initialize-Log -Path $LogPath
$simulate = [bool]$WhatIfPreference

if ($NoGui) {
    $selected = if ($All) { $script:CleanupTasks }
                elseif ($Task) { $script:CleanupTasks | Where-Object { $_.Id -in $Task } }
                else { $script:CleanupTasks | Where-Object { $_.Default } }

    $results = Invoke-Cleanup -Tasks $selected -OlderThanDays $OlderThanDays -Simulate:$simulate -AnalyzeOnly:$Analyze
    $results | Format-Table Name, Status, Files, @{ n = 'Size'; e = { Format-Size $_.Bytes } }, Failed -AutoSize |
        Out-String | Write-Host
    exit $(if ($results | Where-Object { $_.Status -eq 'Failed' }) { 1 } else { 0 })
}

$preselect = if ($All) { $script:CleanupTasks.Id } else { $Task }
Show-CleanerGui -PreselectedIds $preselect -OlderThanDays $OlderThanDays -Simulate $simulate

#endregion
