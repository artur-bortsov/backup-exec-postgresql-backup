# Changelog

All notable changes to this project will be documented in this file.

---

## [1.0.0] – 2026-04-12

Initial public release.

### Features
- Two-stage PostgreSQL backup pipeline: `pg_basebackup` to a staging share
  followed by Veritas Backup Exec archival to long-term storage.
- Auto-detection of the highest installed `pg_basebackup` version on the
  backup runner server.
- Three credential modes: JSON plain-text, DPAPI-encrypted, or current
  Windows identity.
- Optional PostgreSQL authentication (`-U` flag) or trust mode.
- `Remove-PostgreSQLTempBackup.ps1` / `.cmd` for staged backup cleanup.
- JSON-based configuration (`config.json`) — no changes to script logic
  needed for different environments.
- Timestamped logging to console and optional log file.
