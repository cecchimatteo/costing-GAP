/*
  v2 alterations — run once on existing Risk_Management_Copap after BuySell_Consolidation_Cietrade.sql

  - Final WKS: exclude BuySell.Status = 'X' (also applied in sp_Refresh - redeploy proc from main file)
  - Related Worksheets: only intercompany-customer BuySellNo in table; manual RelNo overlay columns
  - Final WKS ↔ IC worksheet links (modal)
*/

USE Risk_Management_Copap;
GO

IF COL_LENGTH('dbo.BuySell_RelatedWorksheets_Cietrade', 'ManualRelatedWorksheetNumeric') IS NULL
BEGIN
    ALTER TABLE dbo.BuySell_RelatedWorksheets_Cietrade ADD
        ManualRelatedWorksheetNumeric BIGINT NULL,
        ManualUpdatedUtc DATETIME2 NULL;
END
GO

/* Final RelNo: manual wins over PIM-derived RelatedWorksheetNumeric */
IF NOT EXISTS (
    SELECT 1 FROM sys.columns
    WHERE object_id = OBJECT_ID(N'dbo.BuySell_RelatedWorksheets_Cietrade')
      AND name = N'FinalRelatedWorksheetNumeric'
)
BEGIN
    ALTER TABLE dbo.BuySell_RelatedWorksheets_Cietrade
    ADD FinalRelatedWorksheetNumeric AS (COALESCE(ManualRelatedWorksheetNumeric, RelatedWorksheetNumeric)) PERSISTED;
END
GO

IF OBJECT_ID(N'dbo.BuySell_FinalWKS_IC_Link_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_FinalWKS_IC_Link_Cietrade (
        FinalBuySellNo VARCHAR(24) NOT NULL,
        ICBuySellNo    VARCHAR(24) NOT NULL,
        CreatedAtUtc   DATETIME2 NOT NULL CONSTRAINT DF_BuySell_IC_Link_Created DEFAULT (SYSUTCDATETIME()),
        CreatedBy      NVARCHAR(128) NULL,
        CONSTRAINT PK_BuySell_FinalWKS_IC_Link PRIMARY KEY (FinalBuySellNo, ICBuySellNo),
        CONSTRAINT FK_BuySell_IC_Link_Final FOREIGN KEY (FinalBuySellNo)
            REFERENCES dbo.BuySell_FinalWKS_Cietrade (BuySellNo) ON DELETE CASCADE
    );
    CREATE INDEX IX_BuySell_IC_Link_IC ON dbo.BuySell_FinalWKS_IC_Link_Cietrade (ICBuySellNo);
END
GO

PRINT N'BuySell_Consolidation_Cietrade v2 alter complete. Redeploy sp_Refresh_BuySell_Consolidation_Cietrade from BuySell_Consolidation_Cietrade.sql.';
GO
