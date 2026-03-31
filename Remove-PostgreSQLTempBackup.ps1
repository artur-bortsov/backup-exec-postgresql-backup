#Requires -Version 5.1

<#
.SYNOPSIS
    Removes the PostgreSQL staging backup directory after successful Backup Exec archival.

.DESCRIPTION
    Combines the ShareToBackup path from config.json with the ServerToBackup parameter
    to determine the staging directory, then deletes it recursively.

    Designed usage scenarios:
      1. Backup Exec post-job command (Success condition) – recommended:
             powershell.exe -NonInteractive -ExecutionPolicy Bypass
                 -File "\\SERVER\Share\Scripts\Remove-PostgreSQLTempBackup.ps1"
                 -ServerToBackup PSQL-TARGET-SERVER
         Use the CMD wrapper (Remove-PostgreSQLTempBackup.cmd) when running
         from Backup Exec to get version checks and logging out of the box.

      2. Windows Task Scheduler task – scheduled after the BE job window.

      3. Manual invocation after verifying the Backup Exec job result.

.PARAMETER ServerToBackup
    Hostname of the PostgreSQL server whose staging backup should be removed.
    Must match the ServerToBackup value used during the backup run.

.PARAMETER ConfigPath
    Path to the JSON configuration file. Defaults to config.json next to this script.

.EXAMPLE
    .\Remove-PostgreSQLTempBackup.ps1 -ServerToBackup PSQL-TARGET-SERVER

.EXAMPLE
    .\Remove-PostgreSQLTempBackup.ps1 -ServerToBackup PSQL-TARGET-SERVER `
        -ConfigPath "D:\Configs\psql-backup-config.json"
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$ServerToBackup,

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Continue'

function Write-TimestampedMessage {
    param ([string]$Message)
    Write-Host "$(Get-Date -Format 'yyyy MM dd HH:mm:ss')    $Message"
}


if (-not (Test-Path $ConfigPath)) {
    Write-Error "Configuration file not found: $ConfigPath"
    exit 1
}

$config      = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json
$stagingPath = "$($config.ShareToBackup)$ServerToBackup"

Write-TimestampedMessage "Starting cleanup. Target server: $ServerToBackup"
Write-TimestampedMessage "Staging path: $stagingPath"

if (-not (Test-Path $stagingPath)) {
    Write-TimestampedMessage "Staging directory not found (already removed or never created): $stagingPath"
    exit 0
}

try {
    Remove-Item -Path $stagingPath -Recurse -Force -Confirm:$false -ErrorAction Stop
    Write-TimestampedMessage "Staging directory successfully removed: $stagingPath"
}
catch {
    Write-Error "Failed to remove staging directory '$stagingPath': $_"
    exit 1
}
