/*
    deadlock-summary.sql

    Reads deadlocks from an Extended Events session's files and answers:
      1. How many, and when?          (per day and hour)
      2. On what?                      (the objects and indexes that keep deadlocking)
      3. Who and what exactly?         (one row per session in the newest deadlocks, victim marked)

    Read-only. Reads the .xel files; it doesn't touch user databases.

    Set @session_name to:
      'toolkit_deadlocks'  the dedicated session (see create-deadlock-session.sql)
      'system_health'      the built-in session, if you haven't created one yet

    Needs:  VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE on SQL Server 2022)
    Works:  SQL Server 2016 and later
*/
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;   -- sqlcmd turns this off; XML methods need it
SET ANSI_NULLS ON;

DECLARE @session_name   sysname = N'toolkit_deadlocks',
        @days_back      int     = 7,
        @detail_last_n  int     = 5;     -- result 3 shows only the newest N deadlocks

DROP TABLE IF EXISTS #deadlocks, #processes, #edges;

/* 1. Find the session's files from its running file target. */
DECLARE @current_file nvarchar(260), @pattern nvarchar(260);

SELECT @current_file = CAST(t.target_data AS xml).value('(EventFileTarget/File/@name)[1]', 'nvarchar(260)')
FROM sys.dm_xe_sessions AS s
JOIN sys.dm_xe_session_targets AS t
  ON t.event_session_address = s.address
WHERE s.name = @session_name
  AND t.target_name = N'event_file';

IF @current_file IS NULL
BEGIN
    RAISERROR('Session %s is not running or has no event_file target. Run create-deadlock-session.sql, or set @session_name = ''system_health''.', 16, 1, @session_name);
    RETURN;
END;

