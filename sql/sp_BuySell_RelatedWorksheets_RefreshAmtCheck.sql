/*
  Populate IC_Worksheet_SalesAmt / Final_Worksheet_PSupplierCost and IC_Sale_Final_Purchase_Mismatch
  on dbo.BuySell_RelatedWorksheets_Cietrade (Interco1_Customer = 1 rows).

  Final worksheet cost:
  1) If FinalRelatedWorksheetNumeric IS NOT NULL → PSupplierCost on that BuySell in cietrade.
  2) Else if IC link exists → first FinalBuySellNo in dbo.BuySell_FinalWKS_IC_Link_Cietrade.

  Mismatch = 1 when both amounts are non-NULL and ABS(SalesAmt - PSupplierCost) > 0.01.

  @BuySellNo NULL = all IC rows in Related Worksheets; else one key (trimmed match).

  Deploy to Risk_Management_Copap after BuySell_RelatedWorksheets_Cietrade_Alter_amt_columns.sql.
*/

USE [Risk_Management_Copap];
GO

CREATE OR ALTER PROCEDURE dbo.sp_BuySell_RelatedWorksheets_RefreshAmtCheck
    @BuySellNo VARCHAR(100) = NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @B VARCHAR(24) = NULLIF(LTRIM(RTRIM(@BuySellNo)), N'');

    ;WITH tgt AS (
        SELECT
            rw.BuySellNo,
            ic.SalesAmt AS ICSales,
            COALESCE(fb.PSupplierCost, fl.PSupplierCost) AS FinalPurch
        FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        INNER JOIN cietrade.dbo.BuySell AS ic WITH (NOLOCK)
            ON LTRIM(RTRIM(ic.BuySellNo)) = rw.BuySellNo
        OUTER APPLY (
            SELECT TOP (1)
                bsx.PSupplierCost
            FROM cietrade.dbo.BuySell AS bsx WITH (NOLOCK)
            WHERE rw.FinalRelatedWorksheetNumeric IS NOT NULL
              AND LTRIM(RTRIM(bsx.BuySellNo)) = CAST(rw.FinalRelatedWorksheetNumeric AS VARCHAR(24))
        ) AS fb
        OUTER APPLY (
            SELECT TOP (1)
                bsy.PSupplierCost
            FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
            INNER JOIN cietrade.dbo.BuySell AS bsy WITH (NOLOCK)
                ON LTRIM(RTRIM(bsy.BuySellNo)) = l.FinalBuySellNo
            WHERE l.ICBuySellNo = rw.BuySellNo
              AND rw.FinalRelatedWorksheetNumeric IS NULL
            ORDER BY l.FinalBuySellNo
        ) AS fl
        WHERE rw.Interco1_Customer = 1
          AND (@B IS NULL OR rw.BuySellNo = @B)
    )
    UPDATE rw
    SET
        IC_Worksheet_SalesAmt = t.ICSales,
        Final_Worksheet_PSupplierCost = t.FinalPurch,
        IC_Sale_Final_Purchase_Mismatch = CASE
            WHEN t.ICSales IS NULL OR t.FinalPurch IS NULL THEN 0
            WHEN ABS(t.ICSales - t.FinalPurch) > CAST(0.01 AS DECIMAL(19, 4)) THEN 1
            ELSE 0
        END
    FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw
    INNER JOIN tgt AS t ON t.BuySellNo = rw.BuySellNo;
END
GO
