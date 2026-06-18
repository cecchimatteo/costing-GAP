/*
  ============================================================================
  Profiling dbo.sp_LimitMonitoring_ByCopapEntity — what to run and how to read it
  ============================================================================

  Run this IN SSMS OR Azure Data Studio, connected to your COPAP database
  (the same DB where the proc lives — e.g. Risk_Management_Copap).

  What each method tells you
  ----------------------------
  | Method                    | Shows                                              |
  |---------------------------|----------------------------------------------------|
  | SET STATISTICS TIME ON    | Total CPU ms + elapsed ms for compile + exec      |
  | SET STATISTICS IO ON      | Logical reads / scans PER TABLE — I/O hotspots    |
  | Actual Execution Plan     | WHICH operators used most elapsed time (detail)    |
  | Extended Events (below)   | repeatable duration + waits without SSMS GUI       |
  | Query Store (optional)    | regressions over time if enabled on database       |

  The proc runs one dynamic batch internally: Statistics IO aggregates all
  access to each extract / Credit / CI table — that reveals the heaviest
  tables immediately. Actual plan shows whether the cost is Nested Loop /
  scans / hash aggregates on those tables. Current proc revision pre-aggregates
  insurer extract sums (LmAgg_* CTEs) and joins once — look for those seeks/scans.

  Why you may see dozens of lines "elapsed time = 0 ms":
    The outer proc calls sys.sp_executesql; SSMS emits STATISTICS TIME for
    many tiny inner steps (rounding to milliseconds). IGNORE those spikes;
    use SECTION 0 wall-clock PRINT and the final batch line, plus IO + plan.

  ============================================================================
*/

USE [Risk_Management_Copap];  -- change if your COPAP DB name differs
GO

SET NOCOUNT ON;

/* Uncomment when profiling (verbose messages panel + IO tab / messages) ---- */
SET STATISTICS TIME ON;
SET STATISTICS IO ON;
GO


/* -----------------------------------------------------------------------------
   0) OPTIONAL manual discover — section A now auto-picks @MasterDb when you
      leave the placeholder. Use this only if you want to see every candidate DB.
      Same DB names as Flask Config.DB_DATABASE (master / Customer_Master host).
----------------------------------------------------------------------------- */

/*
Paste into a NEW query tab and RUN ONCE — prints DATABASE names containing dbo.Customer_Master
(same logical DB as your app Config.DB_DATABASE):

EXEC master.dbo.sp_MSforeachdb N'
USE [?];
IF DB_ID(N''?'') NOT IN (1, 2)
   AND OBJECT_ID(N''dbo.Customer_Master'', N''U'') IS NOT NULL
    PRINT CAST(DB_NAME() AS nvarchar(300));
';

*/


/* -----------------------------------------------------------------------------
   A) Typical call — edit @CietradeDb if your ledger is not named Cietrade.
      @MasterDb: optional. Leave the placeholder (or NULL) to auto-resolve the
      database that contains dbo.Customer_Master (same as app Config.DB_DATABASE).
----------------------------------------------------------------------------- */

DECLARE @MasterDb  sysname = N'<<< EDIT_ME_Customer_Master_Database_Name >>>';
DECLARE @CopapDb    sysname = DB_NAME();   -- COPAP (current connection)
DECLARE @CietradeDb sysname = N'Cietrade';

DECLARE @ResolvedMaster sysname = NULL;

/* Explicit @MasterDb (user replaced placeholder with a real name) */
IF @MasterDb IS NOT NULL
   AND LTRIM(RTRIM(@MasterDb)) <> N''
   AND CHARINDEX(N'<<< EDIT_ME_', @MasterDb) = 0
