/*
  Costing – Accounting comparison: worksheet detail rows (one row per FinalBuySellNo).

  Consolidation is performed in dbo.sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh (ledger + IC
  rolled up by cluster). This procedure only reads the refreshed cache and joins PIM / BuySell for
  display names — no Python-side final roll-up.

  Deploy to the ledger database (same as COPAP_TRANSACTION_LEDGER_V2 / Costing_FinalWKS_*).
*/

USE [Risk_Management_Copap];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE dbo.COPAP_CAC_WorksheetDetail_Get
    @PeriodFrom DATE,
    @PeriodTo   DATE
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    IF @PeriodFrom IS NULL OR @PeriodTo IS NULL OR @PeriodFrom > @PeriodTo
    BEGIN
        RAISERROR(N'Invalid period: PeriodFrom and PeriodTo required, From <= To.', 16, 1);
        RETURN;
    END;

    SELECT
        LTRIM(RTRIM(c.FinalBuySellNo)) AS FinalBuySellNo,
        c.MemberWksCount,
        c.TradeType,
        c.FinalCompanyNm,
        NULLIF(LTRIM(RTRIM(im.CustomerName)), N'') AS CustomerName,
        NULLIF(LTRIM(RTRIM(im.FinalVendorName)), N'') AS FinalVendorName,
        NULLIF(LTRIM(RTRIM(COALESCE(im.RefSoNo, bs.REFSONo))), N'') AS RefSoNo,
        CAST(c.TotalSales AS FLOAT) AS TotalSales,
        CAST(c.TotalPurchase AS FLOAT) AS TotalPurchase,
        CAST(c.Commission AS FLOAT) AS Commission,
        CAST(c.CreditInsurance AS FLOAT) AS CreditInsurance,
        CAST(c.OtherAmount AS FLOAT) AS OtherAmount,
        CAST(c.LcFees AS FLOAT) AS LcFees,
        CAST(c.ICEliminationSales AS FLOAT) AS ICEliminationSales,
        CAST(c.ICEliminationPurchase AS FLOAT) AS ICEliminationPurchase
    FROM dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade AS c
    LEFT JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        ON LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
    LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
        ON im.SourceDatabase = N'Cietrade'
       AND LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
    WHERE c.PeriodFrom = @PeriodFrom
      AND c.PeriodTo = @PeriodTo
      AND (
            ABS(COALESCE(c.TotalSales, 0))
          + ABS(COALESCE(c.TotalPurchase, 0))
          + ABS(COALESCE(c.Commission, 0))
          + ABS(COALESCE(c.CreditInsurance, 0))
          + ABS(COALESCE(c.OtherAmount, 0))
          + ABS(COALESCE(c.LcFees, 0))
          + ABS(COALESCE(c.ICEliminationSales, 0))
          + ABS(COALESCE(c.ICEliminationPurchase, 0))
      ) > 0
    ORDER BY c.FinalBuySellNo;
END
GO
