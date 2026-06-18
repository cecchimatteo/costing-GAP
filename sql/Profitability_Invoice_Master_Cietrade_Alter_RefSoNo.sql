/*
  Run once on Risk_Management_Copap.

  Then:
  1) Redeploy dbo.sp_RefreshProfitabilityData_Cietrade from create_profitability_cietrade_objects.sql (MERGE must set RefSoNo).
  2) Run Profitability_Invoice_Master_Cietrade_Backfill_RefSoNo.sql to populate existing rows immediately.
*/
USE Risk_Management_Copap;
GO

IF COL_LENGTH(N'dbo.Profitability_Invoice_Master_Cietrade', N'RefSoNo') IS NULL
BEGIN
    ALTER TABLE dbo.Profitability_Invoice_Master_Cietrade ADD
        RefSoNo NVARCHAR(80) NULL;
END
GO

PRINT N'Profitability_Invoice_Master_Cietrade.RefSoNo ready.';
GO