BEGIN
    IF DB_ID(@MasterDb) IS NULL
    BEGIN
        RAISERROR(N'@MasterDb is not a valid database name on this instance: %s', 16, 1, @MasterDb);
        RETURN;
    END
    IF OBJECT_ID(QUOTENAME(@MasterDb) + N'.dbo.Customer_Master', N'U') IS NULL
    BEGIN
        RAISERROR(
            N'dbo.Customer_Master not found in database %s — set @MasterDb to the correct DB (app Config.DB_DATABASE) or use auto-resolve (placeholder / empty).',
            16, 1,
            @MasterDb
        );
        RETURN;
    END
    SET @ResolvedMaster = @MasterDb;
END

/* Auto-resolve when placeholder, blank, or not yet set */
IF @ResolvedMaster IS NULL
BEGIN
    /* Prefer the database you are connected to (often correct for quick profiling) */
    IF OBJECT_ID(QUOTENAME(DB_NAME()) + N'.dbo.Customer_Master', N'U') IS NOT NULL
        SET @ResolvedMaster = DB_NAME();

    IF @ResolvedMaster IS NULL
    BEGIN
        SELECT TOP (1)
               @ResolvedMaster = d.name
        FROM sys.databases AS d
        WHERE d.database_id > 4
          AND d.state = 0 /* ONLINE */
          AND OBJECT_ID(QUOTENAME(d.name) + N'.dbo.Customer_Master', N'U') IS NOT NULL
        ORDER BY d.name;
    END
END

IF @ResolvedMaster IS NULL
BEGIN
    RAISERROR(
        N'Could not find dbo.Customer_Master in any online user database. Set @MasterDb to your master DB name (see app Config.DB_DATABASE), or run SECTION 0 (sp_MSforeachdb) to list candidates.',
        16,
        1
    );
    RETURN;
END

SET @MasterDb = @ResolvedMaster;

DECLARE @CmCandidates int =
(
    SELECT COUNT_BIG(1)
    FROM sys.databases AS d
    WHERE d.database_id > 4
      AND d.state = 0
      AND OBJECT_ID(QUOTENAME(d.name) + N'.dbo.Customer_Master', N'U') IS NOT NULL
);

IF @CmCandidates > 1
    PRINT N'Note: ' + CAST(@CmCandidates AS nvarchar(20)) + N' database(s) contain dbo.Customer_Master — using '
          + QUOTENAME(@MasterDb) + N'. Set @MasterDb explicitly if that is wrong.';

PRINT N'Debug_LimitMonitoring_Perf using @MasterDb = ' + QUOTENAME(@MasterDb) + N'.';


DECLARE @wall0 DATETIME2(7) = SYSDATETIME();

BEGIN TRY
    EXEC dbo.sp_LimitMonitoring_ByCopapEntity
          @MasterDb           = @MasterDb,
          @CopapDb             = @CopapDb,
          @CietradeDb          = @CietradeDb,
          @IncludeTcuExtract   = 0,
          @CustomerNameLike      = NULL,
          @ProgramCoidFilter     = NULL,
          @OnlyMismatch          = 1,
          @DifferenceSign        = NULL,
          @InsurerFilter         = NULL,
          @ExcludePending       = 0,
          @OffsetRows            = 0,
          @FetchRows             = 50;
END TRY
BEGIN CATCH
    PRINT N'Wall clock at failure (ms): '
        + CAST(DATEDIFF_BIG(MILLISECOND, @wall0, SYSDATETIME()) AS nvarchar(20));
    THROW;
END CATCH

PRINT REPLICATE(N'-', 60);
PRINT N'LimitMonitoring wall-clock (ms): '
    + CAST(DATEDIFF_BIG(MILLISECOND, @wall0, SYSDATETIME()) AS nvarchar(20));
PRINT REPLICATE(N'-', 60);
GO


SET STATISTICS TIME OFF;
SET STATISTICS IO OFF;
GO


/*
  ============================================================================
  How to READ STATISTICS IO (same Messages tab)
  ----------------------------------------------------------------------------
  Lines look like:

    Table 'CreditInsurance_AIG_Extract'. Scan count 1, logical reads 12345 ...

  Tables with largest logical_reads on repeated lines are swallowing IO.
  Compare:
    dbo.Credit / dbo.CreditDepartment (via Cietrade)
    dbo.Customer_identification
    each CreditInsurance_*_Extract table

  ============================================================================
*/

