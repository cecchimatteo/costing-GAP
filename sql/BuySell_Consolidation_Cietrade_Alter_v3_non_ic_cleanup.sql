/*
  One-time cleanup: remove non–intercompany rows from BuySell_RelatedWorksheets_Cietrade
  and orphan IC links. Run on Risk_Management_Copap after deploying sp_Refresh that uses
  WHEN NOT MATCHED BY SOURCE THEN DELETE (no manual retention for non-IC).
*/

USE Risk_Management_Copap;
GO

SET NOCOUNT ON;

DELETE l
FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l
WHERE EXISTS (
    SELECT 1
    FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw
    WHERE rw.BuySellNo = l.ICBuySellNo
      AND COALESCE(rw.Interco1_Customer, 0) = 0
);

DELETE FROM dbo.BuySell_RelatedWorksheets_Cietrade
WHERE COALESCE(Interco1_Customer, 0) = 0;

PRINT N'Non-IC rows removed from BuySell_RelatedWorksheets_Cietrade. Re-run dbo.sp_Refresh_BuySell_Consolidation_Cietrade to resync.';
GO
