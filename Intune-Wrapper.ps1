#Requires -Version 5.1

<#
.SYNOPSIS
    Intune Remediation wrapper for EndpointCleaner.ps1

.DESCRIPTION
    Downloads EndpointCleaner from GitHub and executes
    explicitly enabled cleanup tasks.

    All cleanup tasks are disabled by default.

    -NoGui is always specified.
    -WhatIf is configurable.

    Captures stdout/stderr in local logs and returns only structured cleanup
    results to Intune.

    Version: 1.0.1

.NOTES
    Designed for Windows PowerShell 5.1.
    Intended to run as SYSTEM in 64-bit PowerShell.
#>

# ============================================================
# CONFIGURATION
# ============================================================

# ----------------------------
# Execution options
# ----------------------------

# $true  = Simulate cleanup
# $false = Perform actual cleanup
$EnableWhatIf = $true

# Only process files older than this many days.
# 0 = No age restriction.
$OlderThanDays = 0


# ============================================================
# CLEANUP TASK SELECTION
# ============================================================

# Set individual tasks to $true to enable them.
# ALL TASKS ARE DISABLED BY DEFAULT.

# ----------------------------
# Temporary files
# ----------------------------

# User temporary files across profiles
$CleanUserTemp = $false

# Windows temporary files
$CleanWindowsTemp = $false


# ----------------------------
# User and application caches
# ----------------------------

# Recycle Bin
$CleanRecycleBin = $false

# Browser caches (Edge, Chrome, Firefox)
$CleanBrowserCache = $false

# Windows thumbnail cache
$CleanThumbnailCache = $false


# ----------------------------
# Windows maintenance
# ----------------------------

# Windows Update download cache
$CleanWindowsUpdate = $false

# Windows Error Reporting files
$CleanWER = $false

# Memory dumps and crash dumps
$CleanCrashDumps = $false

# Delivery Optimization cache
$CleanDeliveryOptimization = $false

# Windows servicing and setup logs
$CleanWindowsLogs = $false

# Windows Component Store cleanup
$CleanComponentStore = $false


# ----------------------------
# Endpoint management
# ----------------------------

# Configuration Manager client cache
$CleanConfigMgrCache = $false


# ============================================================
# HIGHER-RISK / OPT-IN TASKS
# ============================================================

# WARNING:
# These tasks can make changes that are difficult
# or impossible to reverse.

# Component Store cleanup with ResetBase.
# Prevents uninstalling existing installed updates.
$CleanComponentStoreResetBase = $false

# Remove previous Windows installation.
# Removes Windows rollback capability.
$CleanPreviousWindows = $false

# Reduce hibernation file.
# Disables full hibernation.
$CleanHibernation = $false

# Remove EFI boot font files.
# Modifies the EFI System Partition.
$CleanEfiPartition = $false


# ============================================================
# DOWNLOAD AND LOGGING CONFIGURATION
# ============================================================

$ScriptUrl = "https://raw.githubusercontent.com/DigitalSaviour/EPC/v1.0.1/EndpointCleaner.ps1"

$BaseDirectory = Join-Path $env:ProgramData "EndpointCleaner"

$LogDirectory = Join-Path $BaseDirectory "Logs"

$ScriptPath = Join-Path $BaseDirectory "EndpointCleaner.ps1"

$MaxIntuneOutput = 2048


# ============================================================
# INITIALISATION
# ============================================================

$ErrorActionPreference = "Stop"

$TimeStamp = (Get-Date -Format "yyyyMMdd_HHmmss") + "_" + [guid]::NewGuid().ToString("N")

$LogPath = Join-Path $LogDirectory "EPC-IntuneWrapper_$TimeStamp.log"

$StdOutPath = Join-Path $LogDirectory "stdout_$TimeStamp.tmp"

$StdErrPath = Join-Path $LogDirectory "stderr_$TimeStamp.tmp"

$ResultsPath = Join-Path $LogDirectory "results_$TimeStamp.json"

$ExitCode = 1


# ============================================================
# BUILD ENABLED TASK LIST
# ============================================================

$TaskConfiguration = [ordered]@{

    UserTemp                = $CleanUserTemp
    WindowsTemp             = $CleanWindowsTemp

    RecycleBin              = $CleanRecycleBin
    BrowserCache            = $CleanBrowserCache
    ThumbnailCache          = $CleanThumbnailCache

    WindowsUpdate          = $CleanWindowsUpdate
    WER                    = $CleanWER
    CrashDumps             = $CleanCrashDumps
    DeliveryOptimization   = $CleanDeliveryOptimization
    WindowsLogs            = $CleanWindowsLogs
    ComponentStore         = $CleanComponentStore

    ConfigMgrCache         = $CleanConfigMgrCache

    ComponentStoreResetBase = $CleanComponentStoreResetBase
    PreviousWindows         = $CleanPreviousWindows
    Hibernation             = $CleanHibernation
    EfiPartition            = $CleanEfiPartition

}

$EnabledTasks = @(
    foreach ($Task in $TaskConfiguration.Keys) {

        if ($TaskConfiguration[$Task] -eq $true) {
            $Task
        }

    }
)


# ============================================================
# INTUNE OUTPUT FUNCTION
# ============================================================

function Write-IntuneOutput {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return }
    if ($Text.Length -gt $MaxIntuneOutput) {
        $notice = "`r`n[Output shortened; see local logs.]"
        $Text = $Text.Substring(0, $MaxIntuneOutput - $notice.Length) + $notice
    }
    Write-Output $Text
}

