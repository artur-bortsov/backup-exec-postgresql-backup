# PostgreSQL Backup with Veritas Backup Exec

![PostgreSQL Backup with Veritas Backup Exec](assets/project-thumbnail.svg)

A **PowerShell** script that automates a two-stage **PostgreSQL** backup pipeline on Windows:
`pg_basebackup` streams a hot base backup to a shared staging directory, then
**Veritas Backup Exec** archives it to long-term storage — all orchestrated over
**WinRM** with optional DPAPI-secured credentials.

1. **Stage 1 – pg_basebackup to staging share**: Connects to the PostgreSQL backup runner
   and runs `pg_basebackup` for each instance port supplied as a script parameter.
   The `pg_basebackup` version is **auto-detected** (highest version installed on the runner).
   Files are written to `ShareToBackup\ServerToBackup\Port`.
2. **Stage 2 – Backup Exec archival** *(starts only after Stage 1 completes)*: Triggers
   the Veritas Backup Exec job named `[ServerToBackup]-Full` on the management server
   and polls until it finishes.
3. **Cleanup**: Backup Exec calls `Remove-PostgreSQLTempBackup.cmd` as a post-job
   command (Success condition), which removes the staging directory via PowerShell.

The script is **multi-job**: one `config.json` is shared by all backup jobs.
Per-server parameters (`-ServerToBackup`, `-InstancePorts`) are passed at invocation time.

---

## Architecture

```
 Orchestration machine (Jenkins / Windows Task Scheduler)
 ┌──────────────────────────────────────────────────────────────┐
 │  Invoke-PostgreSQLBackup.ps1  -ServerToBackup <hostname>     │
 │     -InstancePorts 5432,5532,...                             │
 │  Reads: config.json  ·  Notifies: SMTP on failure            │
 └──────────────────────────┬───────────────────────────────────┘
                            │
                            │  Stage 1 — Invoke-Command (WinRM)
                            │  -ConfigurationName <RemoteSessionConfigName>
                            ▼
 ┌──────────────────────────────────────────────────────────────┐
 │  PostgreSQL Backup Runner                                    │
 │  pg_basebackup.exe  (auto-detected: highest installed ver.)  │
 │  one run per port in -InstancePorts                          │
 └──────────────────────────┬───────────────────────────────────┘
                            │ writes
                            ▼
 ┌──────────────────────────────────────────────────────────────┐
 │  Shared Staging Directory                                    │
 │  \\STAGING-SERVER\Share\<SERVER>\<PORT>\                     │
 └──────────────────────────┬───────────────────────────────────┘
                            │
                            │  Stage 2 — Invoke-Command (WinRM)  ← after Stage 1
                            │  -ConfigurationName <RemoteSessionConfigName>
                            ▼  reads + archives
 ┌──────────────────────────────────────────────────────────────┐
 │  Backup Exec Management Server                               │
 │  BEMCLI: Start-BEJob <SERVER>-Full  →  polls until complete  │
 └──────────────────────────┬───────────────────────────────────┘
                            │
                            │  BE post-job command — Success condition
                            │  runs locally on the Backup Exec management server
                            ▼
         Remove-PostgreSQLTempBackup.cmd SERVER-NAME
         → deletes \\STAGING-SERVER\Share\<SERVER>\
```

---

## Project Structure

```
backup-exec-postgresql-backup/
├── config.json                      # Shared configuration for all jobs
├── credentials.example.json         # Template – committed, no real passwords
├── credentials.json                 # Your passwords – NOT committed (.gitignore)
├── Invoke-PostgreSQLBackup.ps1      # Main orchestration script (Stage 1 + Stage 2)
├── Remove-PostgreSQLTempBackup.ps1  # Staging directory cleanup script
├── Remove-PostgreSQLTempBackup.cmd  # CMD wrapper for the PS cleanup script
├── Modules/
│   └── NotificationManager.psm1    # SMTP email notification module
└── README.md
```

---

## Prerequisites

