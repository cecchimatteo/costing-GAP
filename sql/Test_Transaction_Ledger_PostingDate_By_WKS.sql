/*
  Diagnostic: posting dates for the transaction / entry ledger (COPAP_TRANSACTION_LEDGER_V2)
  Example worksheet: 44741

  TWO PURCHASE-RELATED PATHS (easy to confuse):
    1) TranType PURCHASE — row from Payables (ItemIDSource = 'S')
         PostingDate in #JOURNAL = BuySell.InvoiceDt (see COPAP_TRANSACTION_LEDGER_V2.sql ~302)
         Date filter on insert: BuySell.InvoiceDt BETWEEN @FromDate AND @ToDate

    2) TranType PURCHASE-ADJ — row from GPLedger (AdjType = 'P', AdjPosted = 'Y', …)
         PostingDate = GPLedger.TradeDt (~527)
         Date filter: gl.TradeDt BETWEEN @FromDate AND @ToDate

  So: a 6200 / $3,974.85 line dated 2026-03-27 is usually (2), not the Payables PURCHASE row (1).
  The Payables script column “BuySell_InvoiceDt_PostingDate_if_TranType_PURCHASE” applies ONLY to (1).

  Other PostingDate sources:
    - BuySell.InvoiceDt → SALES, SALES-CHGBK, SALES-TAX, INVENTORY-*, EXPENSE (WKSDELIVERY)
    - GPLedger.TradeDt → SALES-ADJ, SALES-TAX-ADJ, PURCHASE-ADJ
    - Payables.rcvdt → TAXES-PAID only

  End of file: PayableID 861834 reconciliation queries.

  Adjust ledger DB name, @WksNo, @FromDate / @ToDate as needed.
*/
USE [Risk_Management_Copap];  -- change to your ledger database where COPAP_TRANSACTION_LEDGER_V2 lives
GO

DECLARE @WksNo    VARCHAR(24) = '44741';
DECLARE @FromDate DATE        = '2000-01-01';
DECLARE @ToDate   DATE        = '2099-12-31';

/* ------------------------------------------------------------------ */
/* 1) Ledger output: what the report shows as PostingDate             */
/* ------------------------------------------------------------------ */
EXEC dbo.COPAP_TRANSACTION_LEDGER_V2 @FromDate = @FromDate, @ToDate = @ToDate, @WksNo = @WksNo;
GO

USE [cietrade];
GO

DECLARE @WksNo VARCHAR(24) = '44741';

/* ------------------------------------------------------------------ */
/* 2) BuySell — primary invoice/order dates (used for most lines)       */
/* ------------------------------------------------------------------ */
SELECT
    Section       = N'BuySell',
    bs.BuySellNo,
    bs.Status,
    bs.InvoiceDt  AS InvoiceDt_PostingDate_for_most_TranTypes,
    bs.OrderDt    AS ReferenceDate_in_ledger,
    bs.SalesAmt,
    bs.PSupplierCost,
    bs.CustID,
    bs.VendorID
FROM dbo.BuySell AS bs WITH (NOLOCK)
WHERE LTRIM(RTRIM(CAST(bs.BuySellNo AS VARCHAR(32)))) = LTRIM(RTRIM(@WksNo));

/* ------------------------------------------------------------------ */
/* 3) WKSDELIVERY — expense / chargeback source (PostingDate = bs.InvoiceDt in proc) */
/* ------------------------------------------------------------------ */
SELECT
    Section     = N'WKSDELIVERY',
    wd.BuySellNo,
    wd.VendorID AS DeliveryVendorID,
    wd.Cost,
    wd.ChgToCustAmt,
    wd.GLAcct,
    wd.Invoicedesc,
    bs.InvoiceDt AS BuySell_InvoiceDt_used_as_PostingDate_EXPENSE,
    bs.OrderDt   AS BuySell_OrderDt_ReferenceDate
FROM dbo.WKSDELIVERY AS wd WITH (NOLOCK)
INNER JOIN dbo.BuySell AS bs WITH (NOLOCK)
    ON wd.BuySellNo = bs.BuySellNo
WHERE LTRIM(RTRIM(CAST(wd.BuySellNo AS VARCHAR(32)))) = LTRIM(RTRIM(@WksNo));

