/*
  Cietrade profitability: audit tables (GPLedger + Payables) + components + results.
  Mirrors OCI Risk Management logic (sp_RefreshProfitabilityData_OnPageLoad) but sources
  Cietrade.dbo.* and writes *_Cietrade tables in Risk_Management_Copap.

  AUDIT TABLES (Risk_Management_Copap) — create if missing when you run this script:
    dbo.Profitability_Adjustments_Audit_Cietrade
    dbo.Profitability_Expenses_Audit_Cietrade
  If you do not see them in SSMS, deploy this script against the ledger database.

  Deploy: Risk_Management_Copap (LEDGER_DATABASE).
  Requires: dbo.Profitability_Invoice_Master_Cietrade, dbo.Profitability_Invoice_Components_Cietrade,
            dbo.Profitability_Invoice_Results_Cietrade, dbo.Profitability_Configuration_Cietrade
            (from create_profitability_cietrade_objects.sql).

  After deploy, refresh data for a period:
    EXEC dbo.sp_RefreshProfitabilityCietrade_AuditComponentsResults @PeriodFrom = '2026-04-01', @PeriodTo = '2026-04-30';

  ---------------------------------------------------------------------------
  HOW sp_RefreshProfitabilityCietrade_AuditComponentsResults WORKS (summary)
  ---------------------------------------------------------------------------
  1) #R — InvoiceMasterID rows in Profitability_Invoice_Master_Cietrade for the
     period (Cietrade, status I/C). This scopes all deletes/inserts below.

  2) Profitability_Adjustments_Audit_Cietrade — DELETE scoped rows, then INSERT
     from Cietrade.dbo.GPLedger joined to PIM by BuySellNo. GL description from
     GL_Account_Profitability_Map; counterparty name from Counterparty using
     string equality on AdjCpID ↔ CpID (no int conversion — values may be
     numeric strings or placeholders such as (INV)).

  3) Profitability_Expenses_Audit_Cietrade — same pattern from Payables
     (ItemIDSource = 'D'), CpID matched to Counterparty as nvarchar only.

  4) Profitability_Invoice_Components_Cietrade (LineItemID NULL) — one row per
     invoice: base sales/cost/interest from Cietrade.dbo.BuySell; adjustments
     bucketed from audit rows by GLAcct (5100 freight vs packaging when AdjCpID
     is 3840, sales/purchase adj lists, credit ins 6320, commission 6200 split
     external vs internal by AdjCpID string list, LC 6150, remainder → other);
     freight/packaging/insurance/commissions/other/LC stored as negative costs.

  5) Profitability_Invoice_Results_Cietrade — derived from components: finance
     revenue, operating income, NPBT/NPAT, percentages, SGA/tax per config table,
     placeholder risk fields.

  This proc does NOT MERGE Profitability_Invoice_Master_Cietrade (that is
  sp_RefreshProfitabilityData_Cietrade). Wrong totals usually mean master out of
  date or this proc not run after GL/Payables changed.
*/

USE [Risk_Management_Copap];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.Profitability_Adjustments_Audit_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Profitability_Adjustments_Audit_Cietrade (
        AuditID BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
        InvoiceMasterID BIGINT NOT NULL,
        SourceDatabase NVARCHAR(50) NOT NULL CONSTRAINT DF_PAA_C_Source DEFAULT (N'Cietrade'),
        BuySellNo NVARCHAR(100) NOT NULL,
        LedgerID NVARCHAR(100) NULL,
        GrossProfit MONEY NULL,
        GLAcct NVARCHAR(50) NULL,
        AdjCpID NVARCHAR(100) NULL,
        AdjApproved NVARCHAR(1) NULL,
        AdjCompleted NVARCHAR(1) NULL,
        AdjPosted NVARCHAR(1) NULL,
        AdjPostDt DATE NULL,
        Reversed NVARCHAR(1) NULL,
        ReverseBatchNo NVARCHAR(100) NULL,
        CreatedDate DATETIME2(3) NOT NULL CONSTRAINT DF_PAA_C_Created DEFAULT (SYSUTCDATETIME()),
        LastRefreshDate DATETIME2(3) NOT NULL CONSTRAINT DF_PAA_C_Ref DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT FK_PAA_C_Master FOREIGN KEY (InvoiceMasterID)
            REFERENCES dbo.Profitability_Invoice_Master_Cietrade (InvoiceMasterID)
            ON DELETE CASCADE
    );
    CREATE INDEX IX_PAA_C_InvoiceMasterID ON dbo.Profitability_Adjustments_Audit_Cietrade (InvoiceMasterID);