| Component | Requirement |
|-----------|-------------|
| PowerShell | 5.1 or later on the orchestration machine |
| WinRM | Enabled on the PostgreSQL backup runner and Backup Exec management servers |
| pg_basebackup | Installed on the backup runner (auto-detected, highest version wins) |
| Veritas Backup Exec | BEMCLI snap-in on the BE management server |
| PSSessionConfiguration | Pre-registered RunAs config on both remote servers (see Step 3) |
| Network | Orchestration machine → backup runner + BE server (WinRM 5985/5986) |

### Required permissions

- **Staging share**: write + delete for the RunAs service account
- **PostgreSQL backup runner**: WinRM access for the caller; pg_basebackup must be able to connect to the target server
- **BE management server**: WinRM access for the caller; RunAs account must have BE job start permissions

---

## Installation

### Step 1 – Copy the scripts to the orchestration machine

Place the project directory on the machine that will run the backup
(Jenkins agent or the machine whose Task Scheduler triggers the job).

### Step 2 – Enable WinRM on remote servers

On each remote server (backup runner and BE management server), in an elevated PowerShell:

```powershell
Enable-PSRemoting -Force
Set-Item WSMan:\localhost\Service\Auth\Negotiate -Value $true
```

### Step 2b – Configure the PostgreSQL Backup Runner

The server in `PostgreSQLBackupServer` runs `pg_basebackup.exe`. Install PostgreSQL
client tools on it.

**Which version?**

`pg_basebackup` must be from a version **≥** the PostgreSQL server being backed up.
The script auto-detects and uses the **highest version installed** under
`C:\Program Files\PostgreSQL\`. Install multiple versions if you back up servers
running different PostgreSQL major versions.

**Installation:**

1. Download from https://www.postgresql.org/download/windows/ (EDB installer recommended).
2. Select only **Command Line Tools** — a full server install is not required.
3. Verify: `& "C:\Program Files\PostgreSQL\16\bin\pg_basebackup.exe" --version`

**pg_basebackup authentication — pgpass file:**

For the RunAs service account on the backup runner, create
`%APPDATA%\postgresql\pgpass.conf` with the password for `PostgreSQLBackupUser`:

```
PSQL-TARGET-SERVER:*:replication:psql-backup-user:YourPassword
```

Leave `PostgreSQLBackupUser` empty in `config.json` to use PostgreSQL **trust
authentication** (no password required, but requires appropriate `pg_hba.conf` setup).

**PostgreSQL server (`ServerToBackup`) — authentication setup:**

**Option A — password authentication (recommended):**

```sql
CREATE ROLE psql-backup-user REPLICATION LOGIN PASSWORD 'YourPassword';
```

`pg_hba.conf`:
```
host  replication  psql-backup-user  BACKUP-RUNNER-IP/32  scram-sha-256
```

Store the password in `pgpass.conf` on the backup runner (see above).

**Option B — trust authentication (no password):**

Suitable when the backup runner IP is tightly controlled and you prefer not to
manage `pgpass.conf` passwords.

```sql
-- Option B-1: named role (leave PostgreSQLBackupUser set in config.json)
CREATE ROLE psql-backup-user REPLICATION LOGIN;
-- pg_hba.conf:
-- host  replication  psql-backup-user  BACKUP-RUNNER-IP/32  trust

-- Option B-2: OS user (leave PostgreSQLBackupUser EMPTY in config.json)
-- pg_hba.conf — grants replication from the backup runner to any user:
-- host  replication  all  BACKUP-RUNNER-IP/32  trust
```

With Option B-2, `pg_basebackup` connects using the Windows username of the
RunAs service account — no `-U` flag is passed, no `pgpass.conf` is needed.

Apply changes: `SELECT pg_reload_conf();`

### Step 3 – Pre-register PSSessionConfiguration on remote servers

The session configuration allows commands to run under a dedicated service account
(solving the PowerShell double-hop credential issue for network share access).
Run **once** on **each** remote server in an elevated PowerShell session:

```powershell
$svcCred = Get-Credential -Message "Enter backup service account credentials"
Register-PSSessionConfiguration `
    -Name "BackupSvcSession" `
    -RunAsCredential $svcCred `
    -Force
Restart-Service -Name WinRM -Force
```