/* ------------------------------------------------------------------ */
/* 4) Payables — purchases / AP; ledger uses bs.InvoiceDt as PostingDate for PURCHASE */
/*    (tax-paid lines use p.rcvdt as PostingDate)                      */
/* ------------------------------------------------------------------ */
SELECT
    Section        = N'Payables',
    p.PayableID,
    p.BuySellNo,
    p.ItemIDSource,
    p.GLAcct,
    p.Amount,
    p.InvoiceDt    AS Payables_InvoiceDt_on_AP_line,
    p.rcvdt        AS Payables_rcvdt_PostingDate_for_TAXES_PAID_only,
    p.CurrencyCd,
    p.Reversed,
    bs.InvoiceDt   AS BuySell_InvoiceDt_PostingDate_if_TranType_PURCHASE,
    Qualifies_PURCHASE_branch = CASE
        WHEN p.ItemIDSource = 'S' AND bs.Status = 'I' AND bs.CustID <> '(INV)' AND bs.VendorID <> '(INV)' AND p.Amount <> 0
        THEN N'Yes — ledger PostingDate = BuySell.InvoiceDt (last column)'
        ELSE N'No — this row is not inserted as PURCHASE (check ItemIDSource, Status, Cust/Vendor)'
    END
FROM dbo.Payables AS p WITH (NOLOCK)
INNER JOIN dbo.BuySell AS bs WITH (NOLOCK)
    ON p.BuySellNo = bs.BuySellNo
WHERE LTRIM(RTRIM(CAST(p.BuySellNo AS VARCHAR(32)))) = LTRIM(RTRIM(@WksNo))
ORDER BY p.PayableID;

/* Payables purchase tax (TAXES-PAID branch joins PayablesSalesTax) */
SELECT
    Section     = N'Payables + PayablesSalesTax (TAXES-PAID source)',
    p.PayableID,
    p.BuySellNo,
    p.InvoiceDt,
    p.rcvdt       AS PostingDate_in_ledger_for_this_TranType,
    pst.TaxAmount,
    pst.FxTaxAmount,
    st.PurchTaxAcct
FROM dbo.Payables AS p WITH (NOLOCK)
INNER JOIN dbo.PayablesSalesTax AS pst WITH (NOLOCK)
    ON pst.PayableID = p.PayableID
INNER JOIN dbo.SalesTax AS st WITH (NOLOCK)
    ON pst.SalesTaxID = st.SalesTaxID
INNER JOIN dbo.BuySell AS bs WITH (NOLOCK)
    ON p.BuySellNo = bs.BuySellNo
WHERE LTRIM(RTRIM(CAST(p.BuySellNo AS VARCHAR(32)))) = LTRIM(RTRIM(@WksNo))
  AND pst.TaxAmount <> 0;

/* ------------------------------------------------------------------ */
/* 5) GPLedger — adjustments (PostingDate = gl.TradeDt in proc)         */
/* ------------------------------------------------------------------ */
SELECT
    Section      = N'GPLedger — sales / purchase / tax adjustments',
    gl.LedgerID,
    gl.BuySellNo,
    gl.AdjType,
    gl.TradeDt   AS GPLedger_TradeDt_PostingDate_for_ADJ_rows,
    gl.Source,
    gl.AdjPosted,
    gl.GLAcct,
    gl.Sale,
    gl.Cost,
    gl.AdjSalesTaxAmt,
    gl.GrossProfit,
    gl.AdjCurrencyCd,
    gl.AdjFxAmount
FROM dbo.GPLedger AS gl WITH (NOLOCK)
WHERE LTRIM(RTRIM(CAST(gl.BuySellNo AS VARCHAR(32)))) = LTRIM(RTRIM(@WksNo))
ORDER BY gl.TradeDt, gl.LedgerID;