function Format-EPCSize {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Get-EPCIntuneSummary {
    param($Report, [int]$ProcessExitCode)

    $mode = switch ($Report.Mode) {
        'Simulate' { 'Simulation' }
        'Analyze'  { 'Analysis' }
        'Clean'    { 'Cleanup' }
        default    { throw 'Invalid result mode.' }
    }
    $totalLabel = if ($Report.Mode -eq 'Clean') { 'Total freed (task reported)' } else { 'Total reclaimable' }
    $lines = @("Mode: $mode", "${totalLabel}: $(Format-EPCSize $Report.TotalBytes)")
    if ($ProcessExitCode -ne 0) {
        $lines += "Execution failed (exit $ProcessExitCode). See local logs."
    }
    $lines += ''
    foreach ($r in @($Report.Tasks)) {
        $lines += ('{0}: {1}; {2} items; {3}; {4} failed' -f $r.Name, $r.Status, $r.Files, (Format-EPCSize $r.Bytes), $r.Failed)
    }
    $lines -join [Environment]::NewLine
}


# ============================================================
# EXECUTION
# ============================================================

try {

    # --------------------------------------------------------
    # Validate configuration
    # --------------------------------------------------------

    if ($OlderThanDays -lt 0 -or $OlderThanDays -gt 3650) {
        throw "OlderThanDays must be between 0 and 3650."
    }

    # Do not execute EndpointCleaner without explicit tasks.
    # Otherwise EndpointCleaner would run its default task set.

    if ($EnabledTasks.Count -eq 0) {

        Write-Output "EndpointCleaner: No cleanup tasks enabled. Nothing executed."

        exit 0

    }

    # --------------------------------------------------------
    # Create directories
    # --------------------------------------------------------

    New-Item `
        -Path $BaseDirectory `
        -ItemType Directory `
        -Force | Out-Null

    New-Item `
        -Path $LogDirectory `
        -ItemType Directory `
        -Force | Out-Null


    # --------------------------------------------------------
    # Download EndpointCleaner
    # --------------------------------------------------------

    Invoke-WebRequest `
        -Uri $ScriptUrl `
        -OutFile $ScriptPath `
        -UseBasicParsing `
        -ErrorAction Stop | Out-Null


    # --------------------------------------------------------
    # Build command-line arguments
    # --------------------------------------------------------

    $PowerShellArguments = @(
        "-NoProfile"
        "-NonInteractive"
        "-ExecutionPolicy"
        "Bypass"
        "-File"
        "`"$ScriptPath`""
        "-NoGui"
        "-Task"
        ($EnabledTasks -join ",")
        "-OlderThanDays"
        "$OlderThanDays"
        "-LogPath"
        "`"$LogDirectory`""
        "-ResultsPath"
        "`"$ResultsPath`""
    )

    # Enable simulation if configured.

    if ($EnableWhatIf) {

        $PowerShellArguments += "-WhatIf"

    }


    # --------------------------------------------------------
    # Execute EndpointCleaner
    # --------------------------------------------------------

    $PowerShellExe = Join-Path $PSHOME "powershell.exe"

    $Process = Start-Process `
        -FilePath $PowerShellExe `
        -ArgumentList $PowerShellArguments `
        -Wait `
        -PassThru `
        -NoNewWindow `
        -RedirectStandardOutput $StdOutPath `
        -RedirectStandardError $StdErrPath `
        -ErrorAction Stop

    $ExitCode = $Process.ExitCode


    # --------------------------------------------------------
    # Capture results
    # --------------------------------------------------------

    $OutputParts = @()

    if (Test-Path $StdOutPath) {

        $OutputParts += Get-Content `
            -Path $StdOutPath `
            -Raw `
            -ErrorAction Stop

    }

    if (Test-Path $StdErrPath) {

        $ErrorText = Get-Content `
            -Path $StdErrPath `
            -Raw `
            -ErrorAction Stop

        if (-not [string]::IsNullOrWhiteSpace($ErrorText)) {
            $OutputParts += $ErrorText
        }

    }

    $OutputText = $OutputParts -join [Environment]::NewLine


    # --------------------------------------------------------
    # Save complete results locally
    # --------------------------------------------------------

    $OutputText | Out-File `
        -FilePath $LogPath `
        -Encoding UTF8 `
        -Force


    # --------------------------------------------------------
    # Return EndpointCleaner results to Intune
    # --------------------------------------------------------

    if (-not (Test-Path -LiteralPath $ResultsPath)) {
        if ($ExitCode -eq 0) { $ExitCode = 1 }
        Write-IntuneOutput -Text "EndpointCleaner: No structured results returned (exit $ExitCode). See local logs."
    }
    else {
        $Report = Get-Content -LiteralPath $ResultsPath -Raw -Encoding UTF8 | ConvertFrom-Json -ErrorAction Stop
        if ($Report.Version -ne '1.0.1' -or @($Report.Tasks).Count -ne $EnabledTasks.Count) {
            throw 'Unexpected result version or task count. See local logs.'
        }
        Write-IntuneOutput -Text (Get-EPCIntuneSummary -Report $Report -ProcessExitCode $ExitCode)
    }

}
catch {

    $ExitCode = 1

    $ErrorMessage = "EndpointCleaner wrapper error: $($_.Exception.Message)"

    Write-IntuneOutput -Text $ErrorMessage

    if (Test-Path $LogDirectory) {

        $ErrorMessage | Out-File `
            -FilePath $LogPath `
            -Encoding UTF8 `
            -Append

    }

}
finally {

    # --------------------------------------------------------
    # Remove temporary execution files
    # --------------------------------------------------------

    foreach ($File in @(
        $ScriptPath,
        $StdOutPath,
        $StdErrPath,
        $ResultsPath
    )) {

        if (Test-Path $File) {

            Remove-Item `
                -Path $File `
                -Force `
                -ErrorAction SilentlyContinue

        }

    }

}

exit $ExitCode
