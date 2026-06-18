/*
  Customer × program (COID 00–04) pairs excluded from limit monitoring.
  Deploy to COPAP / INSURANCE_REQUESTS_DATABASE (same as dbo.sp_LimitMonitoring_ByCopapEntity).

  Columns:
    CustID — Cietrade / Customer_Master.CustomerID
    COID — 00–04 (program lane)
    Comment — legacy short text (optional)
    Notes — free-form notes for the exclusion (recommended for new data)
*/
USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CL_LimitMonitoring_Exception', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CL_LimitMonitoring_Exception (
        CustID    INT          NOT NULL,
        COID      NCHAR(2)     NOT NULL,
        CreatedAt DATETIME2(0) NOT NULL CONSTRAINT DF_CL_LmEx_CreatedAt DEFAULT (SYSUTCDATETIME()),
        Comment   NVARCHAR(500) NULL,
        Notes     NVARCHAR(MAX) NULL,
        CONSTRAINT PK_CL_LimitMonitoring_Exception PRIMARY KEY CLUSTERED (CustID, COID),
        CONSTRAINT CK_CL_LimitMonitoring_Exception_COID CHECK (LTRIM(RTRIM(COID)) IN (N'00', N'01', N'02', N'03', N'04'))
    );
END
GO

/* Upgrade: add Notes on existing installs that only had Comment */
IF COL_LENGTH(N'dbo.CL_LimitMonitoring_Exception', N'Notes') IS NULL
BEGIN
    ALTER TABLE dbo.CL_LimitMonitoring_Exception ADD Notes NVARCHAR(MAX) NULL;
END
GO
