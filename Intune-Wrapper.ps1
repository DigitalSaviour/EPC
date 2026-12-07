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

    Captures stdout/stderr, writes complete local logs,
    and returns EndpointCleaner output to Intune.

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

$ScriptUrl = "https://raw.githubusercontent.com/DigitalSaviour/EPC/v1.0.0/EndpointCleaner.ps1"

$BaseDirectory = Join-Path $env:ProgramData "EndpointCleaner"

$LogDirectory = Join-Path $BaseDirectory "Logs"

$ScriptPath = Join-Path $BaseDirectory "EndpointCleaner.ps1"

$MaxIntuneOutput = 2048


# ============================================================
# INITIALISATION
# ============================================================

$ErrorActionPreference = "Stop"

$TimeStamp = Get-Date -Format "yyyyMMdd_HHmmss"

$LogPath = Join-Path $LogDirectory "EndpointCleaner_$TimeStamp.log"

$StdOutPath = Join-Path $LogDirectory "stdout_$TimeStamp.tmp"

$StdErrPath = Join-Path $LogDirectory "stderr_$TimeStamp.tmp"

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

    param(
        [string]$Text
    )

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return
    }

    # Keep the final portion of the output.
    # This is where EndpointCleaner normally reports results.

    if ($Text.Length -gt $MaxIntuneOutput) {

        $Text = $Text.Substring(
            $Text.Length - $MaxIntuneOutput
        )

    }

    Write-Output $Text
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
        -ErrorAction Stop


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

    if ([string]::IsNullOrWhiteSpace($OutputText)) {

        Write-Output "EndpointCleaner produced no console output. Exit code: $ExitCode"

    }
    else {

        Write-IntuneOutput -Text $OutputText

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
        $StdErrPath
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
