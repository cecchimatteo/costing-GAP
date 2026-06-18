/*
  On-demand refresh of dbo.CL_ImportHistory_Snapshot + audit row.

  Depends on:
    - dbo.Insurance_Import_History
    - dbo.CL_LimitMonitoring_Snapshot (for Cietrade/insurance/difference totals)
    - sql/CLM_ImportHistory_Snapshot.sql
*/
USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.sp_CLM_ImportHistory_RefreshSnapshot', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_CLM_ImportHistory_RefreshSnapshot;
GO

CREATE PROCEDURE dbo.sp_CLM_ImportHistory_RefreshSnapshot
    @ExcludePending bit           = 1,
    @RequestedBy    nvarchar(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF OBJECT_ID(N'dbo.CL_ImportHistory_Snapshot', N'U') IS NULL
    BEGIN
        RAISERROR(N'dbo.CL_ImportHistory_Snapshot not found. Deploy sql/CLM_ImportHistory_Snapshot.sql.', 16, 1);
        RETURN;
    END;

    IF OBJECT_ID(N'dbo.CL_ImportHistory_Snapshot_History', N'U') IS NULL
    BEGIN
        RAISERROR(N'dbo.CL_ImportHistory_Snapshot_History not found. Deploy sql/CLM_ImportHistory_Snapshot.sql.', 16, 1);
        RETURN;
    END;

    IF OBJECT_ID(N'dbo.Insurance_Import_History', N'U') IS NULL
    BEGIN
        RAISERROR(N'dbo.Insurance_Import_History not found.', 16, 1);
        RETURN;
    END;

    IF OBJECT_ID(N'dbo.CL_LimitMonitoring_Snapshot', N'U') IS NULL
    BEGIN
        RAISERROR(N'dbo.CL_LimitMonitoring_Snapshot not found. Refresh/deploy the limit-monitoring snapshot first.', 16, 1);
        RETURN;
    END;

    DECLARE @hid BIGINT;

    INSERT INTO dbo.CL_ImportHistory_Snapshot_History (
        StartedAtUtc,
        RequestedBy,
        ExcludePending
    )
    VALUES (SYSUTCDATETIME(), @RequestedBy, @ExcludePending);

    SET @hid = SCOPE_IDENTITY();

    BEGIN TRY
        IF OBJECT_ID(N'tempdb..#ImportSnapshotRows', N'U') IS NOT NULL DROP TABLE #ImportSnapshotRows;

        ;WITH EntityMap AS (
            SELECT * FROM (VALUES
                (N'COPAP_INC',     N'00', N'Copap Inc.'),
                (N'COPAP_TRADING', N'01', N'Copap Trading Inc.'),
                (N'COPAP_EUROPE',  N'02', N'Copap Europe S.A.S.'),
                (N'SIGMA_TFI',     N'03', N'Sigma Trade Finance Inc.'),
                (N'COPAP_INTL',    N'04', N'Copap International Inc.')
            ) v(EntityCode, ProgramCOID, EntityDisplay)
        ),
        LatestPerInsurer AS (
            SELECT
                LTRIM(RTRIM(ISNULL(h.Copap_Entity, N''))) AS EntityCode,
                LTRIM(RTRIM(ISNULL(h.Insurer_Code, N''))) AS InsurerCode,
                h.Import_Date,
                h.Extract_Date,
                h.Status,
                h.Records_Imported,
                h.Records_Processed,
                ROW_NUMBER() OVER (
                    PARTITION BY LTRIM(RTRIM(ISNULL(h.Copap_Entity, N''))), LTRIM(RTRIM(ISNULL(h.Insurer_Code, N'')))
                    ORDER BY h.Import_Date DESC
                ) AS rn
            FROM dbo.Insurance_Import_History h
            WHERE NULLIF(LTRIM(RTRIM(ISNULL(h.Copap_Entity, N''))), N'') IS NOT NULL
        ),
        LatestOnly AS (
            SELECT
                EntityCode,
                InsurerCode,
                Import_Date,
                Extract_Date,
                Status,
                Records_Imported,
                Records_Processed
            FROM LatestPerInsurer
            WHERE rn = 1
        ),
        EntitySummary AS (
            SELECT
                lo.EntityCode,
                MIN(lo.Extract_Date) AS OldestLatestExtractDate
            FROM LatestOnly lo
            GROUP BY lo.EntityCode
        ),
        LmTotals AS (
            SELECT
                LTRIM(RTRIM(CAST(s.COID AS NVARCHAR(2)))) AS ProgramCOID,
                CAST(SUM(ISNULL(s.CietradeLimit, 0)) AS DECIMAL(19, 4)) AS CietradeTotal,
                CAST(SUM(ISNULL(s.InsuranceExtractSum, 0)) AS DECIMAL(19, 4)) AS ExtractTotal,
                CAST(SUM(ISNULL(s.TotalDifference, 0)) AS DECIMAL(19, 4)) AS DifferenceTotal
            FROM dbo.CL_LimitMonitoring_Snapshot s
            WHERE @ExcludePending = 0 OR ISNULL(s.Has_Pending_Request, 0) = 0
            GROUP BY LTRIM(RTRIM(CAST(s.COID AS NVARCHAR(2))))
        )
        SELECT
            es.EntityCode,
            ISNULL(em.EntityDisplay, es.EntityCode) AS EntityDisplay,
            em.ProgramCOID,
            es.OldestLatestExtractDate,
            CAST(ISNULL(lt.CietradeTotal, 0) AS DECIMAL(19, 4)) AS CietradeTotal,
            CAST(ISNULL(lt.ExtractTotal, 0) AS DECIMAL(19, 4)) AS ExtractTotal,
            CAST(ISNULL(lt.DifferenceTotal, 0) AS DECIMAL(19, 4)) AS DifferenceTotal,
            ISNULL((
                SELECT
                    lo.InsurerCode AS insurer_code,
                    lo.Status AS status,
                    CONVERT(varchar(19), lo.Import_Date, 120) AS import_date,
                    ISNULL(lo.Records_Imported, 0) AS records_imported,
                    ISNULL(lo.Records_Processed, 0) AS records_processed
                FROM LatestOnly lo
                WHERE lo.EntityCode = es.EntityCode
                ORDER BY lo.InsurerCode
                FOR JSON PATH
            ), N'[]') AS DetailsJson,
            ROW_NUMBER() OVER (ORDER BY es.OldestLatestExtractDate DESC, es.EntityCode) AS SortOrder
        INTO #ImportSnapshotRows
        FROM EntitySummary es
        LEFT JOIN EntityMap em ON em.EntityCode = es.EntityCode
        LEFT JOIN LmTotals lt ON lt.ProgramCOID = em.ProgramCOID;

        BEGIN TRANSACTION;
        TRUNCATE TABLE dbo.CL_ImportHistory_Snapshot;

        INSERT INTO dbo.CL_ImportHistory_Snapshot (
            EntityCode,
            EntityDisplay,
            ProgramCOID,
            OldestLatestExtractDate,
            CietradeTotal,
            ExtractTotal,
            DifferenceTotal,
            DetailsJson,
            SortOrder
        )
        SELECT
            EntityCode,
            EntityDisplay,
            ProgramCOID,
            OldestLatestExtractDate,
            CietradeTotal,
            ExtractTotal,
            DifferenceTotal,
            DetailsJson,
            SortOrder
        FROM #ImportSnapshotRows;

        COMMIT TRANSACTION;

        DECLARE @rc INT = (SELECT COUNT_BIG(*) FROM dbo.CL_ImportHistory_Snapshot);
        DECLARE @done DATETIME2(7) = SYSUTCDATETIME();

        UPDATE dbo.CL_ImportHistory_Snapshot_History
        SET CompletedAtUtc = @done,
            Success = 1,
            SnapshotRowCount = @rc,
            DurationMs = DATEDIFF_BIG(MILLISECOND, StartedAtUtc, @done)
        WHERE HistoryId = @hid;

        SELECT
            CAST(@hid AS BIGINT) AS HistoryId,
            CAST(@rc AS INT) AS SnapshotRowCount;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;

        DECLARE @doneBad DATETIME2(7) = SYSUTCDATETIME();

        UPDATE dbo.CL_ImportHistory_Snapshot_History
        SET CompletedAtUtc = @doneBad,
            Success = 0,
            ErrorMessage = LEFT(ERROR_MESSAGE(), 2000),
            DurationMs = DATEDIFF_BIG(MILLISECOND, StartedAtUtc, @doneBad)
        WHERE HistoryId = @hid;

        THROW;
    END CATCH;
END
GO
