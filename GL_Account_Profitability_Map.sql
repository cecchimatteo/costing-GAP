/*
  GL account reference from your chart of accounts (CSV).
  1. Run this script once (or when changing table structure).
  2. Run GL_Account_Profitability_Map_Data.sql to load / refresh all rows from GL accounts.csv.

  Regenerate data file after CSV changes:
    python scripts\\build_gl_map_inserts.py
  (Edit CSV_PATH in that script if the CSV moves.)
*/

USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.GL_Account_Profitability_Map', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.GL_Account_Profitability_Map (
        GLAccount               VARCHAR(15)   NOT NULL,
        [Description]           NVARCHAR(200) NOT NULL,
        StatementType           VARCHAR(30)   NOT NULL
            CONSTRAINT CK_GL_Account_Profitability_Map_StatementType
                CHECK (StatementType IN (N'Balance Sheet', N'Income Statement')),
        ProfitabilityComponent  NVARCHAR(100) NOT NULL,
        IsActive                BIT           NOT NULL CONSTRAINT DF_GL_Account_Profitability_Map_IsActive DEFAULT (1),
        CreatedAt               DATETIME2     NOT NULL CONSTRAINT DF_GL_Account_Profitability_Map_CreatedAt DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_GL_Account_Profitability_Map PRIMARY KEY CLUSTERED (GLAccount)
    );

    CREATE NONCLUSTERED INDEX IX_GL_Account_Profitability_Map_Component
        ON dbo.GL_Account_Profitability_Map (ProfitabilityComponent)
        INCLUDE (GLAccount, StatementType)
        WHERE IsActive = 1;

    EXEC sys.sp_addextendedproperty
        @name = N'MS_Description',
        @value = N'Maps GL accounts to statement type (Balance Sheet vs Income Statement) and costing/profitability component for analysis.',
        @level0type = N'SCHEMA', @level0name = N'dbo',
        @level1type = N'TABLE',  @level1name = N'GL_Account_Profitability_Map';
END
GO

PRINT 'dbo.GL_Account_Profitability_Map is ready. Run GL_Account_Profitability_Map_Data.sql to load rows.';
GO
