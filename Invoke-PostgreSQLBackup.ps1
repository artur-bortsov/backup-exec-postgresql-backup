#Requires -Version 5.1

<#
.SYNOPSIS
    Orchestrates a two-stage PostgreSQL backup: pg_basebackup to a staging share
    followed by Veritas Backup Exec archival to long-term storage.

.DESCRIPTION
    Stage 1 – PostgreSQL dump to staging share:
        Connects to the PostgreSQL backup runner server and runs pg_basebackup for every
        instance port supplied via -InstancePorts. Backup files are written to a shared
        staging directory structured as: ShareToBackup\ServerToBackup\Port.
        The pg_basebackup version is auto-detected on the runner (highest installed version).

    Stage 2 – Backup Exec archival:
        Connects to the Backup Exec management server, starts the job named
        [ServerToBackup]-Full, and polls until it finishes.

    Cleanup (separate script):
        After Stage 2 completes, run Remove-PostgreSQLTempBackup.ps1 (or its CMD wrapper)
        to delete the staging directory.

    Credentials (three modes, controlled by CredentialFile in config.json):
        Mode 1 – JSON file with plain-text passwords (set CredentialFile to a JSON path).
        Mode 2 – JSON file with DPAPI-encrypted passwords (set CredentialFile;
                  produce encrypted values with:
                  'password' | ConvertTo-SecureString -AsPlainText -Force | ConvertFrom-SecureString)
        Mode 3 – Current Windows identity (leave CredentialFile empty).
                  In this mode the PSSessionConfiguration on remote servers must already be
                  registered, or RemoteSessionConfigName must be left empty.

    PostgreSQL authentication:
        If PostgreSQLBackupUser is set in config.json, pg_basebackup connects with -U.
        Leave it empty to use PostgreSQL trust authentication (no password required).

.PARAMETER ServerToBackup
    Hostname of the PostgreSQL server to back up.
    Used as the pg_basebackup -h argument and as the staging subdirectory name.

.PARAMETER InstancePorts
    One or more TCP port numbers of the PostgreSQL instances to back up.
    Each instance gets its own subdirectory under the staging path.
    Example: -InstancePorts 5432,5532,5632

.PARAMETER ConfigPath
    Path to the JSON configuration file. Defaults to config.json next to this script.

.NOTES
    Prerequisites – see README.md for full detail:
      - PowerShell 5.1 or later.
      - WinRM enabled on the PostgreSQL backup runner and Backup Exec management servers.
      - pg_basebackup installed on the PostgreSQL backup runner
        (auto-detected from C:\Program Files\PostgreSQL\).
      - Veritas Backup Exec BEMCLI snap-in on the BE management server.
      - PSSessionConfiguration pre-registered on both remote servers (if using RunAs).

.EXAMPLE
    .\Invoke-PostgreSQLBackup.ps1 -ServerToBackup PSQL-TARGET -InstancePorts 5432,5532