END
GO

IF OBJECT_ID(N'dbo.Profitability_Expenses_Audit_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Profitability_Expenses_Audit_Cietrade (
        AuditID BIGINT IDENTITY(1,1) NOT NULL PRIMARY KEY,
        InvoiceMasterID BIGINT NOT NULL,
        SourceDatabase NVARCHAR(50) NOT NULL CONSTRAINT DF_PEA_C_Source DEFAULT (N'Cietrade'),
        BuySellNo NVARCHAR(100) NOT NULL,
        PayableID NVARCHAR(100) NULL,
        Amount MONEY NULL,
        GLAcct NVARCHAR(50) NULL,
        CpID NVARCHAR(100) NULL,
        ItemIDSource NVARCHAR(50) NULL,
        Posted NVARCHAR(1) NULL,
        Reversed NVARCHAR(1) NULL,
        ReversePayableID NVARCHAR(100) NULL,
        ReverseBatchNo NVARCHAR(100) NULL,
        CreatedDate DATETIME2(3) NOT NULL CONSTRAINT DF_PEA_C_Created DEFAULT (SYSUTCDATETIME()),
        LastRefreshDate DATETIME2(3) NOT NULL CONSTRAINT DF_PEA_C_Ref DEFAULT (SYSUTCDATETIME()),
        CONSTRAINT FK_PEA_C_Master FOREIGN KEY (InvoiceMasterID)
            REFERENCES dbo.Profitability_Invoice_Master_Cietrade (InvoiceMasterID)
            ON DELETE CASCADE
    );
    CREATE INDEX IX_PEA_C_InvoiceMasterID ON dbo.Profitability_Expenses_Audit_Cietrade (InvoiceMasterID);
END
GO

/* Enrich audit rows: GL description from dbo.GL_Account_Profitability_Map (profitability chart
   aligned with Profitability_Invoice_Master_Cietrade refresh); counterparty display name from Cietrade.dbo.Counterparty. */
IF COL_LENGTH(N'dbo.Profitability_Adjustments_Audit_Cietrade', N'GLAcctName') IS NULL
    ALTER TABLE dbo.Profitability_Adjustments_Audit_Cietrade ADD GLAcctName NVARCHAR(200) NULL;
IF COL_LENGTH(N'dbo.Profitability_Adjustments_Audit_Cietrade', N'CounterpartyName') IS NULL
    ALTER TABLE dbo.Profitability_Adjustments_Audit_Cietrade ADD CounterpartyName NVARCHAR(500) NULL;
IF COL_LENGTH(N'dbo.Profitability_Expenses_Audit_Cietrade', N'GLAcctName') IS NULL
    ALTER TABLE dbo.Profitability_Expenses_Audit_Cietrade ADD GLAcctName NVARCHAR(200) NULL;
IF COL_LENGTH(N'dbo.Profitability_Expenses_Audit_Cietrade', N'CounterpartyName') IS NULL
    ALTER TABLE dbo.Profitability_Expenses_Audit_Cietrade ADD CounterpartyName NVARCHAR(500) NULL;
GO

/* GL 5100: freight vs packaging split (AdjCpID/CpID 3840 = packaging). Cost buckets stored as negative (P&L). */
IF COL_LENGTH(N'dbo.Profitability_Invoice_Components_Cietrade', N'PackagingAmount') IS NULL
    ALTER TABLE dbo.Profitability_Invoice_Components_Cietrade ADD PackagingAmount MONEY NULL;
