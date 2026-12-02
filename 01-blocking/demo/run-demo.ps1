<#
    run-demo.ps1

    Builds a three-level blocking chain on a TEST instance, runs head-blocker.sql
    while it is blocked, then lets every session finish and roll back.

        session A  holds a lock on row 1 and goes idle with the transaction open
        session B  locks row 2, then waits for row 1        (blocked by A)
        session C  waits for row 2                          (blocked by B)

    Uses a global temp table in tempdb only. Nothing is written to user databases.
    Never run this on production.

    Usage:  .\run-demo.ps1 -Server 'localhost\TESTSQL'
#>
param(
    [Parameter(Mandatory)] [string] $Server,
    [int] $HoldSeconds = 30
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$tmp  = Join-Path ([IO.Path]::GetTempPath()) "sqlserver-toolkit-demo"
New-Item -ItemType Directory -Force $tmp | Out-Null

# Session A: create the table, lock row 1, then sit idle (sleeping) with the transaction open.
@"
IF OBJECT_ID('tempdb..##toolkit_demo') IS NOT NULL DROP TABLE ##toolkit_demo;
CREATE TABLE ##toolkit_demo (id int PRIMARY KEY, amount int NOT NULL);
INSERT ##toolkit_demo VALUES (1, 100), (2, 200);
BEGIN TRAN;
UPDATE ##toolkit_demo SET amount = amount + 1 WHERE id = 1;
GO
!! ping -n $($HoldSeconds + 1) 127.0.0.1 > nul
ROLLBACK;
GO
"@ | Set-Content "$tmp\session-a.sql"

# Session B: lock row 2, then try to read row 1 (blocked by A).
@"
SET LOCK_TIMEOUT $($HoldSeconds * 1000 + 15000);
BEGIN TRAN;
UPDATE ##toolkit_demo SET amount = amount + 1 WHERE id = 2;
SELECT amount FROM ##toolkit_demo WHERE id = 1;
ROLLBACK;
"@ | Set-Content "$tmp\session-b.sql"

# Session C: try to update row 2 (blocked by B).
@"
SET LOCK_TIMEOUT $($HoldSeconds * 1000 + 15000);
UPDATE ##toolkit_demo SET amount = amount + 1 WHERE id = 2;
"@ | Set-Content "$tmp\session-c.sql"

$common = @('-S', $Server, '-E', '-b')
$a = Start-Process sqlcmd -ArgumentList ($common + @('-i', "$tmp\session-a.sql", '-o', "$tmp\session-a.log")) -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 3
$b = Start-Process sqlcmd -ArgumentList ($common + @('-i', "$tmp\session-b.sql", '-o', "$tmp\session-b.log")) -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 2
$c = Start-Process sqlcmd -ArgumentList ($common + @('-i', "$tmp\session-c.sql", '-o', "$tmp\session-c.log")) -PassThru -WindowStyle Hidden
Start-Sleep -Seconds 5

Write-Host "Blocking chain is live. Running head-blocker.sql ..."
sqlcmd -S $Server -E -i (Join-Path $here '..\head-blocker.sql') -W -s '|'

Write-Host "Waiting for the demo sessions to finish and roll back ..."
$a, $b, $c | Wait-Process -Timeout ($HoldSeconds + 30)
Remove-Item $tmp -Recurse -Force
Write-Host "Done."