.EXAMPLE
    .\Invoke-PostgreSQLBackup.ps1 -ServerToBackup PSQL-TARGET `
        -InstancePorts @("5432","5532") -ConfigPath "D:\Configs\psql.json"
#>

[CmdletBinding()]
param (
    [Parameter(Mandatory = $true)]
    [string]$ServerToBackup,

    [Parameter(Mandatory = $true)]
    [string[]]$InstancePorts,

    [Parameter(Mandatory = $false)]
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Continue'
$script:Version = '1.0.0'


# =============================================================================
# Helper functions
# =============================================================================

function Write-Log {
    <#
    .SYNOPSIS
        Writes a timestamped message to both the console and the log file.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$Message,

        [Parameter(Mandatory = $false)]
        [string]$LogPath
    )

    $line = "$(Get-Date -Format 'yyyy MM dd HH:mm:ss')    $Message"
    Write-Host $line

    if ($LogPath) {
        $line | Out-File -FilePath $LogPath -Append -Encoding UTF8
    }
}


function Get-StoredCredential {
    <#
    .SYNOPSIS
        Builds a PSCredential from a JSON credential entry.
    .DESCRIPTION
        Accepts an object with Username and either Password (plain text) or
        EncryptedPassword (DPAPI hex string from ConvertFrom-SecureString).
        Returns $null if the entry is absent or has no Username.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $false)]
        [PSCustomObject]$CredEntry
    )

    if (-not $CredEntry -or (-not $CredEntry.Username)) { return $null }

    $securePass = if ($CredEntry.EncryptedPassword) {
        # DPAPI-encrypted string – can only be decrypted on the same machine by the same account
        ConvertTo-SecureString $CredEntry.EncryptedPassword
    }
    elseif ($CredEntry.Password) {
        ConvertTo-SecureString $CredEntry.Password -AsPlainText -Force
    }
    else {
        return $null
    }

    return [PSCredential]::new($CredEntry.Username, $securePass)
}


function Register-RemoteSessionConfig {
    <#
    .SYNOPSIS
        Ensures a named PSSessionConfiguration exists on a remote server.
    .DESCRIPTION
        Connects to ComputerName via WinRM and registers the session configuration
        with the specified RunAs credential if it does not already exist.
        The calling account must have local admin rights on ComputerName.
        After first-time registration, WinRM is restarted to apply the change.
    #>
    [CmdletBinding()]
    param (
        [Parameter(Mandatory = $true)]
        [string]$ComputerName,

        [Parameter(Mandatory = $true)]
        [string]$ConfigName,

        [Parameter(Mandatory = $true)]
        [System.Management.Automation.PSCredential]$RunAsCredential
    )

    Invoke-Command -ComputerName $ComputerName -ScriptBlock {
        param ($Name, $Cred)

        $existing = Get-PSSessionConfiguration -Name $Name -ErrorAction SilentlyContinue
        if (-not $existing) {
            Register-PSSessionConfiguration `
                -Name $Name `
                -RunAsCredential $Cred `
                -Force | Out-Null

            # Restart WinRM so the new configuration becomes immediately available
            Restart-Service -Name WinRM -Force
        }
    } -ArgumentList $ConfigName, $RunAsCredential
}


# =============================================================================
# Initialization: load and validate configuration
# =============================================================================

if (-not (Test-Path $ConfigPath)) {
    Write-Error "Configuration file not found: $ConfigPath"
    exit 1
}

$config = Get-Content -Path $ConfigPath -Raw | ConvertFrom-Json

$shareToBackup       = $config.ShareToBackup
$psqlBackupUser      = $config.PostgreSQLBackupUser     # optional – empty = trust mode
$backupRunnerServer  = $config.PostgreSQLBackupServer
$beManagementServer  = $config.BackupExecManagementServer
$sessionConfigName   = $config.RemoteSessionConfigName  # optional – empty = no RunAs session
$maxJobDurationHours = [double]$config.MaxBEJobDurationHours
$logPath             = $config.LogPath

# The Backup Exec job name is always derived from the server parameter, never stored in config
$beJobName = "$ServerToBackup-Full"

$notificationConfig = @{
    Enabled    = [bool]$config.Notification.Enabled
    SMTPServer = $config.Notification.SMTPServer
    SMTPPort   = [int]$config.Notification.SMTPPort
    UseSSL     = [bool]$config.Notification.UseSSL
    From       = $config.Notification.From
    MailTo     = $config.Notification.MailTo
}

# Load the notification module
Import-Module (Join-Path $PSScriptRoot 'Modules\NotificationManager.psm1') -Force

# Ensure the log directory exists before the first write
$logDirectory = Split-Path $logPath -Parent
if ($logDirectory -and -not (Test-Path $logDirectory)) {
    New-Item -Path $logDirectory -ItemType Directory -Force | Out-Null
}

