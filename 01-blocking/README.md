# Blocking: head blocker and blocking chain

[`head-blocker.sql`](head-blocker.sql) answers the first question in any "the system is slow" call: **who is blocking everyone, and what are they doing?**

It shows every blocking chain as a tree, worst chain first:

- **level 0** is the head blocker: the session at the top of the chain that isn't waiting on anyone.
- Each level below it is a session waiting on the one above.

## Why not `sp_who2`?

`sp_who2` shows who is blocked *by* whom, one row at a time. In a real incident you might have 200 blocked sessions, and you have to follow the `BlkBy` column by hand to find the top.

The usual culprit is also invisible to most quick checks: a session that is **sleeping with an open transaction**. An application opened a transaction, took a lock and never committed (an error path, a missing `COMMIT`, a user who left a screen open). It isn't running anything, so it doesn't appear in `sys.dm_exec_requests`.

This script starts from `sys.dm_exec_sessions`, so sleeping head blockers show up, along with how long they've been idle and the last batch they ran.

## What it shows

| Column | Meaning |
|---|---|
| `head_blocker`, `sessions_blocked` | The chain this row belongs to, and how many sessions are stuck behind it |
| `level`, `session_tree`, `chain_path` | Position in the chain: `58 > 69 > 70` means 70 waits on 69, which waits on 58 |
| `session_status`, `request_status` | `sleeping` with no request plus `open_transaction_count > 0` is the classic head blocker |
| `wait_type`, `wait_seconds`, `wait_resource` | What a blocked session is waiting for: `LCK_M_S` is a shared (read) lock, `LCK_M_X` an exclusive (write) lock |
| `idle_seconds` | For sleeping sessions: time since their last request finished |
| `login_name`, `host_name`, `program_name` | Who to call |
| `current_statement`, `input_buffer` | What it's running now, or the last batch it sent |

## How it works

1. Copies the session, request and connection DMVs into a temp table **once**, so the whole tree comes from the same moment.
2. A recursive CTE starts at sessions that block others but aren't blocked themselves, and walks down the chain.
3. Adds the statement text and the input buffer.

It only reads data: safe on a busy production server. It needs `VIEW SERVER STATE` (`VIEW SERVER PERFORMANCE STATE` on SQL Server 2022), and runs on SQL Server 2016 and later.

## Try it

[`demo/run-demo.ps1`](demo/run-demo.ps1) builds a three-level chain on a **test** instance (global temp table in tempdb only), runs the script, then rolls everything back:

```powershell
.\demo\run-demo.ps1 -Server 'localhost\TESTSQL'
```

## Sample output

From the demo on SQL Server 2019 (columns trimmed, host names replaced):

```text
head_blocker sessions_blocked level session_tree blocked_by chain_path   session_status request_status command wait_type wait_seconds open_transaction_count idle_seconds current_statement
------------ ---------------- ----- ------------ ---------- ------------ -------------- -------------- ------- --------- ------------ ---------------------- ------------ ----------------------------------------------------
58           2                0     58           NULL       58           sleeping       NULL           NULL    NULL      NULL         1                      10           ...BEGIN TRAN; UPDATE ##toolkit_demo SET amount = ...
58           2                1         69       58         58 > 69      running        suspended      SELECT  LCK_M_S   7.1          1                      NULL         SELECT [amount] FROM [##toolkit_demo] WHERE [id]=@1
58           2                2             70   69         58 > 69 > 70 running        suspended      UPDATE  LCK_M_X   5.0          2                      NULL         UPDATE [##toolkit_demo] set [amount] = [amount]+@1 ...
```

**Reading it:** session 58 is sleeping, idle for 10 seconds, with one open transaction. It isn't doing anything, but it holds a lock on row 1. Session 69 wants to read row 1 (`LCK_M_S`). Session 70 wants row 2, which 69 has locked (`LCK_M_X`).

**What to do next:** find out from `host_name` and `program_name` who owns 58 and get the transaction committed or rolled back properly. `KILL 58` is the last resort, because it rolls back all of its work. Then fix the code path that left the transaction open.