Set `RemoteSessionConfigName` in `config.json` to the name used above (e.g. `"BackupSvcSession"`).

> Leave `RemoteSessionConfigName` empty to skip RunAs entirely and run as the calling
> user. This requires the calling user to have direct access to the staging share
> (no double-hop issue, or delegation configured).

### Step 4 – Create the credentials file

Copy `credentials.example.json` to **`credentials.json`** in the **same directory as
`Invoke-PostgreSQLBackup.ps1`**. The file is excluded from source control by `.gitignore`.

```
backup-exec-postgresql-backup/
├── Invoke-PostgreSQLBackup.ps1
├── config.json
├── credentials.json          ← create this from credentials.example.json
├── credentials.example.json  ← committed template, do not put real passwords here
...
```

`config.json` references it as `"CredentialFile": "credentials.json"` (relative path;
the script resolves it against its own directory automatically).

#### Format — plain-text passwords (simpler)

```json
{
  "ServiceAccount": {
    "Username": "",
    "Password": "",
    "EncryptedPassword": ""
  },
  "SMTP": {
    "Username": "smtp-sender@example.com",
    "Password": "plain-text-smtp-password",
    "EncryptedPassword": ""
  }
}
```

#### Format — DPAPI-encrypted passwords (more secure)

Encrypted values are tied to the **machine and Windows account** that created them;
they cannot be decrypted on another machine or by another user.

Generate an encrypted password:
```powershell
'YourPassword' | ConvertTo-SecureString -AsPlainText -Force | ConvertFrom-SecureString
# Paste the resulting hex string into EncryptedPassword below
```

```json
{
  "ServiceAccount": {
    "Username": "",
    "Password": "",
    "EncryptedPassword": ""
  },
  "SMTP": {
    "Username": "smtp-sender@example.com",
    "Password": "",
    "EncryptedPassword": "01000000d08c9ddf0115d1118c7a00c04...hex..."
  }
}
```

**Field notes:**
- `ServiceAccount` — leave `Username` empty if the PSSessionConfiguration is already
  pre-registered (no auto-registration needed); the WinRM connection uses the current identity.
- `SMTP` — leave `Username` empty for an anonymous SMTP relay.
- Use either `Password` or `EncryptedPassword`, not both; `EncryptedPassword` takes priority.
- Leave `CredentialFile` empty in `config.json` to skip the file entirely and run as the
  current Windows identity (no SMTP authentication either).

### Running without a credentials file — Windows identity mode

The cleanest deployment in an Active Directory environment is to skip `credentials.json`
entirely and rely on a properly configured service account.

**Requirements:**

- The PSSessionConfiguration is **pre-registered once** on both remote servers (Step 3)
  under a service account that has write + delete access to the staging share.
- The scheduled task or Jenkins agent runs as any account with WinRM access to the remote
  servers (not necessarily the same service account).
- `CredentialFile` is empty in `config.json` — auto-registration is skipped, but the
  pre-registered `RemoteSessionConfigName` is still used for the WinRM sessions.

```json
{
  "CredentialFile": "",
  "RemoteSessionConfigName": "BackupSvcSession"
}
```

No credential storage on the orchestration machine. WinRM sessions run under the
pre-registered service account (resolves the double-hop share access issue).
For SMTP notifications add an SMTP-only `credentials.json` if your relay requires
authentication; otherwise use an anonymous relay.

### Step 5 – (Optional) Configure SMTP notification

Fill in the `Notification` section of `config.json`:
- **Port 587** with `"UseSSL": true` for STARTTLS.
- SMTP credentials go into `credentials.json` under the `SMTP` key (see Step 4).

### Step 6 – Configure config.json

