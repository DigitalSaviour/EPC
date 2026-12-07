#Requires -Version 5.1

<#
.SYNOPSIS
    Intune Remediation wrapper for EndpointCleaner.ps1

.DESCRIPTION
    Downloads EndpointCleaner from GitHub and executes it
    with -noGui always enabled.

    -WhatIf can be enabled or disabled using the configuration
    variable below.

    Captures script output, writes full logs locally, and
    returns output to Intune Remediations.

.NOTES
    Run as SYSTEM using 64-bit PowerShell.
#>

# ============================================================
# CONFIGURATION
# ============================================================

# Enable or disable WhatIf mode
# $true  = Simulation only
# $false = Perform actual cleanup
$EnableWhatIf = $true

# EndpointCleaner source
$ScriptUrl = "https://raw.githubusercontent.com/DigitalSaviour/EPC/main/EndpointCleaner.ps1"

# Logging
$LogDirectory = Join-Path $env:ProgramData "EndpointCleaner\Logs"

# Maximum characters returned to Intune
$MaxIntuneOutput = 2048

# ============================================================
# INITIALISATION
# ============================================================

$ErrorActionPreference = "Stop"

$ScriptDirectory = Join-Path $env:ProgramData "EndpointCleaner"
$ScriptPath = Join-Path $ScriptDirectory "EndpointCleaner.ps1"

$TimeStamp = Get-Date -Format "yyyyMMdd_HHmmss"
$LogPath = Join-Path $LogDirectory "EndpointCleaner_$TimeStamp.log"

$ExitCode = 1

try {

    # Create directories
    New-Item -Path $ScriptDirectory `
        -ItemType Directory `
        -Force | Out-Null

    New-Item -Path $LogDirectory `
        -ItemType Directory `
        -Force | Out-Null

    # ========================================================
    # DOWNLOAD ENDPOINTCLEANER
    # ========================================================

    Invoke-WebRequest `
        -Uri $ScriptUrl `
        -OutFile $ScriptPath `
        -UseBasicParsing `
        -ErrorAction Stop

    # ========================================================
    # BUILD SCRIPT PARAMETERS
    # ========================================================

    # -noGui is ALWAYS enabled
    $ScriptArguments = @("-noGui")

    # Add -WhatIf if enabled
    if ($EnableWhatIf) {
        $ScriptArguments += "-WhatIf"
    }

    # ========================================================
    # EXECUTE ENDPOINTCLEANER
    # ========================================================

    # Reset LASTEXITCODE
    $global:LASTEXITCODE = $null

    # Capture all output streams
    $Results = & $ScriptPath @ScriptArguments *>&1

    # Capture exit code immediately
    $ScriptExitCode = $LASTEXITCODE

    # ========================================================
    # PROCESS RESULTS
    # ========================================================

    $OutputText = $Results |
        Out-String -Width 4096

    # Save complete output locally
    $OutputText | Out-File `
        -FilePath $LogPath `
        -Encoding UTF8 `
        -Force

    # ========================================================
    # RETURN RESULTS TO INTUNE
    # ========================================================

    # Trim output if it exceeds Intune's limit
    if ($OutputText.Length -gt $MaxIntuneOutput) {

        $OutputText = $OutputText.Substring(
            $OutputText.Length - $MaxIntuneOutput
        )
    }

    Write-Output $OutputText

    # ========================================================
    # EXIT CODE HANDLING
    # ========================================================

    if ($null -ne $ScriptExitCode) {
        $ExitCode = [int]$ScriptExitCode
    }
    else {
        $ExitCode = 0
    }

}
catch {

    $ErrorMessage = "EndpointCleaner wrapper error: $($_.Exception.Message)"

    Write-Output $ErrorMessage

    # Log errors
    if (Test-Path $LogDirectory) {
        $ErrorMessage | Out-File `
            -FilePath $LogPath `
            -Encoding UTF8 `
            -Append
    }

    $ExitCode = 1

}
finally {

    # Remove downloaded script
    if (Test-Path $ScriptPath) {
        Remove-Item `
            -Path $ScriptPath `
            -Force `
            -ErrorAction SilentlyContinue
    }

}

exit $ExitCode