GO

IF OBJECT_ID(N'dbo.sp_RefreshProfitabilityCietrade_AuditComponentsResults', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_RefreshProfitabilityCietrade_AuditComponentsResults;
GO

CREATE PROCEDURE dbo.sp_RefreshProfitabilityCietrade_AuditComponentsResults
    @PeriodFrom DATE = NULL,
    @PeriodTo   DATE = NULL
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    IF @PeriodFrom IS NOT NULL AND @PeriodTo IS NOT NULL AND @PeriodFrom > @PeriodTo
    BEGIN
        RAISERROR(N'Invalid period: PeriodFrom must be <= PeriodTo.', 16, 1);
        RETURN;
    END;

    DECLARE @SGA_Percentage DECIMAL(5,4);
    DECLARE @Tax_Percentage DECIMAL(5,4);

    SELECT @SGA_Percentage = CAST(ConfigValue AS DECIMAL(5,4))
    FROM dbo.Profitability_Configuration_Cietrade
    WHERE ConfigKey = N'SGA_Percentage' AND IsActive = 1;

    SELECT @Tax_Percentage = CAST(ConfigValue AS DECIMAL(5,4))
    FROM dbo.Profitability_Configuration_Cietrade
    WHERE ConfigKey = N'Tax_Percentage' AND IsActive = 1;

    IF @SGA_Percentage IS NULL SET @SGA_Percentage = 0.0085;
    IF @Tax_Percentage IS NULL SET @Tax_Percentage = 0.27;

    IF OBJECT_ID('tempdb..#R') IS NOT NULL DROP TABLE #R;
    CREATE TABLE #R (InvoiceMasterID BIGINT NOT NULL PRIMARY KEY);

    INSERT INTO #R (InvoiceMasterID)
    SELECT im.InvoiceMasterID
    FROM dbo.Profitability_Invoice_Master_Cietrade im
    WHERE im.SourceDatabase = N'Cietrade'
      AND im.Status IN (N'I', N'C')
      AND (
            @PeriodFrom IS NULL
            OR @PeriodTo IS NULL
            OR (im.InvoiceDate >= @PeriodFrom AND im.InvoiceDate <= @PeriodTo)
          );

    DELETE paa
    FROM dbo.Profitability_Adjustments_Audit_Cietrade AS paa
    INNER JOIN #R ON paa.InvoiceMasterID = #R.InvoiceMasterID;

    INSERT INTO dbo.Profitability_Adjustments_Audit_Cietrade
        (InvoiceMasterID, SourceDatabase, BuySellNo, LedgerID, GrossProfit, GLAcct,
         GLAcctName, AdjCpID, CounterpartyName, AdjApproved, AdjCompleted, AdjPosted, AdjPostDt, Reversed, ReverseBatchNo,
         CreatedDate, LastRefreshDate)
    SELECT
        im.InvoiceMasterID,
        N'Cietrade' AS SourceDatabase,
        CAST(gl.BuySellNo AS NVARCHAR(100)),
        CAST(gl.LedgerID AS NVARCHAR(100)),
        gl.GrossProfit,
        CAST(gl.GLAcct AS NVARCHAR(50)),
        glMap.[Description],
        CAST(gl.AdjCpID AS NVARCHAR(100)),
        NULLIF(LTRIM(RTRIM(cp.CompanyNm)), N''),
        CAST(gl.AdjApproved AS NVARCHAR(1)),
        CAST(gl.AdjCompleted AS NVARCHAR(1)),
        CAST(gl.AdjPosted AS NVARCHAR(1)),
        gl.AdjPostDt,
        CAST(CASE WHEN gl.Reversed = 1 THEN N'1' WHEN gl.Reversed = 0 THEN N'0' ELSE NULL END AS NVARCHAR(1)),
        CAST(gl.ReverseBatchNo AS NVARCHAR(100)),
        SYSUTCDATETIME(),
        SYSUTCDATETIME()
    FROM Cietrade.dbo.GPLedger AS gl
    INNER JOIN dbo.Profitability_Invoice_Master_Cietrade AS im
        ON LTRIM(RTRIM(CAST(gl.BuySellNo AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(im.BuySellNo AS NVARCHAR(100))))
       AND im.SourceDatabase = N'Cietrade'
    INNER JOIN #R ON im.InvoiceMasterID = #R.InvoiceMasterID
    OUTER APPLY (
        SELECT TOP 1 m.[Description]
        FROM dbo.GL_Account_Profitability_Map AS m
        WHERE LTRIM(RTRIM(CAST(gl.GLAcct AS NVARCHAR(30)))) = LTRIM(RTRIM(CAST(m.GLAccount AS NVARCHAR(30))))
        ORDER BY CASE WHEN m.IsActive = 1 THEN 0 ELSE 1 END
    ) AS glMap
    LEFT JOIN Cietrade.dbo.Counterparty AS cp
        ON LTRIM(RTRIM(CAST(gl.AdjCpID AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(100))));

    DELETE pea
    FROM dbo.Profitability_Expenses_Audit_Cietrade AS pea
    INNER JOIN #R ON pea.InvoiceMasterID = #R.InvoiceMasterID;

    INSERT INTO dbo.Profitability_Expenses_Audit_Cietrade
        (InvoiceMasterID, SourceDatabase, BuySellNo, PayableID, Amount, GLAcct,
         GLAcctName, CpID, CounterpartyName, ItemIDSource, Posted, Reversed, ReversePayableID, ReverseBatchNo,
         CreatedDate, LastRefreshDate)
    SELECT
        im.InvoiceMasterID,
        N'Cietrade',
        CAST(p.BuySellNo AS NVARCHAR(100)),
        CAST(p.PayableID AS NVARCHAR(100)),
        p.Amount,
        CAST(p.GLAcct AS NVARCHAR(50)),
        glMap.[Description],
        CAST(p.CpID AS NVARCHAR(100)),
        NULLIF(LTRIM(RTRIM(cp.CompanyNm)), N''),
        CAST(p.ItemIDSource AS NVARCHAR(50)),
        CAST(CASE WHEN p.Posted = 1 THEN N'1' WHEN p.Posted = 0 THEN N'0' ELSE NULL END AS NVARCHAR(1)),
        CAST(CASE WHEN p.Reversed = 1 THEN N'1' WHEN p.Reversed = 0 THEN N'0' ELSE NULL END AS NVARCHAR(1)),
        NULL,
        CAST(p.ReverseBatchNo AS NVARCHAR(100)),
        SYSUTCDATETIME(),
        SYSUTCDATETIME()
    FROM Cietrade.dbo.Payables AS p
    INNER JOIN dbo.Profitability_Invoice_Master_Cietrade AS im
        ON LTRIM(RTRIM(CAST(p.BuySellNo AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(im.BuySellNo AS NVARCHAR(100))))
       AND im.SourceDatabase = N'Cietrade'
    INNER JOIN #R ON im.InvoiceMasterID = #R.InvoiceMasterID
    OUTER APPLY (
        SELECT TOP 1 m.[Description]
        FROM dbo.GL_Account_Profitability_Map AS m
        WHERE LTRIM(RTRIM(CAST(p.GLAcct AS NVARCHAR(30)))) = LTRIM(RTRIM(CAST(m.GLAccount AS NVARCHAR(30))))
        ORDER BY CASE WHEN m.IsActive = 1 THEN 0 ELSE 1 END
    ) AS glMap
    LEFT JOIN Cietrade.dbo.Counterparty AS cp
        ON LTRIM(RTRIM(CAST(p.CpID AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(100))))
    WHERE p.ItemIDSource = N'D';

    DELETE pic
    FROM dbo.Profitability_Invoice_Components_Cietrade AS pic
    INNER JOIN #R ON pic.InvoiceMasterID = #R.InvoiceMasterID
    WHERE pic.LineItemID IS NULL;

    INSERT INTO dbo.Profitability_Invoice_Components_Cietrade
        (InvoiceMasterID, LineItemID, SalesAmount, SalesAdjustmentAmount, PurchaseAmount, PurchaseAdjustmentAmount,
         FreightAmount, PackagingAmount, CreditInsuranceAmount, ExternalCommissionAmount, InternalCommissionAmount, OtherExpensesAmount,
         InterestExpenseAmount, LC_FeesAmount, LastRefreshDate)
    SELECT
        im.InvoiceMasterID,
        NULL,
        ISNULL(bs.SalesAmt, 0),
        ISNULL(paa_agg.SalesAdjustmentAmount, 0) + ISNULL(pea_agg.SalesAdjustmentAmount, 0),
        ISNULL(bs.PSupplierCost, 0),
        ISNULL(paa_agg.PurchaseAdjustmentAmount, 0) + ISNULL(pea_agg.PurchaseAdjustmentAmount, 0),
        -(ISNULL(paa_agg.FreightAmount, 0) + ISNULL(pea_agg.FreightAmount, 0)),
        -(ISNULL(paa_agg.PackagingAmount, 0) + ISNULL(pea_agg.PackagingAmount, 0)),
        -(ISNULL(paa_agg.CreditInsuranceAmount, 0) + ISNULL(pea_agg.CreditInsuranceAmount, 0)),
        -(ISNULL(paa_agg.ExternalCommissionAmount, 0) + ISNULL(pea_agg.ExternalCommissionAmount, 0)),
        -(ISNULL(paa_agg.InternalCommissionAmount, 0) + ISNULL(pea_agg.InternalCommissionAmount, 0)),
        -(ISNULL(paa_agg.OtherExpensesAmount, 0) + ISNULL(pea_agg.OtherExpensesAmount, 0)),
        ISNULL(bs.IntInterest, 0) + ISNULL(bs.IntInterestAdjAmt, 0),
        -(ISNULL(paa_agg.LC_FeesAmount, 0)),
        SYSUTCDATETIME()
    FROM dbo.Profitability_Invoice_Master_Cietrade AS im
    INNER JOIN #R ON im.InvoiceMasterID = #R.InvoiceMasterID
    INNER JOIN Cietrade.dbo.BuySell AS bs
        ON LTRIM(RTRIM(CAST(bs.BuySellNo AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(im.BuySellNo AS NVARCHAR(100))))
    LEFT JOIN (
        SELECT
            InvoiceMasterID,
            SUM(CASE
                    WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'5100'
                     AND (NULLIF(LTRIM(RTRIM(CAST(AdjCpID AS NVARCHAR(100)))), N'') IS NULL
                          OR LTRIM(RTRIM(CAST(AdjCpID AS NVARCHAR(100)))) <> N'3840')
                THEN GrossProfit ELSE 0 END) AS FreightAmount,
            SUM(CASE
                    WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'5100'
                     AND LTRIM(RTRIM(CAST(AdjCpID AS NVARCHAR(100)))) = N'3840'
                THEN GrossProfit ELSE 0 END) AS PackagingAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) IN (N'4000', N'4010', N'4046', N'4045', N'5040', N'4020', N'4049', N'4009') THEN GrossProfit ELSE 0 END) AS SalesAdjustmentAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) IN (N'5000', N'5010', N'5020', N'5030', N'5050') THEN GrossProfit ELSE 0 END) AS PurchaseAdjustmentAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6320' THEN GrossProfit ELSE 0 END) AS CreditInsuranceAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6200'
                      AND LTRIM(RTRIM(CAST(AdjCpID AS NVARCHAR(100)))) NOT IN (N'4913', N'2121', N'4931', N'5136', N'5110')
                 THEN GrossProfit ELSE 0 END) AS ExternalCommissionAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6200'
                      AND LTRIM(RTRIM(CAST(AdjCpID AS NVARCHAR(100)))) IN (N'4913', N'2121', N'4931', N'5136', N'5110')
                 THEN GrossProfit ELSE 0 END) AS InternalCommissionAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6150' THEN GrossProfit ELSE 0 END) AS LC_FeesAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) NOT IN (N'5100', N'6320', N'6200', N'6150', N'4000', N'4010', N'4046', N'4045', N'5040', N'4020', N'4049', N'4009', N'5000', N'5010', N'5020', N'5030', N'5050')
                THEN GrossProfit ELSE 0 END) AS OtherExpensesAmount
        FROM dbo.Profitability_Adjustments_Audit_Cietrade
        GROUP BY InvoiceMasterID
    ) AS paa_agg ON im.InvoiceMasterID = paa_agg.InvoiceMasterID
    LEFT JOIN (
        SELECT
            InvoiceMasterID,
            SUM(CASE
                    WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'5100'
                     AND (NULLIF(LTRIM(RTRIM(CAST(CpID AS NVARCHAR(100)))), N'') IS NULL
                          OR LTRIM(RTRIM(CAST(CpID AS NVARCHAR(100)))) <> N'3840')
                THEN Amount * -1 ELSE 0 END) AS FreightAmount,
            SUM(CASE
                    WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'5100'
                     AND LTRIM(RTRIM(CAST(CpID AS NVARCHAR(100)))) = N'3840'
                THEN Amount * -1 ELSE 0 END) AS PackagingAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) IN (N'4000', N'4010', N'4046', N'4045', N'5040', N'4020', N'4049', N'4009') THEN Amount * -1 ELSE 0 END) AS SalesAdjustmentAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) IN (N'5000', N'5010', N'5020', N'5030', N'5050') THEN Amount * -1 ELSE 0 END) AS PurchaseAdjustmentAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6320' THEN Amount * -1 ELSE 0 END) AS CreditInsuranceAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6200'
                      AND LTRIM(RTRIM(CAST(CpID AS NVARCHAR(100)))) NOT IN (N'4913', N'2121', N'4931', N'5136', N'5110')
                 THEN Amount * -1 ELSE 0 END) AS ExternalCommissionAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) = N'6200'
                      AND LTRIM(RTRIM(CAST(CpID AS NVARCHAR(100)))) IN (N'4913', N'2121', N'4931', N'5136', N'5110')
                 THEN Amount * -1 ELSE 0 END) AS InternalCommissionAmount,
            SUM(CASE WHEN LTRIM(RTRIM(CAST(GLAcct AS NVARCHAR(50)))) NOT IN (N'5100', N'6320', N'6200', N'6150', N'4000', N'4010', N'4046', N'4045', N'5040', N'4020', N'4049', N'4009', N'5000', N'5010', N'5020', N'5030', N'5050')
                THEN Amount * -1 ELSE 0 END) AS OtherExpensesAmount
        FROM dbo.Profitability_Expenses_Audit_Cietrade
        GROUP BY InvoiceMasterID
    ) AS pea_agg ON im.InvoiceMasterID = pea_agg.InvoiceMasterID;

    DELETE pir
    FROM dbo.Profitability_Invoice_Results_Cietrade AS pir
    INNER JOIN #R ON pir.InvoiceMasterID = #R.InvoiceMasterID
    WHERE pir.LineItemID IS NULL;

    INSERT INTO dbo.Profitability_Invoice_Results_Cietrade
        (InvoiceMasterID, LineItemID, SalesAmount, SalesAdjustmentAmount, PurchaseAmount, PurchaseAdjustmentAmount,
         FreightAmount, CreditInsuranceAmount, ExternalCommissionAmount, OtherExpensesAmount, InterestExpenseAmount,
         LC_FeesAmount, InternalCommissionAmount,
         FinanceRevenue, OperatingIncome, NetProfitBeforeCommissions, NetProfitAfterCommissions,
         FinanceRevenue_Pct, OperatingIncome_Pct, NetProfitBeforeCommissions_Pct, NetProfitAfterCommissions_Pct,
         SGA_Amount, SGA_Percentage, PreTaxIncome, TaxAmount, Tax_Percentage, NetIncome,
         CreditRiskAdjustment, CreditRisk_Percentage, CountryRiskAdjustment, CountryRisk_Percentage, RiskAdjustedNetIncome,
         LastRefreshDate)
    SELECT
        pic.InvoiceMasterID,
        NULL,
        pic.SalesAmount,
        pic.SalesAdjustmentAmount,
        pic.PurchaseAmount,
        pic.PurchaseAdjustmentAmount,
        pic.FreightAmount,
        pic.CreditInsuranceAmount,
        pic.ExternalCommissionAmount,
        pic.OtherExpensesAmount,
        pic.InterestExpenseAmount,
        pic.LC_FeesAmount,
        pic.InternalCommissionAmount,
        (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0),
        (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount),
        (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount),
        (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount),
        CASE WHEN (pic.SalesAmount + pic.SalesAdjustmentAmount) <> 0
             THEN CAST((pic.SalesAmount + pic.SalesAdjustmentAmount - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)) AS DECIMAL(18,4))
                  / CAST((pic.SalesAmount + pic.SalesAdjustmentAmount) AS DECIMAL(18,4))
             ELSE NULL END,
        CASE WHEN (pic.SalesAmount + pic.SalesAdjustmentAmount) <> 0
             THEN CAST(
                (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
                - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
                AS DECIMAL(18,4)) / CAST((pic.SalesAmount + pic.SalesAdjustmentAmount) AS DECIMAL(18,4))
             ELSE NULL END,
        CASE WHEN (pic.SalesAmount + pic.SalesAdjustmentAmount) <> 0
             THEN CAST(
                (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
                - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
                - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount)
                AS DECIMAL(18,4)) / CAST((pic.SalesAmount + pic.SalesAdjustmentAmount) AS DECIMAL(18,4))
             ELSE NULL END,
        CASE WHEN (pic.SalesAmount + pic.SalesAdjustmentAmount) <> 0
             THEN CAST(
                (pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
                - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
                - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount)
                AS DECIMAL(18,4)) / CAST((pic.SalesAmount + pic.SalesAdjustmentAmount) AS DECIMAL(18,4))
             ELSE NULL END,
        ((pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount)) * @SGA_Percentage,
        @SGA_Percentage,
        ((pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount)) * (1 - @SGA_Percentage),
        ((pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount)) * (1 - @SGA_Percentage) * @Tax_Percentage,
        @Tax_Percentage,
        ((pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount)) * (1 - @SGA_Percentage) * (1 - @Tax_Percentage),
        0, 0, 0, 0,
        ((pic.SalesAmount + pic.SalesAdjustmentAmount) - pic.PurchaseAmount - pic.PurchaseAdjustmentAmount + pic.FreightAmount + ISNULL(pic.PackagingAmount, 0)
            - ABS(pic.CreditInsuranceAmount) - ABS(pic.ExternalCommissionAmount) - ABS(pic.OtherExpensesAmount)
            - ABS(pic.InterestExpenseAmount) - ABS(pic.LC_FeesAmount) - ABS(pic.InternalCommissionAmount)) * (1 - @SGA_Percentage) * (1 - @Tax_Percentage),
        SYSUTCDATETIME()
    FROM dbo.Profitability_Invoice_Components_Cietrade AS pic
    INNER JOIN #R ON pic.InvoiceMasterID = #R.InvoiceMasterID
    INNER JOIN dbo.Profitability_Invoice_Master_Cietrade AS im ON im.InvoiceMasterID = pic.InvoiceMasterID
    WHERE pic.LineItemID IS NULL
      AND im.Status IN (N'I', N'C');
END;
GO

PRINT N'sp_RefreshProfitabilityCietrade_AuditComponentsResults created. Run after master refresh.';
GO
