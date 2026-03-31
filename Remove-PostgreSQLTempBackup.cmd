@echo off
:: Removes the PostgreSQL staging backup directory for the given server.
:: Called by Backup Exec as a post-job command after successful archival.
:: Usage: Remove-PostgreSQLTempBackup.cmd SERVER-NAME [CONFIG-PATH]
if "%~1" == "" exit /b 1
powershell.exe -NonInteractive -ExecutionPolicy Bypass ^
    -File "%~dp0Remove-PostgreSQLTempBackup.ps1" ^
    -ServerToBackup "%~1" ^
    -ConfigPath "%~dp0config.json"
exit /b %ERRORLEVEL%
