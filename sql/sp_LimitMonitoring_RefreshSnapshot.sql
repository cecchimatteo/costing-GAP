/*
  On-demand refresh of dbo.CL_LimitMonitoring_Snapshot + audit row in Snapshot_History.

  Deploy after:
    - sql/CL_LimitMonitoring_Snapshot.sql
    - sql/sp_LimitMonitoring_ByCopapEntity.sql (must include @SnapshotPersist)

  Example:
    EXEC dbo.sp_LimitMonitoring_RefreshSnapshot
        @MasterDb = N'CustomerMaster',
        @CopapDb = N'Risk_Management_Copap',
        @CietradeDb = N'Cietrade',
        @IncludeTcuExtract = 0,
        @RequestedBy = N'jdoe';
*/
USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.sp_LimitMonitoring_RefreshSnapshot', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_LimitMonitoring_RefreshSnapshot;
GO

CREATE PROCEDURE dbo.sp_LimitMonitoring_RefreshSnapshot
    @MasterDb          sysname,
    @CopapDb           sysname,
    @CietradeDb        sysname,
    @IncludeTcuExtract bit           = 0,
    @RequestedBy       nvarchar(128) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    IF OBJECT_ID(N'dbo.CL_LimitMonitoring_Snapshot', N'U') IS NULL
    BEGIN
        RAISERROR(N'dbo.CL_LimitMonitoring_Snapshot not found. Deploy sql/CL_LimitMonitoring_Snapshot.sql.', 16, 1);
        RETURN;
    END;

    IF OBJECT_ID(N'dbo.CL_LimitMonitoring_Snapshot_History', N'U') IS NULL
    BEGIN
        RAISERROR(N'dbo.CL_LimitMonitoring_Snapshot_History not found. Deploy sql/CL_LimitMonitoring_Snapshot.sql.', 16, 1);
        RETURN;
    END;

    DECLARE @hid BIGINT;

    INSERT INTO dbo.CL_LimitMonitoring_Snapshot_History (
        StartedAtUtc,
        RequestedBy,
        IncludeTcuExtract
    )
    VALUES (SYSUTCDATETIME(), @RequestedBy, @IncludeTcuExtract);

    SET @hid = SCOPE_IDENTITY();

    BEGIN TRY
        EXEC dbo.sp_LimitMonitoring_ByCopapEntity
            @MasterDb = @MasterDb,
            @CopapDb = @CopapDb,
            @CietradeDb = @CietradeDb,
            @IncludeTcuExtract = @IncludeTcuExtract,
            @CustomerNameLike = NULL,
            @ProgramCoidFilter = NULL,
            @OnlyMismatch = 0,
            @DifferenceSign = NULL,
            @InsurerFilter = NULL,
            @ExcludePending = 0,
            @OffsetRows = 0,
            @FetchRows = 1,
            @SnapshotPersist = 1;

        DECLARE @rc INT =
            (SELECT COUNT_BIG(*) FROM dbo.CL_LimitMonitoring_Snapshot);

        DECLARE @done DATETIME2(7) = SYSUTCDATETIME();

        UPDATE dbo.CL_LimitMonitoring_Snapshot_History
        SET CompletedAtUtc = @done,
            Success = 1,
            SnapshotRowCount = @rc,
            DurationMs = DATEDIFF_BIG(MILLISECOND, StartedAtUtc, @done)
        WHERE HistoryId = @hid;

        SELECT
            CAST(@hid AS BIGINT) AS HistoryId,
            CAST(@rc AS INT)     AS SnapshotRowCount;
    END TRY
    BEGIN CATCH
        DECLARE @doneBad DATETIME2(7) = SYSUTCDATETIME();

        UPDATE dbo.CL_LimitMonitoring_Snapshot_History
        SET CompletedAtUtc = @doneBad,
            Success = 0,
            ErrorMessage = LEFT(ERROR_MESSAGE(), 2000),
            DurationMs = DATEDIFF_BIG(MILLISECOND, StartedAtUtc, @doneBad)
        WHERE HistoryId = @hid;

        THROW;
    END CATCH;
END
GO
