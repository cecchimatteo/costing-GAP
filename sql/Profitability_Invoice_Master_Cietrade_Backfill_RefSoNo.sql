/*
  One-time or repeatable: copy Ref SO from Cietrade BuySell into PIM.RefSoNo.
  Use when RefSoNo column exists but is still NULL (old MERGE proc, no refresh yet, or key mismatch).

  Run on Risk_Management_Copap. Requires cietrade.dbo.BuySell.REFSONo.
*/
USE Risk_Management_Copap;
GO

IF COL_LENGTH(N'dbo.Profitability_Invoice_Master_Cietrade', N'RefSoNo') IS NULL
BEGIN
    RAISERROR(N'Column RefSoNo missing — run Profitability_Invoice_Master_Cietrade_Alter_RefSoNo.sql first.', 16, 1);
    RETURN;
END
GO

DECLARE @Rows INT;

UPDATE im
SET im.RefSoNo = NULLIF(LTRIM(RTRIM(bs.REFSONo)), N'')
FROM dbo.Profitability_Invoice_Master_Cietrade AS im
INNER JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
    ON LTRIM(RTRIM(CAST(bs.BuySellNo AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(im.BuySellNo AS NVARCHAR(100))))
WHERE im.SourceDatabase = N'Cietrade'
  AND NULLIF(LTRIM(RTRIM(bs.REFSONo)), N'') IS NOT NULL
  AND (im.RefSoNo IS NULL OR LTRIM(RTRIM(im.RefSoNo)) <> NULLIF(LTRIM(RTRIM(bs.REFSONo)), N''));

SET @Rows = @@ROWCOUNT;
PRINT N'Profitability_Invoice_Master_Cietrade RefSoNo backfill: rows updated = ' + CAST(@Rows AS NVARCHAR(20));
GO
