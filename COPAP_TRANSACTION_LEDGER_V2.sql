USE [Risk_Management_Copap];
GO
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [dbo].[COPAP_TRANSACTION_LEDGER_V2] 
    @FromDate DATE, 
    @ToDate   DATE,
    @WksNo    CHAR(12) = '' 
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    CREATE TABLE #JOURNAL(
        TranID INT IDENTITY(10000,1),			
        TranType CHAR(15),
        WksNo CHAR(12),
        TradeType CHAR(50),
        DeptNm CHAR(50),
        OrderNo CHAR(15),
        PostingDate DATE,
        ReferenceDate DATE,
        Customer VARCHAR(100),
        CustomerID VARCHAR(100),
        Vendor VARCHAR(100),
        VendorID VARCHAR(100),
        DBAcct CHAR(15),
        CRAcct CHAR(15),
        DbCr CHAR(2),
        GLAcct  CHAR(15),
        HcAmount MONEY,
        CurrencyCd CHAR(3),
        FxAmount MONEY,
        FxRate DECIMAL(22,8),
        ReferenceNo VARCHAR(50),
        SellerID VARCHAR(50),
        BuyerID VARCHAR(50),
        GroupNm VARCHAR(50),
        TxIsNeg BIT,
        TxID INT,
        TxSeq INT,
        IsInterCompany CHAR(1) DEFAULT '',
        IsInvExp SMALLINT,
        IsOffsetTX BIT,
        IsReversed BIT,
        /* 1 = intercompany per COPAP_IntercompanyTransactionJournal rules — exclude from consolidated / delete duplicate */
        IntercompanyElimination BIT NOT NULL DEFAULT (0)
    );

    -------------------------------------------------------------------------
    -- SALES 
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'SALES',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFSONo,
        bs.InvoiceDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        '1200', -- A/R	
        '4000', -- Sales
        bs.SalesAmt,
        bs.CurrencyCd,
        bs.FxInvoiceAmt,
        CASE WHEN cust.IsInterCompany = 1 THEN bs.RelNo ELSE '' END,
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN bs.SalesAmt < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.BuySell      AS bs   WITH (NOLOCK)
    INNER JOIN cietrade.dbo.companyinfo  AS ci   WITH (NOLOCK) ON bs.COID   = ci.COID
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID
    LEFT  JOIN cietrade.dbo.DbaAddress    AS da   WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID
    WHERE 
        bs.[Status] = 'I' 
        AND bs.CustID <> '(INV)'		
        AND bs.SalesAmt <> 0 
        AND bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate;

    -------------------------------------------------------------------------
    -- SALES CHARGEBACKS
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IsOffsetTX,IntercompanyElimination)
    SELECT 
        'SALES-CHGBK',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFSONo,
        bs.InvoiceDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        '1200', -- A/R	
        '4000', -- Sales
        wd.ChgToCustAmt,
        bs.CurrencyCd,
        wd.FxAmountCust,
        CASE WHEN cust.IsInterCompany = 1 THEN bs.RelNo ELSE '' END,
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN wd.ChgToCustAmt < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN UPPER(bs.VendorID) = '(OTHER)' AND wd.Invoicedesc = 'OFFSET' THEN -1 ELSE 0 END,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.WKSDELIVERY AS wd
    INNER JOIN cietrade.dbo.BuySell      AS bs   WITH (NOLOCK) ON wd.Buysellno = bs.Buysellno 
    INNER JOIN cietrade.dbo.companyinfo  AS ci   WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID		
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da   WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID		
    WHERE 
        bs.[Status] = 'I' 
        AND bs.CustID <> '(INV)' 
        AND bs.CustID <> '{C}'         		
        AND wd.ChgToCustAmt <> 0 
        AND bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate;

    UPDATE #JOURNAL 
        SET CRAcct = '9999' 
    WHERE COALESCE(IsOffsetTx,0) = 1 
      AND TranType = 'SALES-CHGBK';

    -------------------------------------------------------------------------
    -- SALES ADJUSTMENTS
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'SALES-ADJ',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFSONo,
        gl.TradeDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        '1200',              -- A/R	
        gl.GLAcct,           -- Sales
        gl.Sale,
        gl.AdjCurrencyCd,
        gl.AdjFxAmount,
        CASE WHEN cust.IsInterCompany = 1 THEN bs.RelNo ELSE '' END,
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN gl.Sale < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.GPLedger AS gl
    INNER JOIN cietrade.dbo.BuySell      AS bs   WITH (NOLOCK) ON gl.BuySellno = bs.BuySellNo 
    INNER JOIN cietrade.dbo.companyinfo  AS ci   WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON gl.AdjCPID = cust.CPID	
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID		
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da   WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID	
    WHERE gl.AdjType = 'S' 
      AND gl.TradeDt >= @FromDate 
      AND gl.TradeDt <= @ToDate 
      AND (gl.Source <> 'D' AND gl.Source <> 'F' AND gl.Source <> 'N') 
      AND gl.GrossProfit <> 0 
      AND gl.AdjPosted = 'Y';

    -------------------------------------------------------------------------
    -- SALES TAXES
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'SALES-TAX',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFSONo,
        bs.InvoiceDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        '1200',              -- A/R	
        st.SalesTaxAcct,
        wst.TaxAmount,
        bs.CurrencyCd,
        wst.FXTaxAmount,
        CASE WHEN cust.IsInterCompany = 1 THEN bs.RelNo ELSE '' END,
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN bs.SalesTaxAmt < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.BuySell      AS bs  WITH (NOLOCK)	
    INNER JOIN cietrade.dbo.companyinfo  AS ci  WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID		
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.wksSalesTax  AS wst WITH (NOLOCK) ON wst.BuySellNo = bs.BuySellNo
    LEFT  JOIN cietrade.dbo.SalesTax     AS st  WITH (NOLOCK) ON st.SalesTaxID = wst.SalesTaxID		
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da  WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID	    		
    WHERE 
        bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate 
        AND (bs.CustID <> '(INV)' AND bs.CustID <> '{C}' AND bs.CustID <> '(PLANT)')
        AND wst.Source = 'B'
        AND bs.[Status] = 'I' 
        AND COALESCE(bs.IsAgency,0) <> 1
        AND bs.SalesTaxAmt <> 0;

    -------------------------------------------------------------------------
    -- SALES TAX ADJUSTMENT
    -------------------------------------------------------------------------
    INSERT #Journal(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'SALES-TAX-ADJ',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFSONo,
        gl.TradeDt,	
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        '1200',              -- A/R	
        st.SalesTaxAcct,
        wst.TaxAmount,		
        gl.AdjCurrencyCd,
        wst.FXTaxAmount,			
        CASE WHEN cust.IsInterCompany = 1 THEN bs.RelNo ELSE '' END,
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN wst.TaxAmount < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.GPLedger AS gl WITH (NOLOCK)
    INNER JOIN cietrade.dbo.BuySell      AS bs  WITH (NOLOCK) ON gl.BuySellno = bs.BuySellNo 
    INNER JOIN cietrade.dbo.companyinfo  AS ci  WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID		
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.wksSalesTax  AS wst WITH (NOLOCK) ON wst.LedgerID = gl.LedgerID		
    LEFT  JOIN cietrade.dbo.SalesTax     AS st  WITH (NOLOCK) ON st.SalesTaxID = wst.SalesTaxID		
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da  WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID	    
    WHERE gl.AdjType = 'S' 
      AND gl.AdjSalesTaxAmt <> 0 
      AND gl.TradeDt >= @FromDate 
      AND gl.TradeDt <= @ToDate 		
      AND (gl.[Source] <> 'D' AND gl.[Source] <> 'F' AND gl.[Source] <> 'N') 
      AND gl.AdjPosted = 'Y';

    -------------------------------------------------------------------------
    -- PURCHASES
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IsReversed,IntercompanyElimination)
    SELECT 
        'PURCHASE',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFPONo,
        bs.InvoiceDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        COALESCE(p.GLAcct,''), -- Purchases 
        '2110',                -- A/P			
        p.Amount,
        bs.PCurrencyCd,
        p.FXAmount,
        '',
        bs.ReferrerNo1,
        bs.ReferrerNo1,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN p.Amount < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        p.Reversed,
        CASE WHEN COALESCE(vend.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.payables AS p
    INNER JOIN cietrade.dbo.BuySell      AS bs  WITH (NOLOCK) ON p.buysellno = bs.buysellno
    INNER JOIN cietrade.dbo.companyinfo  AS ci  WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID		
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da  WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID	
    LEFT  JOIN cietrade.dbo.GLAccount    AS gla WITH (NOLOCK) ON p.glacct = gla.glacct  
    WHERE 
        p.ItemIDSource = 'S' 
        AND bs.[Status] = 'I'         
        AND bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate
        AND bs.CustID <> '(INV)'		
        AND bs.VendorID <> '(INV)'			
        AND p.Amount <> 0;

    -------------------------------------------------------------------------
    -- INVENTORY PURCHASES
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'INVENTORY-BUY',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFPONo,
        bs.InvoiceDt,
        bs.OrderDt,
        '',
        '',
        vend.CompanyNm,
        vend.BWVendorNo,
        '1300',  -- Inventory		
        '2110',  -- A/P
        p.Amount,
        bs.PCurrencyCd,
        p.FXAmount,
        '',
        bs.ReferrerNo1,
        bs.ReferrerNo1,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN bs.PSupplierCost < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(vend.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.BuySell  AS bs  WITH (NOLOCK)		
    INNER JOIN cietrade.dbo.payables AS p ON p.buysellno = bs.buysellno
    INNER JOIN cietrade.dbo.companyinfo  AS ci WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da   WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID		
    WHERE 
        p.ItemIDSource = 'S' 
        AND bs.[Status] = 'I' 
        AND bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate
        AND bs.CustID = '(INV)'
        AND p.Amount <> 0;

    -------------------------------------------------------------------------
    -- INVENTORY SALE (COGS)
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'INVENTORY-COGS',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFPONo,
        bs.InvoiceDt,
        bs.OrderDt,
        cust.CompanyNm,
        '',
        '',
        '',
        '5000', -- expenses
        '1300', -- inventory		
        bs.PSupplierCost,
        bs.PCurrencyCd,
        bs.FxSupplierCost,
        '',
        bs.ReferrerNo1,
        bs.ReferrerNo1,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN bs.PSupplierCost < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.BuySell      AS bs  WITH (NOLOCK)		
    INNER JOIN cietrade.dbo.companyinfo  AS ci  WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da  WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID		
    WHERE 
        bs.[Status] = 'I' 
        AND bs.VendorID = '(INV)'		
        AND bs.PSupplierCost <> 0 
        AND bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate;

    -------------------------------------------------------------------------
    -- EXPENSES (Vendor from WKSDELIVERY.VendorID)
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IsInvExp,GLAcct,IsOffsetTX,IntercompanyElimination)
    SELECT 
        CASE WHEN (bs.custID = '(INV)' OR bs.custID = '{C}') THEN 'INVENTORY-BUY' ELSE 'EXPENSE' END,
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        CASE WHEN bs.custID = '(INV)' THEN bs.RefPONO ELSE '' END, 
        bs.InvoiceDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        CASE WHEN (bs.custID = '(INV)' OR bs.custID = '{C}') THEN '1300' ELSE wd.GLAcct END,
        '2110',				-- Accrued Payables
        wd.Cost,
        wd.CurrencyCd,
        wd.FxAmount,
        '',
        bs.ReferrerNo1,
        bs.ReferrerNo1,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN wd.Cost < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN (bs.custID = '(INV)' OR bs.custID = '{C}') THEN 1 ELSE 0 END,
        wd.GLAcct,
        CASE WHEN UPPER(bs.VendorID) = '(OTHER)' AND wd.Invoicedesc = 'OFFSET' THEN -1 ELSE 0 END,
        CASE WHEN COALESCE(vend.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.WKSDELIVERY AS wd
    INNER JOIN cietrade.dbo.BuySell      AS bs   WITH (NOLOCK) ON wd.Buysellno = bs.Buysellno 
    INNER JOIN cietrade.dbo.companyinfo  AS ci   WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID		
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON wd.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da   WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID			
    WHERE 
        bs.[Status] = 'I' 				
        AND wd.Cost <> 0 
        AND bs.InvoiceDt >= @FromDate 
        AND bs.InvoiceDt <= @ToDate;

    -------------------------------------------------------------------------
    -- INVENTORY PURCHASE EXPENSE OFFSET TRANSACTION
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IsInvExp,GLAcct,IntercompanyElimination)
    SELECT 
        'EXPENSE',
        WksNo,
        TradeType,
        DeptNm,
        '',
        PostingDate,
        ReferenceDate,
        Customer,
        CustomerID,
        Vendor,
        VendorID,
        DBAcct,
        CRAcct,
        HcAmount,
        CurrencyCd,
        FxAmount,
        ReferenceNo,
        SellerID,
        BuyerID,
        GroupNm,
        TxIsNeg,
        TxSeq,
        IsInterCompany,
        2,
        GLAcct,
        IntercompanyElimination
    FROM #JOURNAL 
    WHERE ISNULL(IsInvExp,0) = 1;

    UPDATE #JOURNAL 
        SET DBAcct = GLAcct, CRAcct = '5000' 
    WHERE IsInvExp = 2;

    -------------------------------------------------------------------------
    -- PURCHASE ADJUSTMENTS
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'PURCHASE-ADJ',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        bs.REFSONo,
        gl.TradeDt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        gl.GLAcct,        -- Expense		
        '2110',           -- A/P		
        gl.Cost,
        gl.AdjCurrencyCd,
        gl.AdjFxAmount,
        CASE WHEN cust.IsInterCompany = 1 THEN bs.RelNo ELSE '' END,
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN gl.Cost < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(vend.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.GPLedger AS gl WITH (NOLOCK)
    INNER JOIN cietrade.dbo.BuySell      AS bs  WITH (NOLOCK) ON gl.BuySellno = bs.BuySellNo 
    INNER JOIN cietrade.dbo.companyinfo  AS ci  WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON gl.AdjCPID = vend.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da  WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID			
    WHERE gl.AdjType = 'P' 
      AND gl.TradeDt >= @FromDate 
      AND gl.TradeDt <= @ToDate 
      AND (gl.Source <> 'D' AND gl.Source <> 'F' AND gl.Source <> 'N') 
      AND gl.GrossProfit <> 0 
      AND gl.AdjPosted = 'Y';

    -------------------------------------------------------------------------
    -- TAXES PAID
    -------------------------------------------------------------------------
    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxSeq,IsInterCompany,IntercompanyElimination)
    SELECT 
        'TAXES-PAID',
        bs.BuySellNo,
        bs.TradeType,
        ci.CompanyDesc,
        '',
        p.rcvdt,
        bs.OrderDt,
        cust.CompanyNm,
        cust.CPID,
        vend.CompanyNm,
        vend.BWVendorNo,
        st.PurchTaxAcct,
        '2110',
        pst.TaxAmount,
        p.CurrencyCd,
        pst.FxTaxAmount,
        '', 
        bs.ReferrerNo1,
        bs.ReferrerNo2,
        ci.CompanyDesc AS GroupNm,
        CASE WHEN pst.TaxAmount < 0 THEN 1 ELSE 0 END,
        1,
        CASE WHEN cust.IsInterCompany = 1 OR vend.IsInterCompany = 1 THEN 'Y' ELSE 'N' END,
        CASE WHEN COALESCE(vend.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.payables        AS p
    INNER JOIN cietrade.dbo.BuySell   AS bs  WITH (NOLOCK) ON p.buysellno = bs.buysellno
    INNER JOIN cietrade.dbo.PayablesSalesTax AS pst WITH (NOLOCK) ON pst.PayableID = p.PayableID
    INNER JOIN cietrade.dbo.SALESTAX  AS st  WITH (NOLOCK) ON pst.SalesTaxID = st.SalesTaxID
    INNER JOIN cietrade.dbo.companyinfo  AS ci  WITH (NOLOCK) ON bs.COID = ci.COID			
    INNER JOIN cietrade.dbo.counterparty AS cust WITH (NOLOCK) ON bs.CustID = cust.CPID		
    INNER JOIN cietrade.dbo.counterparty AS vend WITH (NOLOCK) ON bs.VendorID = vend.CPID	
    LEFT  JOIN cietrade.dbo.DbaAddress   AS da  WITH (NOLOCK) ON bs.DBAAddrID = da.COAddrID		
    WHERE 
        p.InvoiceDt >= @FromDate 
        AND p.InvoiceDt <= @ToDate  
        AND pst.TaxAmount <> 0;

    -------------------------------------------------------------------------
    -- POST-PROCESSING
    -------------------------------------------------------------------------
    UPDATE j
    SET Customer = cp.CompanyNm		
    FROM #JOURNAL AS j
    INNER JOIN cietrade.dbo.BuySell      AS bs ON j.WksNo = bs.BuySellNo 
    INNER JOIN cietrade.dbo.Counterparty AS cp ON bs.CustID = cp.CPID
    WHERE j.Customer = '' 
      AND j.TranType IN ('SALES','SALES-CHGBK','INVENTORY-SELL');

    UPDATE #JOURNAL SET TxID = TranID;

    INSERT #JOURNAL(TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
                    Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
                    CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
                    TxIsNeg,TxID,TxSeq,IsInterCompany,IsReversed,IntercompanyElimination) 
    SELECT TranType,WksNo,TradeType,DeptNm,OrderNo,PostingDate,ReferenceDate,
           Customer,CustomerID,Vendor,VendorID,DBAcct,CRAcct,HcAmount,
           CurrencyCd,FxAmount,ReferenceNo,SellerID,BuyerID,GroupNm,
           TxIsNeg,TxID,2,IsInterCompany,IsReversed,IntercompanyElimination
    FROM #JOURNAL;

    UPDATE #JOURNAL 
        SET CRAcct = '' 
    WHERE TranType IN('SALES','SALES-TAX','SALES-ADJ','SALES-TAX-ADJ','SALES-CHGBK') 
      AND TxIsNeg = 0 AND TxSeq = 1;   

    UPDATE #JOURNAL 
        SET DbAcct = '' 
    WHERE TranType IN('SALES','SALES-TAX','SALES-ADJ','SALES-TAX-ADJ','SALES-CHGBK') 
      AND TxIsNeg = 0 AND TxSeq = 2;   

    UPDATE #JOURNAL 
        SET DbAcct = CRAcct, CRAcct = '', HCAmount = ABS(HCAmount), FxAmount = ABS(FxAmount) 
    WHERE TranType IN('SALES','SALES-TAX','SALES-ADJ','SALES-TAX-ADJ','SALES-CHGBK') 
      AND TxIsNeg = 1 AND TxSeq = 1;   

    UPDATE #JOURNAL 
        SET CRAcct = DbAcct, DbAcct = '', HCAmount = ABS(HCAmount), FxAmount = ABS(FxAmount) 
    WHERE TranType IN('SALES','SALES-TAX','SALES-ADJ','SALES-TAX-ADJ','SALES-CHGBK') 
      AND TxIsNeg = 1 AND TxSeq = 2;   

    UPDATE #JOURNAL 
        SET CRAcct = '' 
    WHERE TranType IN('PURCHASE','PURCHASE-ADJ','EXPENSE','INVENTORY-BUY','INVENTORY-COGS','TAXES-PAID')  
      AND TxIsNeg = 0 AND TxSeq = 1;   

    UPDATE #JOURNAL 
        SET DbAcct = '' 
    WHERE TranType IN('PURCHASE','PURCHASE-ADJ','EXPENSE','INVENTORY-BUY','INVENTORY-COGS','TAXES-PAID')  
      AND TxIsNeg = 0 AND TxSeq = 2;   

    UPDATE #JOURNAL 
        SET DbAcct = CRAcct, CRAcct = '', HCAmount = ABS(HcAmount), FxAmount = ABS(FxAmount) 
    WHERE TranType IN('PURCHASE','PURCHASE-ADJ','EXPENSE','INVENTORY-BUY','INVENTORY-COGS','TAXES-PAID') 
      AND TxIsNeg = 1 AND TxSeq = 1;   

    UPDATE #JOURNAL 
        SET CRAcct = DbAcct, DbAcct = '', HCAmount = ABS(HcAmount), FxAmount = ABS(FxAmount) 
    WHERE TranType IN('PURCHASE','PURCHASE-ADJ','EXPENSE','INVENTORY-BUY','INVENTORY-COGS','TAXES-PAID') 
      AND TxIsNeg = 1 AND TxSeq = 2;   

    UPDATE #JOURNAL 
        SET GlAcct = DBAcct, DbCr = 'DB' 
    WHERE ISNULL(CRAcct,'') = '';

    UPDATE #JOURNAL 
        SET GlAcct = CRAcct, DbCr = 'CR' 
    WHERE ISNULL(DBAcct,'') = '';

    UPDATE #JOURNAL 
        SET HcAmount = HcAmount * -1, FxAmount = FxAmount * -1 
    WHERE DBCR = 'CR';

    UPDATE #JOURNAL 
        SET FxRate = HcAmount / FxAmount 
    WHERE CurrencyCd <> 'USD' 
      AND FxAmount <> 0; 

    UPDATE #JOURNAL 
        SET FxRate = 1.00 
    WHERE FxRate IS NULL;

    UPDATE #JOURNAL 
        SET Customer = 'CONVERTING', CustomerID = '(CNV)' 
    WHERE Customer = '{Converting)';

    UPDATE #JOURNAL 
        SET Customer = 'INVENTORY' 
    WHERE Customer = '(Inventory)';

    IF @WksNo <> '' 
        DELETE FROM #JOURNAL  
        WHERE WksNo <> @WksNo; 

    SELECT j.TranType, j.WksNo, bs_inv.InvoiceDt AS InvoiceDt,
           COALESCE(tt.CanonicalTradeType, j.TradeType) AS TradeType,
           j.DeptNm, j.OrderNo, j.PostingDate, j.ReferenceDate,
           j.Customer, j.CustomerID, j.Vendor, j.VendorID, j.GLAcct, j.HcAmount, j.CurrencyCd,
           j.FxRate, j.FxAmount, j.ReferenceNo, j.SellerID, j.BuyerID, j.GroupNm AS FinalCompanyNm, j.TxID,
           j.IsInterCompany, j.IsOffsetTX, ISNULL(j.IsReversed,0) AS IsReversed,
           j.IntercompanyElimination,
           glm.[Description] AS [Description],
           glm.StatementType AS StatementType,
           glm.ProfitabilityComponent AS ProfitabilityComponent
    FROM #JOURNAL AS j
    LEFT JOIN cietrade.dbo.BuySell AS bs_inv WITH (NOLOCK)
        ON LTRIM(RTRIM(bs_inv.BuySellNo)) = LTRIM(RTRIM(j.WksNo))
    LEFT JOIN dbo.GL_Account_Profitability_Map AS glm
        ON glm.GLAccount = LTRIM(RTRIM(j.GLAcct))
    /* CAC display rollup (e.g. AEM Trade / CNergiz -> PVC). Single point of
       contact for all downstream CAC consumers — see sql/CAC_TradeType_Alias.sql. */
    LEFT JOIN dbo.CAC_TradeType_Alias AS tt WITH (NOLOCK)
        ON tt.RawTradeType = j.TradeType
    WHERE @WksNo = '' OR (@WksNo <> '' AND @WksNo = j.WksNo)
    ORDER BY j.TranType DESC, j.WksNo, j.TxID, j.TxSeq;
END;
GO