# ─────────────────────────────────────────────────────────────────────────────
# Load credentials from the single JSON credential file (if configured).
#
# File format (see credentials.example.json):
#   {
#     "ServiceAccount": { "Username": "DOMAIN\\svc", "Password": "plain" },
#     "SMTP":           { "Username": "smtp-user",   "Password": "plain" }
#   }
# Use "EncryptedPassword" instead of "Password" for DPAPI-encrypted values.
# Leave CredentialFile empty in config.json to run as the current Windows identity.
# ─────────────────────────────────────────────────────────────────────────────

$serviceCredential = $null
$smtpCredential    = $null

if ($config.CredentialFile) {
    # Resolve a relative path against the script directory so that placing
    # credentials.json next to the script always works regardless of the
    # working directory from which the script is called.
    $credFilePath = $config.CredentialFile
    if (-not [System.IO.Path]::IsPathRooted($credFilePath)) {
        $credFilePath = Join-Path $PSScriptRoot $credFilePath
    }

    if (-not (Test-Path $credFilePath)) {
        Write-Error "Credential file not found: $credFilePath"
        Write-Error "Copy credentials.example.json to credentials.json (next to the script) and fill in the values."
        exit 1
    }
    $creds             = Get-Content -Path $credFilePath -Raw | ConvertFrom-Json
    $serviceCredential = Get-StoredCredential -CredEntry $creds.ServiceAccount
    $smtpCredential    = Get-StoredCredential -CredEntry $creds.SMTP
}

Write-Log -Message "PostgreSQL backup pipeline started." -LogPath $logPath
Write-Log -Message "Target server: $ServerToBackup | Ports: $($InstancePorts -join ', ')" -LogPath $logPath
Write-Log -Message "Backup Exec job: $beJobName" -LogPath $logPath

if (-not $serviceCredential) {
    Write-Log -Message "No service account credential configured. Using current Windows identity." -LogPath $logPath
}
if (-not $psqlBackupUser) {
    Write-Log -Message "PostgreSQLBackupUser is empty – using PostgreSQL trust authentication." -LogPath $logPath
}


# =============================================================================
# Stage 1: pg_basebackup to the staging share
# =============================================================================

[DateTime]$stage1Start = Get-Date
Write-Log -Message "Stage 1 started: PostgreSQL backup to staging share." -LogPath $logPath