Edit `config.json` with values for your environment. See the
[Configuration Reference](#configuration-reference) below.

### Step 7 – Deploy cleanup scripts to the Backup Exec management server

Backup Exec runs post-job commands **locally on the Backup Exec media server**.
Use a local path on that server — do not use admin shares (`\\\\SERVER\\C$\\...`).

Copy the following files to a local directory on the **Backup Exec management server**,
for example `C:\Scripts\backup-exec-postgresql-backup\`:
- `Remove-PostgreSQLTempBackup.cmd`
- `Remove-PostgreSQLTempBackup.ps1`
- `config.json`

### Step 8 – Test

```powershell
.\Invoke-PostgreSQLBackup.ps1 -ServerToBackup PSQL-TARGET -InstancePorts 5432,5532
```

Check the log file defined in `LogPath`.

---

## Configuration Reference

| Key | Description |
|-----|-------------|
| `ShareToBackup` | Base path of the staging share **with trailing backslash**. Full path per instance: `ShareToBackup\ServerToBackup\Port`. |
| `PostgreSQLBackupUser` | PostgreSQL user with `REPLICATION` privilege. Leave empty for trust authentication (no `-U` flag). |
| `PostgreSQLBackupServer` | Hostname of the server where `pg_basebackup` runs. Version is auto-detected. |
| `BackupExecManagementServer` | Hostname of the Veritas Backup Exec management server. |
| `CredentialFile` | Path to `credentials.json`. A relative path is resolved from the script's directory — use `credentials.json` to place it next to the script. Leave empty to use the current Windows identity (no SMTP auth). |
| `RemoteSessionConfigName` | Name of the pre-registered PSSessionConfiguration on both remote servers. Leave empty to skip RunAs session handling. |
| `MaxBEJobDurationHours` | Hours before the BE job is declared timed out. Default: `48`. |
| `LogPath` | Absolute path to the log file. Parent directory is created automatically. |
| `Notification.Enabled` | `false` to suppress all email notifications. |
| `Notification.SMTPServer` | SMTP relay hostname or IP. |
| `Notification.SMTPPort` | SMTP port (`587` for STARTTLS, `25` for plain relay). |
| `Notification.UseSSL` | `true` for STARTTLS on port 587. |
| `Notification.From` | Sender address. |
| `Notification.MailTo` | Recipient(s) for error notifications. Accepts a single string or a JSON array for multiple addresses: `["a@example.com", "b@example.com"]`. |

---

## Running the Backup

### Invocation syntax

```powershell
.\Invoke-PostgreSQLBackup.ps1 -ServerToBackup <hostname> -InstancePorts <port>[,<port>,...] [-ConfigPath <path>]
```

`BEJobName` is always auto-derived as `[ServerToBackup]-Full`.

### Option A – Windows Task Scheduler (recommended)

```powershell
$action = New-ScheduledTaskAction `
    -Execute 'powershell.exe' `
    -Argument '-NonInteractive -ExecutionPolicy Bypass -File "C:\Scripts\backup-exec-postgresql-backup\Invoke-PostgreSQLBackup.ps1" -ServerToBackup PSQL-TARGET -InstancePorts 5432,5532,5632'

$trigger  = New-ScheduledTaskTrigger -Weekly -DaysOfWeek Monday,Tuesday,Wednesday,Thursday,Friday -At 23:00

$principal = New-ScheduledTaskPrincipal `
    -UserId "DOMAIN\orchestration-account" -LogonType Password -RunLevel Highest

Register-ScheduledTask -TaskName "PostgreSQL-BackupExec" `
    -Action $action -Trigger $trigger -Principal $principal
```

> Uncheck **"Stop the task if it runs longer than"** in Settings — backups can take many hours.

### Option B – Jenkins

Add a **Windows PowerShell** build step:

```powershell
.\Invoke-PostgreSQLBackup.ps1 -ServerToBackup PSQL-TARGET -InstancePorts 5432,5532,5632
```

Trigger: **Build periodically** → `00 23 * * 1-5`

> Do not use Backup Exec's Pre-command for the main script — the pre-command timeout
> (300 min) is too short for large databases.

---

## Staging Directory Cleanup

`Remove-PostgreSQLTempBackup.cmd` is the recommended way to trigger cleanup.
It verifies PowerShell availability, checks privileges, logs to `cleanup.log`
next to the script, and calls the PS script.

### Backup Exec post-job command (Success condition) — recommended

> **Note:** Backup Exec post-job commands execute **locally on the Backup Exec media
> server**. Always specify a local path — admin shares (`\\\\SERVER\\C$\\...`) are not
> necessary and are often restricted by policy.

In the Backup Exec console, open the job → **Schedule** → **Advanced** → **Run command after job**:
- **Condition**: Success
- **Command** (local path on the Backup Exec server):
  ```
  C:\Scripts\backup-exec-postgresql-backup\Remove-PostgreSQLTempBackup.cmd PSQL-TARGET-SERVER
  ```

To use a non-default `config.json` location, pass it as a second argument:
```
C:\Scripts\backup-exec-postgresql-backup\Remove-PostgreSQLTempBackup.cmd PSQL-TARGET-SERVER "D:\Configs\config.json"
```

### Manual or scheduled run

```powershell
.\Remove-PostgreSQLTempBackup.ps1 -ServerToBackup PSQL-TARGET-SERVER

# Or via the CMD wrapper:
.\Remove-PostgreSQLTempBackup.cmd PSQL-TARGET-SERVER
```

### Alternative: run on the staging server via a Backup Exec Agent

If the **staging server** has the
[Backup Exec Agent for Windows](https://www.veritas.com/support/en_US/article.100015368)
installed, you can run the post-job command directly on that server rather than on the
BE media server.

In the Backup Exec post-job command settings, change the run location from
**"On this media server"** to **"On each server backed up"**.
Backup Exec then delivers the command to each backed-up server's agent and executes
it locally with a local path on that server.

1. Deploy the cleanup scripts to a local directory on the **staging server**,
   e.g. `C:\Scripts\backup-exec-postgresql-backup\`.
2. Set the post-job command to:
   ```
   C:\Scripts\backup-exec-postgresql-backup\Remove-PostgreSQLTempBackup.cmd SERVER-NAME
   ```
3. In the job's Pre/Post Commands dialog, select **"On each server backed up"**.

This approach is useful when:
- The staging server's service account has direct local or NAS delete access.
- You want to keep all cleanup logic self-contained on the data server.
- A BE agent is already installed there for other reasons.

---

## Notifications

Email is sent (via `Modules/NotificationManager.psm1`) on two failure conditions:

- **Stage 1 failure**: `pg_basebackup` exits non-zero, or WAL sentinel files are missing
  after all processes finish.
- **Stage 2 failure**: BE job is unreachable after 3 retries, or exceeds `MaxBEJobDurationHours`.

Each notification includes a timestamp, error description, and log file path.

Set `"Enabled": false` in the `Notification` block to suppress all emails (e.g. for testing).

---

## Troubleshooting

**`pg_basebackup: error: could not create directory … Permission denied`**
The remote session cannot write to the staging share — double-hop credential issue.
Ensure the PSSessionConfiguration is registered with a RunAs account that has
write access to the share, and set `RemoteSessionConfigName` in `config.json`.

**`pg_basebackup` exits non-zero**
- Check the log file for per-port error output.
- Verify the PostgreSQL replication user has the `REPLICATION` privilege.
- Verify `pg_hba.conf` allows replication connections from the backup runner IP.
- Verify the `pgpass.conf` is present for the RunAs account on the backup runner.

**`pg_basebackup.exe not found`**
PostgreSQL client tools are not installed on the backup runner.
Install them from https://www.postgresql.org/download/windows/ (Command Line Tools component).

**Backup Exec job not found after 3 attempts**
- Confirm the job name in BE console matches `[ServerToBackup]-Full` exactly.
- Verify BE services are running on the management server.

**Credential file not found**
Create it from `credentials.example.json` and set `CredentialFile` in `config.json`.
Or leave `CredentialFile` empty to use the current Windows identity.

**`Send-MailMessage` obsolete warning**
This is an informational PowerShell warning. The cmdlet still works. It can be
suppressed by adding `$WarningPreference = 'SilentlyContinue'` before the notification call.

---

## License

This project is licensed under the **GNU General Public License v3.0**.
See the [LICENSE](LICENSE) file for details.
