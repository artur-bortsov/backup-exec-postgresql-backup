@echo off
:: Removes the PostgreSQL staging backup directory for the given server.
:: Called by Backup Exec as a post-job command after successful archival.
::
:: Usage: Remove-PostgreSQLTempBackup.cmd SERVER-NAME [CONFIG-PATH]
::   SERVER-NAME   Hostname of the PostgreSQL server whose staging data to remove.
::   CONFIG-PATH   (Optional) Path to config.json. Defaults to config.json next to this script.
if "%~1" == "" exit /b 1
set "CONFIG_PATH=%~dp0config.json"
if not "%~2" == "" set "CONFIG_PATH=%~2"
powershell.exe -NonInteractive -ExecutionPolicy Bypass ^
    -File "%~dp0Remove-PostgreSQLTempBackup.ps1" ^
    -ServerToBackup "%~1" ^
    -ConfigPath "%CONFIG_PATH%"
exit /b %ERRORLEVEL%
