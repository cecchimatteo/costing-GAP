/*
  Materialized limit-monitoring rows for fast CLM UI reads.

  Deploy to the COPAP database (same as dbo.sp_LimitMonitoring_ByCopapEntity).

  Refresh: EXEC dbo.sp_LimitMonitoring_RefreshSnapshot (see sql/sp_LimitMonitoring_RefreshSnapshot.sql)
           or dbo.sp_LimitMonitoring_ByCopapEntity with @SnapshotPersist = 1.

  Snapshot stores the same row shape as the live proc with filters relaxed:
  all programs (COID 00–04), include matches, no name/insurer/difference/pending filters,
  so the app applies those filters when reading this table.
*/
USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CL_LimitMonitoring_Snapshot', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CL_LimitMonitoring_Snapshot (
        CustomerID              INT             NOT NULL,
        CustomerName            NVARCHAR(512)   NOT NULL,
        COID                      NCHAR(2)        NOT NULL,
        ProgramLabel              NVARCHAR(200)   NULL,
        CietradeLimit             DECIMAL(19, 4)  NOT NULL,
        InsuranceExtractSum       DECIMAL(19, 4)  NOT NULL,
        TotalDifference           DECIMAL(19, 4)  NOT NULL,
        Has_Pending_Request       BIT             NOT NULL,
        Has_Cietrade_Limit        BIT             NOT NULL,
        Has_Insurance_Extract     BIT             NOT NULL,
        CONSTRAINT PK_CL_LimitMonitoring_Snapshot PRIMARY KEY CLUSTERED (CustomerID, COID)
    );

    CREATE NONCLUSTERED INDEX IX_CL_LmSnap_CustomerName
        ON dbo.CL_LimitMonitoring_Snapshot (CustomerName);
END
GO

IF OBJECT_ID(N'dbo.CL_LimitMonitoring_Snapshot_History', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CL_LimitMonitoring_Snapshot_History (
        HistoryId          BIGINT IDENTITY(1, 1) NOT NULL,
        StartedAtUtc       DATETIME2(7)          NOT NULL,
        CompletedAtUtc     DATETIME2(7)          NULL,
        Success            BIT                   NOT NULL CONSTRAINT DF_CL_LmSnapHist_Success DEFAULT (0),
        SnapshotRowCount   INT                   NULL,
        DurationMs         BIGINT                NULL,
        ErrorMessage       NVARCHAR(2000)        NULL,
        RequestedBy        NVARCHAR(128)         NULL,
        IncludeTcuExtract  BIT                   NOT NULL CONSTRAINT DF_CL_LmSnapHist_IncTcu DEFAULT (0),
        CONSTRAINT PK_CL_LimitMonitoring_Snapshot_History PRIMARY KEY CLUSTERED (HistoryId)
    );

    CREATE NONCLUSTERED INDEX IX_CL_LmSnapHist_Completed
        ON dbo.CL_LimitMonitoring_Snapshot_History (CompletedAtUtc DESC);
END
GO
