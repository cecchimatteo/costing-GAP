/*
  CAC trade-type alias map (Risk_Management_Copap).

  Data-driven display rollup for Costing - Accounting comparison. Every SP
  that surfaces TradeType to the CAC page reads this table and replaces
  RawTradeType with CanonicalTradeType when a row matches:

      LEFT JOIN dbo.CAC_TradeType_Alias AS tt WITH (NOLOCK)
        ON tt.RawTradeType = <source>.TradeType
      ... COALESCE(tt.CanonicalTradeType, <source>.TradeType) AS TradeType

  Why a table (not inline CASE in each SP):
    - Adding future rollups is a 1-row INSERT, not a multi-SP redeploy.
    - The Costing_FinalWKS_Profitability_IC_Adjust_Cietrade cache stores the
      canonical value, so every downstream read (incl. COPAP_CAC_WorksheetDetail_Get
      and the Python merge) gets canonical TradeType for free — no per-row CPU.

  Comparisons against RawTradeType use the database default collation
  (case-insensitive on a stock SQL Server install), so 'AEM Trade',
  'aem trade', and 'AEM TRADE' all map to the same canonical row.

  Deployment order on a server that already has CAC running:
    1. Deploy this script (creates + seeds the table).
    2. Redeploy COPAP_TRANSACTION_LEDGER_V2.sql, COPAP_IntercompanyTransactionJournal.sql,
       and sql/Costing_FinalWKS_Profitability_IC_Adjust.sql.
    3. Open /costing-accounting-comparison?refresh_cache=1 once so the period
       cache repopulates with canonical TradeType values (otherwise existing
       cache rows will keep their raw value until the cache naturally rolls).

  To roll back a single alias: DELETE FROM dbo.CAC_TradeType_Alias WHERE RawTradeType = N'…';
  then re-run the period cache refresh (?refresh_cache=1).
*/

USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.CAC_TradeType_Alias', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CAC_TradeType_Alias (
        RawTradeType        NVARCHAR(100) NOT NULL,
        CanonicalTradeType  NVARCHAR(100) NOT NULL,
        Notes               NVARCHAR(500) NULL,
        UpdatedUtc          DATETIME2 NOT NULL
            CONSTRAINT DF_CAC_TradeType_Alias_Updated DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT PK_CAC_TradeType_Alias PRIMARY KEY CLUSTERED (RawTradeType)
    );
END
GO

/* Idempotent seed: keep canonical value / notes current on re-run. */
MERGE dbo.CAC_TradeType_Alias AS t
USING (VALUES
    (N'AEM Trade', N'PVC', N'Display rollup: AEM Trade reported as PVC.'),
    (N'CNergiz',   N'PVC', N'Display rollup: CNergiz reported as PVC.')
) AS s (RawTradeType, CanonicalTradeType, Notes)
   ON t.RawTradeType = s.RawTradeType
WHEN MATCHED AND (
        t.CanonicalTradeType <> s.CanonicalTradeType
     OR ISNULL(t.Notes, N'') <> ISNULL(s.Notes, N'')
) THEN UPDATE SET
        CanonicalTradeType = s.CanonicalTradeType,
        Notes              = s.Notes,
        UpdatedUtc         = SYSUTCDATETIME()
WHEN NOT MATCHED THEN
    INSERT (RawTradeType, CanonicalTradeType, Notes)
    VALUES (s.RawTradeType, s.CanonicalTradeType, s.Notes);
GO

PRINT N'dbo.CAC_TradeType_Alias deployed. Run ?refresh_cache=1 on the CAC page once so the period cache repopulates with canonical TradeType.';
GO
