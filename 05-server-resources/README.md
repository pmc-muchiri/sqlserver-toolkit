# Server resources: is it the server?

[`Get-ServerHealth.ps1`](Get-ServerHealth.ps1) is the first check when "the database is slow" and you don't yet know whether the problem is inside SQL Server or underneath it. In a few seconds it checks:

| Check | What it looks at | WARN / CRIT by default |
|---|---|---|
| CPU | Total CPU averaged over 3 seconds, plus the **top processes** and the Windows service each one runs | 80 % / 95 % |
| Memory | **Available** memory, not % used | under 1024 MB / 512 MB |
| Disk space | Free space on every fixed drive | under 15 % / 5 % free |
| Disk latency | Average read and write time per drive | over 20 ms / 50 ms |
| SQL services | Engine, Agent, Browser, SSIS and the rest: running, start mode, service account | Engine or Agent set to Automatic but stopped = CRIT; other SQL services = WARN |

Every threshold is a parameter, for example `-DiskFreeWarnPct 20`.

## Why "available" memory and not "% used"?

SQL Server is designed to take most of the server's memory and keep it as cache. A healthy SQL Server often shows 90 % or more in use, so alerting on % used just creates noise. What matters is what's **left** for Windows and everything else. If available memory runs low, either `max server memory` is set too high or something else on the server is competing with SQL Server.

## Built for automation as well as people

| Feature | Why |
|---|---|
| A status on every check (`OK`, `WARN`, `CRIT`) | A person can scan the table, and a machine can act on it |
| **Exit code** 0 / 1 / 2 | A scheduled task, monitoring agent or CI/CD job can alert or stop a deployment without parsing text |
| `-Json` | Send the results to a log, a dashboard or another tool |
| `-ComputerName SQL01, SQL02` | Check several servers in one run; a server that can't be reached is reported as `CRIT`, not a crash |
| Read-only | Safe on a struggling production server |

For example, as a gate before a deployment:

```powershell
.\Get-ServerHealth.ps1 -ComputerName SQL01 -Json | Out-File health.json
if ($LASTEXITCODE -eq 2) { throw 'SQL01 is not healthy, stopping the deployment' }
```

## Requirements

- Windows PowerShell 5.1 or PowerShell 7
- For remote servers: WinRM enabled on the target, and local admin rights there (or Performance Monitor Users plus WMI read access)
- English Windows: the performance counter names (`\Processor(_Total)\% Processor Time` and others) are localised on other languages

## Sample output

From a lab server running SQL Server 2019 (server name replaced, drive list shortened):

```text
Computer  Check        Item                                   Value       Status Detail
--------  -----        ----                                   -----       ------ ------
SQL-LAB01 CPU          Total                                  40.2 %      OK     average over 3 s
SQL-LAB01 Disk latency C:                                     1 ms        OK     read 1 ms, write 0.8 ms
SQL-LAB01 Disk latency D:                                     0 ms        OK     read 0 ms, write 0 ms
SQL-LAB01 Disk space   C:                                     42.4 % free OK     214.8 GB free of 506.6 GB
SQL-LAB01 Disk space   D:                                     47.2 % free OK     204 GB free of 432.6 GB
SQL-LAB01 Memory       Available                              4526 MB     OK     86.2 % of 32686 MB in use
SQL-LAB01 SQL service  MSSQL$TESTSQL                          Running     OK     start mode Auto, runs as NT Service\MSSQL$TESTSQL
SQL-LAB01 SQL service  SQLAgent$TESTSQL                       Stopped     OK     start mode Manual, runs as NT Service\SQLAgent$TESTSQL
SQL-LAB01 SQL service  SQLBrowser                             Running     OK     start mode Auto, runs as NT AUTHORITY\LOCALSERVICE
SQL-LAB01 System       Microsoft Windows Server 2022 Standard up 5d 21h   OK     4 logical CPUs, last boot 2026-11-26 12:42

Top 8 processes by CPU (average over the last second of sampling):

Computer  Process         PID   CPU %  Mem MB Service
--------  -------         ---   -----  ------ -------
SQL-LAB01 VBoxHeadless#5  1192  25.00 2599.00
SQL-LAB01 dotnet#8        10692 15.20   39.00
SQL-LAB01 VBoxHeadless#8  9088  13.80 8101.00

Overall: OK
```

**Reading it:** CPU is moderate and it isn't SQL Server using it: the top processes are lab VMs (`VBoxHeadless`). Disks are fast and have space. Memory is 86 % in use but 4.5 GB is still available, which is fine. SQL Agent is stopped, but it's set to Manual on this lab instance, so that's OK. On a production server, Agent should be Automatic and running, or backups and jobs don't run.

**Conclusion:** if users report slowness on a server like this, the server isn't the bottleneck. Look inside SQL Server next: [blocking](../01-blocking/) and [deadlocks](../02-deadlocks/).

Tested: the WARN and CRIT exit codes, and an unreachable server (reported as `Connection failed`, `CRIT`, exit code 2).
