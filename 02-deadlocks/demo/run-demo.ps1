<#
    run-demo.ps1

    Causes real deadlocks on a TEST instance, then runs deadlock-summary.sql.

        session A  locks row 1, waits, then wants row 2
        session B  locks row 2, waits, then wants row 1    -> deadlock, one is the victim

    Makes sure the toolkit_deadlocks session exists first (create-deadlock-session.sql).
    Uses a global temp table in tempdb only. Nothing is written to user databases.
    Never run this on production.

    Usage:  .\run-demo.ps1 -Server 'localhost\TESTSQL' -Count 3
#>
param(
    [Parameter(Mandatory)] [string] $Server,
    [int] $Count = 3
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$tmp  = Join-Path ([IO.Path]::GetTempPath()) "sqlserver-toolkit-deadlock-demo"
New-Item -ItemType Directory -Force $tmp | Out-Null

sqlcmd -S $Server -E -b -i (Join-Path $here '..\create-deadlock-session.sql')

@"
IF OBJECT_ID('tempdb..##toolkit_deadlock') IS NOT NULL DROP TABLE ##toolkit_deadlock;
CREATE TABLE ##toolkit_deadlock (id int CONSTRAINT PK_toolkit_deadlock PRIMARY KEY, amount int NOT NULL);
INSERT ##toolkit_deadlock VALUES (1, 100), (2, 200);
BEGIN TRAN;
UPDATE ##toolkit_deadlock SET amount = amount + 1 WHERE id = 1;
WAITFOR DELAY '00:00:04';
UPDATE ##toolkit_deadlock SET amount = amount + 1 WHERE id = 2;
ROLLBACK;
"@ | Set-Content "$tmp\session-a.sql"

@"
BEGIN TRAN;
UPDATE ##toolkit_deadlock SET amount = amount - 1 WHERE id = 2;
WAITFOR DELAY '00:00:04';
UPDATE ##toolkit_deadlock SET amount = amount - 1 WHERE id = 1;
ROLLBACK;
"@ | Set-Content "$tmp\session-b.sql"

for ($i = 1; $i -le $Count; $i++) {
    Write-Host "Deadlock $i of $Count ..."
    $a = Start-Process sqlcmd -ArgumentList @('-S', $Server, '-E', '-i', "$tmp\session-a.sql", '-o', "$tmp\a-$i.log") -PassThru -WindowStyle Hidden
    Start-Sleep -Seconds 1
    $b = Start-Process sqlcmd -ArgumentList @('-S', $Server, '-E', '-i', "$tmp\session-b.sql", '-o', "$tmp\b-$i.log") -PassThru -WindowStyle Hidden
    $a, $b | Wait-Process -Timeout 60
    $victim = Select-String -Path "$tmp\a-$i.log", "$tmp\b-$i.log" -Pattern 'Msg 1205' -List
    if ($victim) { Write-Host "  victim: $(Split-Path $victim.Path -Leaf)" } else { Write-Warning "  no deadlock this round" }
}

Write-Host "Waiting for the event session to flush (5 seconds) ..."
Start-Sleep -Seconds 6

sqlcmd -S $Server -E -i (Join-Path $here '..\deadlock-summary.sql') -W -s '|'

Remove-Item $tmp -Recurse -Force
Write-Host "Done."