# Auto-register the PSSessionConfiguration on the backup runner when a service account
# credential is available. In current-identity mode the session config must already be
# registered on the remote server (or leave RemoteSessionConfigName empty).
if ($serviceCredential -and $sessionConfigName) {
    Register-RemoteSessionConfig `
        -ComputerName $backupRunnerServer `
        -ConfigName $sessionConfigName `
        -RunAsCredential $serviceCredential
}

$stage1ScriptBlock = {

    # Auto-detect the highest installed pg_basebackup version on this server.
    # pg_basebackup must be from a version >= the PostgreSQL server being backed up.
    $pgBaseDir  = "C:\Program Files\PostgreSQL"
    $pgVersions = Get-ChildItem $pgBaseDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -match '^\d+$' -and (Test-Path "$($_.FullName)\bin\pg_basebackup.exe") } |
        Sort-Object { [int]$_.Name } -Descending

    if (-not $pgVersions) {
        throw "pg_basebackup.exe not found under '$pgBaseDir'. Install PostgreSQL Client Tools."
    }

    $pgBaseBackupExe = "$($pgVersions[0].FullName)\bin\pg_basebackup.exe"
    Write-Host "Using pg_basebackup: $pgBaseBackupExe"

    $stagingPath = "$Using:shareToBackup$Using:ServerToBackup"
    $failed      = @()

    # Remove stale staging data for this server to ensure a clean backup
    if (Test-Path $stagingPath) {
        try {
            Remove-Item $stagingPath -Recurse -Force -Confirm:$false -ErrorAction Stop
        }
        catch {
            Write-Host "Failed to clean staging directory '$stagingPath': $_"
            return @('__CLEANUP_FAILED__')
        }
    }

    $dateLabel = Get-Date -Format 'yyyyMMdd'

    # Back up each PostgreSQL instance identified by its TCP port
    foreach ($port in $Using:InstancePorts) {
        $portStagingPath = "$stagingPath\$port"
        New-Item -Path $portStagingPath -ItemType Directory -Force | Out-Null

        # Build pg_basebackup argument list; omit -U when using trust authentication
        $pgArgs = @(
            '-h', $Using:ServerToBackup,
            '-p', $port,
            '-c', 'fast',
            '-l', "PSQLBackup $dateLabel $Using:ServerToBackup",
            '-D', $portStagingPath
        )
        if ($Using:psqlBackupUser) {
            $pgArgs += @('-U', $Using:psqlBackupUser)
        }

        & $pgBaseBackupExe @pgArgs

        if ($LASTEXITCODE -ne 0) {
            Write-Host "pg_basebackup failed for port $port (exit code: $LASTEXITCODE)."
            $failed += $port
        }
    }

    return $failed
}

$stage1InvokeParams = @{ ComputerName = $backupRunnerServer; ScriptBlock = $stage1ScriptBlock }
if ($sessionConfigName) { $stage1InvokeParams.ConfigurationName = $sessionConfigName }
$failedPorts = Invoke-Command @stage1InvokeParams

# Poll the backup runner until no pg_basebackup processes for this server remain.
# Guards against processes that outlive the Invoke-Command timeout.
$runningBackups = Get-CimInstance -Class Win32_Process -ComputerName $backupRunnerServer |
    Where-Object { $_.Name -like 'pg_basebackup.exe' -and $_.CommandLine -like "*$ServerToBackup*" }

while ($runningBackups) {
    Write-Log -Message "pg_basebackup still running. Waiting 5 minutes..." -LogPath $logPath
    Start-Sleep -Seconds 300
    $runningBackups = Get-CimInstance -Class Win32_Process -ComputerName $backupRunnerServer |
        Where-Object { $_.Name -like 'pg_basebackup.exe' -and $_.CommandLine -like "*$ServerToBackup*" }
}

[DateTime]$stage2Start = Get-Date
Write-Log -Message "Stage 1 duration: $(($stage2Start - $stage1Start).TotalMinutes) minutes." -LogPath $logPath

# Secondary check: pg_basebackup creates a .done sentinel in the WAL archive status
# directory upon successful completion. Verify each port has one.
if ($failedPorts.Count -eq 0) {
    [int]$confirmedCount = 0
    foreach ($port in $InstancePorts) {
        if (Test-Path "$shareToBackup$ServerToBackup\$port\pg_wal\archive_status\*.done") {
            $confirmedCount++
        }
    }

    if ($confirmedCount -lt $InstancePorts.Count) {
        $failedPorts = $InstancePorts | Where-Object {
            -not (Test-Path "$shareToBackup$ServerToBackup\$_\pg_wal\archive_status\*.done")
        }
        Write-Log -Message "Warning: WAL sentinel files missing for ports: $($failedPorts -join ', ')." -LogPath $logPath
    }
}

if ($failedPorts.Count -gt 0) {
    $errorDetail = "Failed ports: $($failedPorts -join ', ')"
    Write-Log -Message "Stage 1 FAILED. $errorDetail" -LogPath $logPath

    $notificationBody = "$(Get-Date -Format 'yyyy MM dd HH:mm:ss') " +
        "pg_basebackup error on server '$ServerToBackup'. $errorDetail. Log: $logPath"
    Send-BackupNotification `
        -Subject "$ServerToBackup - PostgreSQL backup error" `
        -Body $notificationBody `
        -NotificationConfig $notificationConfig `
        -SmtpCredential $smtpCredential

    exit 1
}

Write-Log -Message "Stage 1 succeeded: all $($InstancePorts.Count) instance(s) backed up." -LogPath $logPath


# =============================================================================
# Stage 2: Trigger Backup Exec job to archive the staging share
# =============================================================================

Write-Log -Message "Stage 2 started: Backup Exec job '$beJobName'." -LogPath $logPath

if ($serviceCredential -and $sessionConfigName) {
    Register-RemoteSessionConfig `
        -ComputerName $beManagementServer `
        -ConfigName $sessionConfigName `
        -RunAsCredential $serviceCredential
}

