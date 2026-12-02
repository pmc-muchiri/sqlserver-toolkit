/*
    head-blocker.sql

    Shows every blocking chain on the instance as a tree: the head blocker
    first (level 0), then each session it blocks, then the sessions those block.

    - Read-only. Safe to run on a busy production server.
    - Takes one snapshot of the DMVs, so the whole tree is from the same moment.
    - Finds head blockers that are sleeping with an open transaction (the most
      common real cause), not only the ones running a query.

    Needs:  VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE on SQL Server 2022)
    Works:  SQL Server 2016 and later, Azure SQL Managed Instance
*/
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;   -- sqlcmd turns this off; XML methods need it
SET ANSI_NULLS ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

DROP TABLE IF EXISTS #sessions, #chain;

/* 1. One snapshot of every session and its current request (if any). */
SELECT
    s.session_id,
    blocking_session_id =
        CASE
            WHEN r.blocking_session_id > 0
             AND r.blocking_session_id <> s.session_id   -- parallel waits on itself
            THEN r.blocking_session_id
            ELSE 0
        END,
    session_status         = s.status,
    request_status         = r.status,
    r.command,
    r.wait_type,
    wait_time_ms           = r.wait_time,
    r.wait_resource,
    s.open_transaction_count,
    database_name          = DB_NAME(COALESCE(r.database_id, s.database_id)),
    s.login_name,
    s.host_name,
    s.program_name,
    s.last_request_end_time,
    sql_handle             = COALESCE(r.sql_handle, c.most_recent_sql_handle),
    r.statement_start_offset,
    r.statement_end_offset
INTO #sessions
FROM sys.dm_exec_sessions AS s
LEFT JOIN sys.dm_exec_requests AS r
       ON r.session_id = s.session_id
LEFT JOIN sys.dm_exec_connections AS c
       ON c.session_id = s.session_id
      AND c.parent_connection_id IS NULL;

/* 2. Walk each chain down from its head blocker. */
WITH chain AS
(
    SELECT
        h.session_id,
        h.blocking_session_id,
        level        = 0,
        head_blocker = h.session_id,
        chain_path   = CAST(h.session_id AS varchar(4000)),
        sort_path    = CAST(RIGHT('00000' + CAST(h.session_id AS varchar(5)), 5) AS varchar(4000))
    FROM #sessions AS h
    WHERE h.blocking_session_id = 0
      AND EXISTS (SELECT 1 FROM #sessions AS b WHERE b.blocking_session_id = h.session_id)

    UNION ALL

    SELECT
        b.session_id,
        b.blocking_session_id,
        c.level + 1,
        c.head_blocker,
        CAST(c.chain_path + ' > ' + CAST(b.session_id AS varchar(5)) AS varchar(4000)),
        CAST(c.sort_path + '.' + RIGHT('00000' + CAST(b.session_id AS varchar(5)), 5) AS varchar(4000))
    FROM #sessions AS b
    JOIN chain AS c
      ON b.blocking_session_id = c.session_id
)
SELECT *
INTO #chain
FROM chain
OPTION (MAXRECURSION 100);

IF NOT EXISTS (SELECT 1 FROM #chain)
BEGIN
    SELECT result = 'No blocking right now.';
    RETURN;
END;

/* 3. The tree, worst chain first. */
SELECT
    c.head_blocker,
    sessions_blocked    = COUNT(*) OVER (PARTITION BY c.head_blocker) - 1,
    c.level,
    session_tree        = REPLICATE('    ', c.level) + CAST(c.session_id AS varchar(5)),
    blocked_by          = NULLIF(c.blocking_session_id, 0),
    c.chain_path,
    s.session_status,
    s.request_status,
    s.command,
    s.wait_type,
    wait_seconds        = CAST(s.wait_time_ms / 1000.0 AS decimal(12, 1)),
    s.wait_resource,
    s.open_transaction_count,
    idle_seconds        = CASE WHEN s.request_status IS NULL
                               THEN DATEDIFF(SECOND, s.last_request_end_time, SYSDATETIME()) END,
    s.database_name,
    s.login_name,
    s.host_name,
    s.program_name,
    current_statement   =
        CASE
            WHEN s.statement_start_offset IS NULL THEN t.text      -- sleeping: last batch it ran
            ELSE SUBSTRING(t.text,
                           s.statement_start_offset / 2 + 1,
                           (CASE WHEN s.statement_end_offset = -1
                                 THEN DATALENGTH(t.text)
                                 ELSE s.statement_end_offset END
                            - s.statement_start_offset) / 2 + 1)
        END,
    input_buffer        = ib.event_info
FROM #chain AS c
JOIN #sessions AS s
  ON s.session_id = c.session_id
OUTER APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
OUTER APPLY sys.dm_exec_input_buffer(c.session_id, NULL) AS ib
ORDER BY
    sessions_blocked DESC,
    c.head_blocker,
    c.sort_path;
