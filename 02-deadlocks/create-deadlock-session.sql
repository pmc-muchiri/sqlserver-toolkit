/*
    create-deadlock-session.sql

    Creates and starts an Extended Events session that records every deadlock
    to .xel files in the instance's default LOG folder.

    CHANGES THE SERVER: creates the session toolkit_deadlocks. Safe to run again:
    it skips anything that already exists.

    Why not just use system_health? It does capture deadlocks, but it shares
    its files with everything else it records, so on a busy server the history
    can roll over in hours. This session keeps up to 10 x 50 MB of deadlocks only.

    Needs:  ALTER ANY EVENT SESSION (CONTROL SERVER on older versions)
    Works:  SQL Server 2016 and later

    To remove it:
        ALTER EVENT SESSION toolkit_deadlocks ON SERVER STATE = STOP;
        DROP EVENT SESSION toolkit_deadlocks ON SERVER;
*/
SET NOCOUNT ON;

IF NOT EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'toolkit_deadlocks')
BEGIN
    CREATE EVENT SESSION toolkit_deadlocks ON SERVER
    ADD EVENT sqlserver.xml_deadlock_report
    ADD TARGET package0.event_file
    (
        SET filename           = N'toolkit_deadlocks',   -- no path: goes to the default LOG folder
            max_file_size      = 50,                     -- MB per file
            max_rollover_files = 10
    )
    WITH
    (
        MAX_DISPATCH_LATENCY = 5 SECONDS,
        STARTUP_STATE        = ON                        -- starts again after a restart
    );
    PRINT 'Created event session toolkit_deadlocks.';
END
ELSE
    PRINT 'Event session toolkit_deadlocks already exists.';

IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = N'toolkit_deadlocks')
BEGIN
    ALTER EVENT SESSION toolkit_deadlocks ON SERVER STATE = START;
    PRINT 'Started event session toolkit_deadlocks.';
END
ELSE
    PRINT 'Event session toolkit_deadlocks is already running.';
