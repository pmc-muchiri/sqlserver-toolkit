<p align="center">
  <img src="assets/banner.png" alt="SQL Server Toolkit: practical T-SQL and PowerShell diagnostics for slow, blocked or misbehaving SQL Server instances. By Paul Muchiri, Senior Technical and Database Engineer" width="100%">
</p>

# sqlserver-toolkit

Diagnostic scripts I use when a SQL Server is slow, blocked or misbehaving: T-SQL for what's happening inside the database, PowerShell for the server around it.

Each folder has its own script, a README explaining how it works and how to read the output, sample output, and where possible a demo that reproduces the problem on a test instance.

## Scripts

| Folder | Answers | Status |
|---|---|---|
| [01-blocking](01-blocking/) | Who is blocking everyone, and what are they doing? | Done |
| [02-deadlocks](02-deadlocks/) | Which queries deadlock, how often, and on what? (Extended Events capture plus summary) | Done |
| 03-index-stats | Which indexes are fragmented, missing or unused, and which statistics are stale? | Planned |
| 04-query-store | What are the top queries by CPU, duration and reads, and did a plan change? | Planned |
| [05-server-resources](05-server-resources/) | Is it the server? CPU by process, memory, disk space and latency, SQL services (PowerShell, with exit codes and JSON for automation) | Done |
| 06-dbatools | A routine DBA task done in one command with dbatools | Planned |

## Rules for every script

- **Read-only unless the name says otherwise.** Diagnostics must be safe to run on a struggling production server.
- **Tested** on SQL Server 2019 Developer Edition; written for SQL Server 2016 and later.
- **No real data.** Sample output comes from demos on a lab instance with dummy data.

## Requirements

- SQL Server 2016 or later, or Azure SQL Managed Instance
- `VIEW SERVER STATE` permission (`VIEW SERVER PERFORMANCE STATE` on SQL Server 2022)
- `sqlcmd`, SSMS or Azure Data Studio to run the T-SQL; PowerShell 5.1 or 7 for the demos and server checks

## Getting started

There's nothing to install: these are plain `.sql` and `.ps1` files.

**1. Get the files**

```powershell
git clone https://github.com/pmc-muchiri/sqlserver-toolkit.git
```

Or on GitHub: **Code → Download ZIP**, then unzip.

**2. Run a T-SQL script**: open it in SSMS or Azure Data Studio, connect to the server, press F5. Or from the command line:

```powershell
sqlcmd -S MYSERVER -E -i .\01-blocking\head-blocker.sql
```

**3. Run a PowerShell script**

```powershell
Get-ChildItem -Recurse -Filter *.ps1 | Unblock-File   # only needed if you downloaded the ZIP
.\05-server-resources\Get-ServerHealth.ps1 -ComputerName MYSERVER
```

If PowerShell refuses to run scripts, allow them for your user once: `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`.

**Tip:** in SSMS, save the T-SQL scripts as templates or snippets so they're one click away during an incident.

## Author

Paul Muchiri, Senior Technical and Database Engineer: SQL Server and Oracle in production banking systems, moving into database reliability and DevOps.

## Licence

[MIT](LICENSE)
