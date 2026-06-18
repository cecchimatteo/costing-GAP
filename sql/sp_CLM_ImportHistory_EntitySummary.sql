/*
  CLM import history summary at entity grain with expandable latest-per-insurer details.
  Deploy to COPAP database (INSURANCE_REQUESTS_DATABASE).
*/
USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.sp_CLM_ImportHistory_EntitySummary', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_CLM_ImportHistory_EntitySummary;
GO

CREATE PROCEDURE dbo.sp_CLM_ImportHistory_EntitySummary
    @MasterDb         sysname,
    @CopapDb          sysname,
    @CietradeDb       sysname,
    @OffsetRows       int = 0,
    @FetchRows        int = 10,
    @ExcludePending   bit = 1
AS
BEGIN
    SET NOCOUNT ON;

    IF OBJECT_ID(N'dbo.Insurance_Import_History', N'U') IS NULL
    BEGIN
        SELECT CAST(0 AS int) AS TotalRows, CAST(0 AS decimal(19,4)) AS KpiTotalDifference, CAST(0 AS int) AS KpiErrorCount;
        SELECT
            CAST(N'' AS nvarchar(200)) AS EntityCode,
            CAST(N'' AS nvarchar(300)) AS EntityDisplay,
            CAST(NULL AS date) AS OldestLatestExtractDate,
            CAST(0 AS decimal(19,4)) AS CietradeTotal,
            CAST(0 AS decimal(19,4)) AS ExtractTotal,
            CAST(0 AS decimal(19,4)) AS DifferenceTotal,
            CAST(N'[]' AS nvarchar(max)) AS DetailsJson
        WHERE 1 = 0;
        RETURN;
    END;

    IF OBJECT_ID(N'tempdb..#LatestOnly', N'U') IS NOT NULL DROP TABLE #LatestOnly;
    IF OBJECT_ID(N'tempdb..#Ranked', N'U') IS NOT NULL DROP TABLE #Ranked;

    ;WITH LatestPerInsurer AS (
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
    )
    SELECT
        l.EntityCode,
        l.InsurerCode,
        l.Import_Date,
        l.Extract_Date,
        l.Status,
        l.Records_Imported,
        l.Records_Processed
    INTO #LatestOnly
    FROM LatestPerInsurer l
    WHERE l.rn = 1;

    ;WITH EntitySummary AS (
        SELECT
            lo.EntityCode,
            MIN(lo.Extract_Date) AS OldestLatestExtractDate
        FROM #LatestOnly lo
        GROUP BY lo.EntityCode
    )
    SELECT
        es.EntityCode,
        es.OldestLatestExtractDate,
        ROW_NUMBER() OVER (ORDER BY es.OldestLatestExtractDate DESC, es.EntityCode) AS RowNum
    INTO #Ranked
    FROM EntitySummary es;

    SELECT
        CAST(COUNT_BIG(1) AS int) AS TotalRows,
        CAST(0 AS decimal(19,4)) AS KpiTotalDifference,
        CAST(0 AS int) AS KpiErrorCount
    FROM #Ranked;

    SELECT
        r.EntityCode,
        CAST(r.EntityCode AS nvarchar(300)) AS EntityDisplay,
        r.OldestLatestExtractDate,
        CAST(0 AS decimal(19,4)) AS CietradeTotal,
        CAST(0 AS decimal(19,4)) AS ExtractTotal,
        CAST(0 AS decimal(19,4)) AS DifferenceTotal,
        ISNULL((
            SELECT
                lo.InsurerCode AS insurer_code,
                lo.Status AS status,
                CONVERT(varchar(19), lo.Import_Date, 120) AS import_date,
                ISNULL(lo.Records_Imported, 0) AS records_imported,
                ISNULL(lo.Records_Processed, 0) AS records_processed
            FROM #LatestOnly lo
            WHERE lo.EntityCode = r.EntityCode
            ORDER BY lo.InsurerCode
            FOR JSON PATH
        ), N'[]') AS DetailsJson
    FROM #Ranked r
    WHERE r.RowNum > @OffsetRows
      AND r.RowNum <= (@OffsetRows + @FetchRows)
    ORDER BY r.RowNum;

    IF OBJECT_ID(N'tempdb..#Ranked', N'U') IS NOT NULL DROP TABLE #Ranked;
    IF OBJECT_ID(N'tempdb..#LatestOnly', N'U') IS NOT NULL DROP TABLE #LatestOnly;
END
GO