/*
  ============================================================================
  B) ACTUAL EXECUTION PLAN (operator elapsed time — best for complex batches)
  ----------------------------------------------------------------------------
  SSMS / ADS:

    - Query → Include Actual Execution Plan   (CTRL+M in SSMS)
    - Execute the EXEC block above once.
    - Open the plan XML; select the MOST expensive operators by:
          * Actual Elapsed ms / Actual CPU ms (properties pane)
          * Or "Operation" cost % (estimated; use Actual when available).

  Look especially for operators feeding OUTER APPLY / Nested Loops touching
  extract tables — those usually match the bottleneck we described earlier.

  Live Query Stats (SSMS Query → Include Live Query Statistics):
    Lets you SEE which subtree is slow while the batch runs.

  ============================================================================
*/


/*
  ============================================================================
  C) OPTIONAL — Extended Events: one row per RPC completion + wait stats
  ----------------------------------------------------------------------------
  Replace session name / path / filter as needed.
  Requires ALTER ANY EVENT SESSION. Run separately (not bundled with EXEC above).

  View results:
    SELECT * FROM sys.fn_xe_file_target_read_file(N'c:\temp\LmPerf*.xel', ...)
    ORDER BY CAST(event_data AS XML).value(...)
  Or open .xel in SSMS Manage Extended Events viewer.

--------------------------------------------------------------------------------
CREATE EVENT SESSION LmPerf_LimitMonitoring ON SERVER
ADD EVENT sqlserver.rpc_completed(
    ACTION(sqlserver.database_name)
    WHERE (
        [package0].[greater_than_uint64]([duration],500000)
        AND [object_name]=N'sp_LimitMonitoring_ByCopapEntity'
        )
),
ADD EVENT sqlserver.sql_statement_completed(
    ACTION(sqlserver.database_name)
    WHERE [duration]>500000
)
ADD TARGET package0.event_file (
    SET filename=N'c:\temp\LmPerf.xel'
);
ALTER EVENT SESSION LmPerf_LimitMonitoring ON SERVER STATE = START;

-- After reproducing slow load:
-- ALTER EVENT SESSION LmPerf_LimitMonitoring ON SERVER STATE = STOP;

============================================================================
*/


/*
  ============================================================================
  D) QUERY STORE (if enabled on this database)

  SSMS (simplest): right-click COPAP DB → Reports → Performance →
  Top Resource Consuming Queries; filter timeframe; find plans whose text
  contains sp_LimitMonitoring_ByCopapEntity or the nested batch fingerprint.

  T-SQL skeleton (adapt for your SKU and filtering):

SELECT TOP (30)
    rs.last_execution_time,
    rs.count_executions,
    rs.avg_cpu_time / 1000. AS avg_cpu_ms,
    rs.avg_duration / 1000. AS avg_duration_ms,
    SUBSTRING(qt.query_sql_text, 1, 400) AS snippet
FROM sys.query_store_runtime_stats AS rs
JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
JOIN sys.query_store_query AS q ON q.query_id = p.query_id
JOIN sys.query_store_query_text AS qt ON qt.query_text_id = q.query_text_id
WHERE rs.last_execution_time > DATEADD(DAY, -1, SYSDATETIME())
  AND qt.query_sql_text LIKE N'%LimitMonitoring%'
ORDER BY rs.avg_duration DESC;

============================================================================
*/


/*
  ============================================================================
  E) One-number wall clock from T-SQL around the EXEC (additive to STATS TIME)

BEGIN
DECLARE @w0 DATETIME2(7) = SYSDATETIME();
EXEC dbo.sp_LimitMonitoring_ByCopapEntity ...;
SELECT elapsed_ms = DATEDIFF_BIG(MILLISECOND, @w0, SYSDATETIME());
END

============================================================================
*/