/* ------------------------------------------------------------------ */
/* 6) Side-by-side: compare one row type examples (run after reviewing above) */
/* ------------------------------------------------------------------ */
/*
   Summary for WKS 44741:
   - If TranType = EXPENSE / INVENTORY-BUY from WKSDELIVERY → PostingDate = BuySell.InvoiceDt
   - If TranType = PURCHASE / INVENTORY-BUY from Payables     → PostingDate = BuySell.InvoiceDt
   - If TranType = PURCHASE-ADJ / SALES-ADJ / SALES-TAX-ADJ   → PostingDate = GPLedger.TradeDt
   - If TranType = TAXES-PAID                                 → PostingDate = Payables.rcvdt
*/

GO
USE [cietrade];
GO

/* ================================================================== */
/* PayableID 861834 — $3,974.85 / GL 6200 / Jan invoice vs Mar posting */
/* ================================================================== */
DECLARE @PayableID INT = 861834;

SELECT
    Section = N'A) Payables row',
    p.PayableID,
    p.BuySellNo,
    p.GLAcct,
    p.Amount,
    p.ItemIDSource,
    p.InvoiceDt AS Payables_InvoiceDt,
    p.rcvdt,
    bs.InvoiceDt AS BuySell_InvoiceDt_if_PURCHASE_line,
    bs.Status,
    bs.CustID,
    bs.VendorID,
    Note = N'If this row is TranType PURCHASE in COPAP, PostingDate = BuySell.InvoiceDt (not 3/27).'
FROM dbo.Payables AS p WITH (NOLOCK)
LEFT JOIN dbo.BuySell AS bs WITH (NOLOCK)
    ON p.BuySellNo = bs.BuySellNo
WHERE p.PayableID = @PayableID;

DECLARE @BS VARCHAR(32) = (
    SELECT TOP (1) LTRIM(RTRIM(CAST(BuySellNo AS VARCHAR(32))))
    FROM dbo.Payables WITH (NOLOCK)
    WHERE PayableID = @PayableID
);

SELECT
    Section = N'B) GPLedger PURCHASE-ADJ (PostingDate in ledger = TradeDt)',
    gl.LedgerID,
    gl.BuySellNo,
    gl.AdjType,
    gl.TradeDt AS COPAP_PostingDate_for_PURCHASE_ADJ,
    gl.GLAcct,
    gl.Cost,
    gl.GrossProfit,
    gl.AdjPosted,
    gl.Source,
    Note = N'Jan entry ledger excludes this row when @ToDate < TradeDt; matches 2026-03-27 story.'
FROM dbo.GPLedger AS gl WITH (NOLOCK)
WHERE @BS IS NOT NULL
  AND LTRIM(RTRIM(CAST(gl.BuySellNo AS VARCHAR(32)))) = @BS
  AND gl.AdjType = 'P'
  AND gl.AdjPosted = 'Y'
  AND (gl.Source <> 'D' AND gl.Source <> 'F' AND gl.Source <> 'N')
  AND gl.GrossProfit <> 0
ORDER BY gl.TradeDt, gl.LedgerID;

SELECT
    Section = N'C) GPLedger same WKS — GL 6200 or ~3974.85',
    gl.LedgerID,
    gl.TradeDt,
    gl.AdjType,
    gl.GLAcct,
    gl.Cost,
    gl.GrossProfit,
    gl.AdjPosted
FROM dbo.GPLedger AS gl WITH (NOLOCK)
WHERE @BS IS NOT NULL
  AND LTRIM(RTRIM(CAST(gl.BuySellNo AS VARCHAR(32)))) = @BS
  AND (
      LTRIM(RTRIM(gl.GLAcct)) = N'6200'
      OR ABS(ISNULL(gl.Cost, 0) - 3974.85) < 0.01
      OR ABS(ISNULL(gl.GrossProfit, 0) - 3974.85) < 0.01
  )
ORDER BY gl.TradeDt, gl.LedgerID;

/*
  D) Compare COPAP output (run on your ledger DB; set BuySellNo from section A):
USE [Risk_Management_Copap];
DECLARE @W VARCHAR(12) = N'_______';  -- BuySellNo for payable 861834
EXEC dbo.COPAP_TRANSACTION_LEDGER_V2 @FromDate='2026-01-01', @ToDate='2026-01-31', @WksNo=@W;
EXEC dbo.COPAP_TRANSACTION_LEDGER_V2 @FromDate='2026-03-01', @ToDate='2026-03-31', @WksNo=@W;
*/

