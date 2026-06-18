/*
  Materialized CLM import-history/entity summary for fast CLM UI reads.

  Deploy to the COPAP database (same as dbo.sp_CLM_ImportHistory_EntitySummary).
  Refresh with dbo.sp_CLM_ImportHistory_RefreshSnapshot.
*/
USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CL_ImportHistory_Snapshot', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CL_ImportHistory_Snapshot (
        EntityCode              NVARCHAR(100)   NOT NULL,
        EntityDisplay           NVARCHAR(300)   NOT NULL,
        ProgramCOID             NCHAR(2)        NULL,
        OldestLatestExtractDate DATE            NULL,
        CietradeTotal           DECIMAL(19, 4)  NOT NULL,
        ExtractTotal            DECIMAL(19, 4)  NOT NULL,
        DifferenceTotal         DECIMAL(19, 4)  NOT NULL,
        DetailsJson             NVARCHAR(MAX)   NOT NULL,
        SortOrder               INT             NOT NULL,
        CONSTRAINT PK_CL_ImportHistory_Snapshot PRIMARY KEY CLUSTERED (EntityCode)
    );

    CREATE NONCLUSTERED INDEX IX_CL_ImportHistory_Snapshot_Sort
        ON dbo.CL_ImportHistory_Snapshot (SortOrder, EntityCode);
END
GO

IF OBJECT_ID(N'dbo.CL_ImportHistory_Snapshot_History', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CL_ImportHistory_Snapshot_History (
        HistoryId          BIGINT IDENTITY(1, 1) NOT NULL,
        StartedAtUtc       DATETIME2(7)          NOT NULL,
        CompletedAtUtc     DATETIME2(7)          NULL,
        Success            BIT                   NOT NULL CONSTRAINT DF_CL_ImpHistSnapHist_Success DEFAULT (0),
        SnapshotRowCount   INT                   NULL,
        DurationMs         BIGINT                NULL,
        ErrorMessage       NVARCHAR(2000)        NULL,
        RequestedBy        NVARCHAR(128)         NULL,
        ExcludePending     BIT                   NOT NULL CONSTRAINT DF_CL_ImpHistSnapHist_ExPend DEFAULT (1),
        CONSTRAINT PK_CL_ImportHistory_Snapshot_History PRIMARY KEY CLUSTERED (HistoryId)
    );

    CREATE NONCLUSTERED INDEX IX_CL_ImpHistSnapHist_Completed
        ON dbo.CL_ImportHistory_Snapshot_History (CompletedAtUtc DESC);
END
GO
