# Deadlocks: capture and summary

Two scripts:

| Script | What it does | Changes the server? |
|---|---|---|
| [`create-deadlock-session.sql`](create-deadlock-session.sql) | Creates and starts an Extended Events session, `toolkit_deadlocks`, that records every deadlock to files in the LOG folder. It starts again after a restart | **Yes**: creates one event session. Safe to run again |
| [`deadlock-summary.sql`](deadlock-summary.sql) | Reads those files and shows how many deadlocks happened and when, which objects they hit, and the full detail of each | No, read-only |

## Why a dedicated session?

SQL Server's built-in `system_health` session already records deadlocks, and `deadlock-summary.sql` can read it (set `@session_name = 'system_health'`). But `system_health` shares its files with everything else it records. On a busy server the deadlock history can roll over within hours, which is no good when someone asks "how many deadlocks did we have last week?".

`toolkit_deadlocks` records deadlocks only, in up to 10 files of 50 MB each. That holds weeks of history on most servers.

## What the summary shows

**1. How many, and when:** deadlocks per hour. A spike at the same hour every day points to a batch job or end-of-day process.

**2. On what:** the objects and indexes at the centre of the most deadlocks, and which lock modes clash there (for example `X held vs X wanted`: two writers; `X held vs S wanted`: a writer and a reader). Usually one or two tables account for most of them, and that's where to start.

**3. Detail:** one row per session in the newest deadlocks (`@detail_last_n`, default 5):

| Column | Meaning |
|---|---|
| `victim` | The session SQL Server killed (error 1205). The application got an error and its transaction was rolled back |
| `deadlock_priority` | Set with `SET DEADLOCK_PRIORITY` (LOW = -5, NORMAL = 0, HIGH = 5). The lowest priority is always the victim. With equal priorities, the session cheapest to roll back loses; if that's equal too, either side can lose |
| `holds`, `holds_resource`, `blocks_spid` | The lock this session already **held**, on which row, and which session it was blocking |
| `wants`, `wants_resource`, `wanted_from_spid` | The lock it was **waiting for**, on which row, and who held it. Follow holds, then wants, across the rows of one deadlock and you get the loop from the graph |
| `object_name`, `index_name`, `resource_type` | The table and index: `keylock` is a row in an index, `pagelock` a page, `objectlock` a whole table. Lock modes: `X` exclusive (write), `S` shared (read), `U` update |
| `isolation_level` | `serializable` holds range locks and deadlocks far more often. Some drivers and ORMs set it without you knowing |
| `procedure_name`, `statement_text`, `input_buffer` | Which code. `adhoc` means it wasn't a stored procedure |
| `deadlock_xml` | The full deadlock graph. In SSMS, click it and save it as `.xdl` to see the picture |

## Common fixes, depending on what the summary shows

- **Two code paths update the same tables in a different order:** make them use the same order. This is the classic case, and the one the demo reproduces.
- **A scan where a seek was expected:** add or fix an index so each statement locks fewer rows.
- **Long transactions:** keep transactions short; no user input or slow API calls inside them.
- **Readers deadlocking with writers:** consider Read Committed Snapshot Isolation (RCSI) after testing tempdb load.
- **And always:** the application should retry on error 1205. Some deadlocks will happen on any busy system.

## Try it

[`demo/run-demo.ps1`](demo/run-demo.ps1) creates the session if needed, then causes real deadlocks on a **test** instance. Two sessions update two rows in the opposite order, in a global temp table in tempdb. Then it runs the summary:

```powershell
.\demo\run-demo.ps1 -Server 'localhost\TESTSQL' -Count 3
```

To remove the session afterwards:

```sql
ALTER EVENT SESSION toolkit_deadlocks ON SERVER STATE = STOP;
DROP EVENT SESSION toolkit_deadlocks ON SERVER;
```

## Sample output

From the demo on SQL Server 2019 (columns trimmed, host names replaced).

Result 1, when:

```text
deadlock_hour            deadlocks
------------------------ ---------
2026-12-01 16:00:00.000  3
```

Result 2, on what:

```text
object_name                    index_name           resource_type deadlocks first_seen              last_seen               lock_modes_seen
------------------------------ -------------------- ------------- --------- ----------------------- ----------------------- ---------------
tempdb.dbo.##toolkit_deadlock  PK_toolkit_deadlock  keylock       3         2026-12-01 16:47:38.797 2026-12-01 16:47:53.799 X,X,X,X,X,X
```

Result 3, detail of one deadlock (the demo with `SET DEADLOCK_PRIORITY HIGH` on session A):

```text
deadlock_id victim spid deadlock_priority holds holds_resource                   blocks_spid wants wants_resource                   wanted_from_spid index_name
----------- ------ ---- ----------------- ----- -------------------------------- ----------- ----- -------------------------------- ---------------- -------------------
8           VICTIM 72   0                 X     KEY: 2:6485183467064066048 (61a06abd401c) 71 X     KEY: 2:6485183467064066048 (8194443284a0) 71   PK_toolkit_deadlock
8                  71   5                 X     KEY: 2:6485183467064066048 (8194443284a0) 72 X     KEY: 2:6485183467064066048 (61a06abd401c) 72   PK_toolkit_deadlock
```

The hash in brackets identifies the row. On a real table you can find it with `SELECT * FROM dbo.SomeTable WITH (NOLOCK) WHERE %%lockres%% = '(61a06abd401c)';`

Same deadlock, other columns:

```text
deadlock_id deadlock_time           victim spid object_name                   index_name          resource_type lock_mode waiting_for isolation_level    procedure_name input_buffer
----------- ----------------------- ------ ---- ----------------------------- ------------------- ------------- --------- ----------- ------------------ -------------- ---------------------------------------------
3           2026-12-01 16:47:53.799 VICTIM 72   tempdb.dbo.##toolkit_deadlock PK_toolkit_deadlock keylock       X         X           read committed (2) adhoc          BEGIN TRAN; UPDATE ... WHERE id = 1; ... id = 2
3           2026-12-01 16:47:53.799        73   tempdb.dbo.##toolkit_deadlock PK_toolkit_deadlock keylock       X         X           read committed (2) adhoc          BEGIN TRAN; UPDATE ... WHERE id = 2; ... id = 1
```

**Reading it:** both sessions held an exclusive key lock on one row of the same index and wanted the other's row. Session 72 updates row 1 then row 2; session 73 updates row 2 then row 1. That's the opposite-order pattern: changing either one to the same order as the other ends these deadlocks.