$stage2ScriptBlock = {
    $failed = $false

    # Load the Backup Exec PowerShell snap-in (BEMCLI)
    Get-BECommand | Out-Null

    # Retrieve the Backup Exec job with up to 3 retries to tolerate transient delays
    $attempts = 0
    $beJob    = $null
    while ($attempts -lt 3 -and -not $beJob) {
        $attemptNumber = $attempts + 1
        Write-Host "Attempt $attemptNumber of 3: retrieving Backup Exec job '$Using:beJobName'."
        $beJob = Get-BEJob -Name $Using:beJobName

        if (-not $beJob) {
            Write-Host "Attempt $attemptNumber failed. Waiting 5 minutes before next attempt."
            Start-Sleep -Seconds 300
            $attempts++
        }
    }

    if (-not $beJob) {
        Write-Host "Backup Exec server or job '$Using:beJobName' is not available after 3 attempts."
        return $true
    }

    # Start the Backup Exec job
    Get-BEJob -Name $Using:beJobName | Start-BEJob -Confirm:$false -Force | Out-Null

    # Allow the job time to initialize before the first status poll
    Start-Sleep -Seconds 180

    $jobStartTime = Get-Date
    $beJob = Get-BEJob -Name $Using:beJobName

    # Poll every 5 minutes until the job finishes or exceeds the maximum allowed duration
    while ($beJob.IsActive -eq $true) {
        $elapsedHours = ($(Get-Date) - $jobStartTime).TotalHours

        if ($elapsedHours -gt $Using:maxJobDurationHours) {
            Write-Host "Backup Exec job exceeded the maximum allowed duration of $Using:maxJobDurationHours hours."
            $failed = $true
            break
        }

        Start-Sleep -Seconds 300
        $beJob = Get-BEJob -Name $Using:beJobName

        if (-not $beJob) {
            Write-Host "Backup Exec job '$Using:beJobName' is no longer retrievable."
            $failed = $true
            break
        }
    }

    return $failed
}

$stage2InvokeParams = @{ ComputerName = $beManagementServer; ScriptBlock = $stage2ScriptBlock }
if ($sessionConfigName) { $stage2InvokeParams.ConfigurationName = $sessionConfigName }
$beJobFailed = Invoke-Command @stage2InvokeParams

[DateTime]$pipelineEnd = Get-Date
Write-Log -Message "Stage 2 duration: $(($pipelineEnd - $stage2Start).TotalMinutes) minutes." -LogPath $logPath

if ($beJobFailed -eq $true) {
    Write-Log -Message "Stage 2 FAILED." -LogPath $logPath

    $notificationBody = "$(Get-Date -Format 'yyyy MM dd HH:mm:ss') " +
        "Backup Exec job '$beJobName' error for server '$ServerToBackup'. Log: $logPath"
    Send-BackupNotification `
        -Subject "$ServerToBackup - Backup Exec job error" `
        -Body $notificationBody `
        -NotificationConfig $notificationConfig `
        -SmtpCredential $smtpCredential

    exit 1
}

$totalMinutes = ($pipelineEnd - $stage1Start).TotalMinutes
Write-Log -Message "Backup pipeline completed successfully. Total duration: $totalMinutes minutes." -LogPath $logPath
Write-Log -Message "Run Remove-PostgreSQLTempBackup.ps1 -ServerToBackup $ServerToBackup to clean staging." -LogPath $logPath