SET @pattern = LEFT(@current_file, LEN(@current_file) - CHARINDEX('\', REVERSE(@current_file)) + 1)
             + @session_name + N'*.xel';

/* 2. One row per deadlock. Timestamps in the files are UTC; convert to server time. */
DECLARE @utc_offset_min int = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME());

SELECT
    deadlock_id   = ROW_NUMBER() OVER (ORDER BY x.event_time_utc),
    deadlock_time = DATEADD(MINUTE, @utc_offset_min, x.event_time_utc),
    x.deadlock_xml
INTO #deadlocks
FROM sys.fn_xe_file_target_read_file(@pattern, NULL, NULL, NULL) AS f
CROSS APPLY (SELECT event_xml = CAST(f.event_data AS xml)) AS e
CROSS APPLY
(
    SELECT
        event_time_utc = e.event_xml.value('(event/@timestamp)[1]', 'datetime2(3)'),
        deadlock_xml   = e.event_xml.query('(event/data[@name="xml_report"]/value/deadlock)[1]')
) AS x
WHERE f.object_name = N'xml_deadlock_report'
  AND x.event_time_utc >= DATEADD(DAY, -@days_back, SYSUTCDATETIME());

IF NOT EXISTS (SELECT 1 FROM #deadlocks)
BEGIN
    SELECT result = CONCAT('No deadlocks in the last ', @days_back, ' days in ', @session_name, '.');
    RETURN;
END;

/* 3. Every session (process) in every deadlock. */
SELECT
    d.deadlock_id,
    d.deadlock_time,
    process_id      = p.n.value('@id', 'varchar(50)'),
    is_victim       = CASE WHEN p.n.value('@id', 'varchar(50)')
                                = d.deadlock_xml.value('(deadlock/victim-list/victimProcess/@id)[1]', 'varchar(50)')
                           THEN 1 ELSE 0 END,
    spid            = p.n.value('@spid', 'int'),
    deadlock_priority = p.n.value('@priority', 'int'),
    database_name   = DB_NAME(p.n.value('@currentdb', 'int')),
    wait_resource   = p.n.value('@waitresource', 'nvarchar(400)'),   -- e.g. KEY: 2:72057594046447616 (8194443284a0)
    isolation_level = p.n.value('@isolationlevel', 'varchar(50)'),
    wait_time_ms    = p.n.value('@waittime', 'int'),
    tran_count      = p.n.value('@trancount', 'int'),
    procedure_name  = p.n.value('(executionStack/frame/@procname)[1]', 'nvarchar(400)'),
    statement_text  = NULLIF(LTRIM(RTRIM(REPLACE(REPLACE(p.n.value('(executionStack/frame)[1]', 'nvarchar(max)'), CHAR(13), ''), CHAR(10), ''))), 'unknown'),
    input_buffer    = LTRIM(RTRIM(p.n.value('(inputbuf)[1]', 'nvarchar(max)'))),
    client_app      = p.n.value('@clientapp', 'nvarchar(256)'),
    host_name       = p.n.value('@hostname', 'nvarchar(256)'),
    login_name      = p.n.value('@loginname', 'nvarchar(256)')
INTO #processes
FROM #deadlocks AS d
CROSS APPLY d.deadlock_xml.nodes('deadlock/process-list/process') AS p(n);

/* 4. The lock edges: for each locked resource, who owns it and who is waiting for it.
      Each row is one arrow pair in the deadlock graph: owner holds, waiter wants. */
SELECT
    d.deadlock_id,
    resource_type = r.n.value('local-name(.)', 'sysname'),       -- keylock, pagelock, objectlock, ...
    object_name   = r.n.value('@objectname', 'nvarchar(400)'),
    index_name    = r.n.value('@indexname', 'nvarchar(400)'),
    owner_id      = o.n.value('@id', 'varchar(50)'),
    owner_mode    = o.n.value('@mode', 'varchar(10)'),
    waiter_id     = w.n.value('@id', 'varchar(50)'),
    waiter_mode   = w.n.value('@mode', 'varchar(10)')
INTO #edges
FROM #deadlocks AS d
CROSS APPLY d.deadlock_xml.nodes('deadlock/resource-list/*') AS r(n)
CROSS APPLY r.n.nodes('owner-list/owner') AS o(n)
CROSS APPLY r.n.nodes('waiter-list/waiter') AS w(n);

/* Result 1: how many, and when. */
SELECT
    deadlock_hour = DATEADD(HOUR, DATEDIFF(HOUR, 0, deadlock_time), 0),
    deadlocks     = COUNT(*)
FROM #deadlocks
GROUP BY DATEADD(HOUR, DATEDIFF(HOUR, 0, deadlock_time), 0)
ORDER BY deadlock_hour;

/* Result 2: on what. The objects and indexes at the centre of most deadlocks,
   and which lock modes clash there (held vs wanted). */
WITH e AS
(
    SELECT
        e.*,
        d.deadlock_time,
        clash = e.owner_mode + ' held vs ' + e.waiter_mode + ' wanted'
    FROM #edges AS e
    JOIN #deadlocks AS d
      ON d.deadlock_id = e.deadlock_id
)
SELECT
    e.object_name,
    e.index_name,
    e.resource_type,
    deadlocks     = COUNT(DISTINCT e.deadlock_id),
    first_seen    = MIN(e.deadlock_time),
    last_seen     = MAX(e.deadlock_time),
    lock_clashes  = (SELECT STRING_AGG(x.clash, ', ')
                     FROM (SELECT DISTINCT e2.clash
                           FROM e AS e2
                           WHERE e2.resource_type = e.resource_type
                             AND ISNULL(e2.object_name, '') = ISNULL(e.object_name, '')
                             AND ISNULL(e2.index_name, '')  = ISNULL(e.index_name, '')) AS x)
FROM e
GROUP BY e.object_name, e.index_name, e.resource_type
ORDER BY deadlocks DESC;

/* Result 3: detail. One row per session in the newest @detail_last_n deadlocks.
   Read each row as: this session HOLDS a lock that BLOCKS another session,
   and WANTS a lock that another session holds. Together the rows form the loop. */
SELECT
    p.deadlock_id,
    p.deadlock_time,
    victim          = CASE p.is_victim WHEN 1 THEN 'VICTIM' ELSE '' END,
    p.spid,
    p.deadlock_priority,
    holds           = held.owner_mode,
    holds_resource  = held_by_waiter.wait_resource,   -- the row this session has locked
    blocks_spid     = held_by_waiter.spid,
    wants           = wanted.waiter_mode,
    wants_resource  = p.wait_resource,                -- the row this session is waiting for
    wanted_from_spid = wanted_owner.spid,
    object_name     = COALESCE(wanted.object_name, held.object_name),
    index_name      = COALESCE(wanted.index_name, held.index_name),
    resource_type   = COALESCE(wanted.resource_type, held.resource_type),
    p.database_name,
    p.isolation_level,
    p.wait_time_ms,
    p.tran_count,
    p.procedure_name,
    p.statement_text,
    p.input_buffer,
    p.client_app,
    p.host_name,
    p.login_name,
    d.deadlock_xml       -- in SSMS: click, then save as .xdl to see the graph
FROM #processes AS p
JOIN #deadlocks AS d
  ON d.deadlock_id = p.deadlock_id
OUTER APPLY (SELECT TOP (1) e.* FROM #edges AS e
             WHERE e.deadlock_id = p.deadlock_id AND e.owner_id = p.process_id) AS held
OUTER APPLY (SELECT TOP (1) x.spid, x.wait_resource FROM #processes AS x
             WHERE x.deadlock_id = p.deadlock_id AND x.process_id = held.waiter_id) AS held_by_waiter
OUTER APPLY (SELECT TOP (1) e.* FROM #edges AS e
             WHERE e.deadlock_id = p.deadlock_id AND e.waiter_id = p.process_id) AS wanted
OUTER APPLY (SELECT TOP (1) x.spid FROM #processes AS x
             WHERE x.deadlock_id = p.deadlock_id AND x.process_id = wanted.owner_id) AS wanted_owner
WHERE p.deadlock_id > (SELECT MAX(deadlock_id) FROM #deadlocks) - @detail_last_n
ORDER BY p.deadlock_id DESC, p.is_victim DESC, p.spid;
