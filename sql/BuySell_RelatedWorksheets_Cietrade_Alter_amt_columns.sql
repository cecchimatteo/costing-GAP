/*
  IC worksheet: compare intercompany sale (cietrade BuySell.SalesAmt) to final worksheet purchase cost
  (cietrade BuySell.PSupplierCost on the resolved final BuySell).

  Deploy to ledger DB (Risk_Management_Copap) before dbo.sp_BuySell_RelatedWorksheets_RefreshAmtCheck
  and before refreshing dbo.sp_Refresh_BuySell_Consolidation_Cietrade.
*/

USE [Risk_Management_Copap];
GO

IF COL_LENGTH('dbo.BuySell_RelatedWorksheets_Cietrade', 'IC_Worksheet_SalesAmt') IS NULL
    ALTER TABLE dbo.BuySell_RelatedWorksheets_Cietrade ADD
        IC_Worksheet_SalesAmt DECIMAL(19, 4) NULL;
GO

IF COL_LENGTH('dbo.BuySell_RelatedWorksheets_Cietrade', 'Final_Worksheet_PSupplierCost') IS NULL
    ALTER TABLE dbo.BuySell_RelatedWorksheets_Cietrade ADD
        Final_Worksheet_PSupplierCost DECIMAL(19, 4) NULL;
GO

IF COL_LENGTH('dbo.BuySell_RelatedWorksheets_Cietrade', 'IC_Sale_Final_Purchase_Mismatch') IS NULL
    ALTER TABLE dbo.BuySell_RelatedWorksheets_Cietrade ADD
        IC_Sale_Final_Purchase_Mismatch BIT NOT NULL
            CONSTRAINT DF_BuySell_RelWS_AmtMismatch DEFAULT (0);
GO
