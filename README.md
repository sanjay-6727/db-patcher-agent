# SQLGuard
Standalone Windows SQL Server servicing prototype. No dependency on the previous project.

## Workflow
Discovery → preflight → baseline → stage and verify → backup and verify → install → validate → report. Errors before setup abort; errors after setup/failover require recovery. The local file lock prevents simultaneous runs from this installation only. JSONL is the event journal; report.json is the latest state, not a resumable transaction. Dry run writes audit/baseline files but does not modify SQL or download patches.

## Prerequisites
Windows PowerShell 5.1, SqlServer module v22+, Windows administrator and SQL sysadmin under integrated authentication, trusted SQL TLS certificate, SQL Server on Windows, adequate local backup and staging volumes. Remote nodes require authenticated WinRM and administrative access; no credential delegation is configured. Use a dedicated controlled maintenance host. Restrict write access to source, config, staging and logs. Disable conflicting scheduled jobs externally and quiesce application writes where required. Confirm independent off-host backups and test restores before live use. VERIFYONLY is not a test restore. Confirm patch applicability and approved hash independently. SQL setup can service shared components; inventory other instances first.

## Run
```powershell
Install-Module SqlServer -Scope CurrentUser
Set-ExecutionPolicy -Scope Process RemoteSigned
Unblock-File .\Invoke-SQLGuard.ps1
Unblock-File .\SQLGuard.psm1
Invoke-Sqlcmd -ServerInstance localhost -Query 'SELECT @@VERSION'
notepad .\config.json
.\Invoke-SQLGuard.ps1
```
Set targetBuild, hash, patchPath, endpoint and instanceName. Set windowEndUtc to an approved future UTC deadline only for live operation. The deadline gates new installs and failover; it cannot stop a running installer safely. For lab TLS only, trustServerCertificate may be true.
```powershell
$c=Get-Content .\config.json -Raw|ConvertFrom-Json
.\Invoke-SQLGuard.ps1 -Live -Approval "PATCH $($c.targetBuild)"
```
Monitor from another terminal: `python .\web\server.py`, open http://127.0.0.1:8765. Dashboard is local, read-only, and has no authentication; never expose it remotely.

## HA
Experimental two-node synchronous-commit AG path: configure topology ag, agName, agProbeDatabase and two node objects with direct instance endpoints, not listener. Both nodes must be healthy; patch secondary, verify synchronization, planned failover, patch former primary. No forced failover. Only a disposable lab should exercise this path until topology, database membership, failover mode, quorum, service health and application reconnect behavior have been independently validated. FCI is explicitly blocked; passive-node patching and cluster role movement need a separate tested runbook. No automatic failback.

## Recovery
Stop on installer failure, reboot request or validation failure. Preserve audit, baseline and SQL Setup Bootstrap logs. Determine actual installed build and replica roles. For AG keep the healthy primary serving; only perform planned failover to a synchronized replica after DBA review. For standalone, consult the specific KB uninstall support and use Windows Installed Updates / supported SQL Setup removal procedure under a new maintenance approval. Do not blindly uninstall or restore databases. If restoration is necessary, use tested backups, log chain and tail-log where possible, restore to an isolated instance first and reconcile transactions before cutover. System database restoration has build-specific constraints. No automatic uninstall, restore, reboot or crash resume is implemented. Do not rerun an interrupted run without reconciliation. A repeat at target build skips setup but still performs backup/staging in live mode.

## Tests
```powershell
Install-Module Pester -Scope CurrentUser -Force
Invoke-Pester .\tests
```
On disposable VM: dry run; high minimumFreeGB rejection; pending reboot rejection; invalid hash rejection; backup permissions failure; successful approved CU; repeat target build; installer failure and recovery report; AG failover in isolated lab. Verify audit and setup logs. Tests supplied are static checks only; no Windows or SQL integration execution was performed during generation. Not certified for production. No distributed locking, backup encryption policy, full service validation, FCI automation or automated rollback. AG path is experimental.
