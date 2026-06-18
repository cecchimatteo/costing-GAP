USE [Risk_Management_Copap];
GO
SET ANSI_NULLS ON;
GO
SET QUOTED_IDENTIFIER ON;
GO

CREATE OR ALTER PROCEDURE [dbo].[COPAP_IntercompanyTransactionJournal]
    @ForInterCompanyDept CHAR(2),
    @FromDate            DATE,
    @ToDate              DATE
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    CREATE TABLE #ICJournal(
        Journal CHAR(10),
        InvoiceDt DATE,
        FromCompanyNm VARCHAR(100),
        FromCompanyID CHAR(2),
        TradeType VARCHAR(100),
        ToCompanyNm VARCHAR(100),
        ToCompanyCPID CHAR(12),
        ToBankAccount VARCHAR(100),
        ToBankGLacct CHAR(12),
        WksNo CHAR(12),
        TxType VARCHAR(50),
        OrderNo CHAR(15),
        GLAcct CHAR(12),
        HcTxAmount MONEY
    );

    -- SALES
    INSERT #ICJournal
    SELECT
        'SALES',
        bs.InvoiceDt,
        D.CompanyDesc,
        D.COID,
        bs.TradeType,
        C.CompanyNm,
        C.CPID,
        '',
        '',
        bs.BuySellNo,
        'Inv',
        bs.REFSONo,
        '4000',
        (bs.SalesAmt + bs.SFreightChg)
    FROM cietrade.dbo.BuySell AS bs
    INNER JOIN cietrade.dbo.Counterparty AS C ON bs.CustID = C.CPID
    INNER JOIN cietrade.dbo.CompanyInfo AS D ON bs.COID = D.COID
    WHERE
        bs.InvoiceDt >= @FromDate AND bs.InvoiceDt <= @ToDate
        AND bs.[Status] = 'I'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept);

    -- SALES ADJUSTMENTS
    INSERT #ICJournal
    SELECT
        'SALES',
        G.TradeDt,
        D.CompanyDesc,
        D.COID,
        B.TradeType,
        C.CompanyNm,
        C.CPID,
        '',
        '',
        B.BuySellNo,
        'Adj',
        B.REFSONo,
        G.GLAcct,
        G.Sale
    FROM cietrade.dbo.GPLedger AS G
    INNER JOIN cietrade.dbo.BuySell AS B ON G.BuySellNo = B.BuySellNo
    INNER JOIN cietrade.dbo.Counterparty AS C ON G.AdjCPID = C.CPID
    INNER JOIN cietrade.dbo.CompanyInfo AS D ON B.COID = D.COID
    WHERE
        G.[Source] = 'A' AND G.AdjType = 'S'
        AND G.TradeDt >= @FromDate AND G.TradeDt <= @ToDate
        AND G.AdjPosted = 'Y'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR B.COID = @ForInterCompanyDept);

    -- PURCHASES
    INSERT #ICJournal
    SELECT
        'PURCHASES',
        bs.InvoiceDt,
        D.CompanyDesc,
        D.COID,
        bs.TradeType,
        C.CompanyNm,
        C.CPID,
        '',
        '',
        bs.BuySellNo,
        'Pur',
        bs.REFPONo,
        '5000',
        bs.PSupplierCost
    FROM cietrade.dbo.BuySell AS bs
    INNER JOIN cietrade.dbo.Counterparty AS C ON bs.VendorID = C.CPID
    INNER JOIN cietrade.dbo.CompanyInfo AS D ON bs.COID = D.COID
    WHERE
        bs.InvoiceDt >= @FromDate AND bs.InvoiceDt <= @ToDate
        AND bs.[Status] = 'I'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept);

    -- PURCHASE ADJUSTMENTS
    INSERT #ICJournal
    SELECT
        'PURCHASES',
        G.TradeDt,
        D.CompanyDesc,
        D.COID,
        B.TradeType,
        C.CompanyNm,
        C.CPID,
        '',
        '',
        B.BuySellNo,
        'Adj',
        B.REFSONo,
        G.GLAcct,
        G.Cost
    FROM cietrade.dbo.GPLedger AS G
    INNER JOIN cietrade.dbo.BuySell AS B ON G.BuySellNo = B.BuySellNo
    INNER JOIN cietrade.dbo.Counterparty AS C ON G.AdjCPID = C.CPID
    INNER JOIN cietrade.dbo.CompanyInfo AS D ON B.COID = D.COID
    WHERE
        G.[Source] = 'A' AND G.AdjType = 'P'
        AND G.TradeDt >= @FromDate AND G.TradeDt <= @ToDate
        AND G.AdjPosted = 'Y'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR B.COID = @ForInterCompanyDept);

    -- EXPENSES
    INSERT #ICJournal
    SELECT
        'PURCHASES',
        bs.InvoiceDt,
        D.CompanyDesc,
        D.COID,
        bs.TradeType,
        C.CompanyNm,
        C.CPID,
        '',
        '',
        bs.BuySellNo,
        'Exp',
        '',
        wd.GLAcct,
        wd.Cost
    FROM cietrade.dbo.BuySell AS bs
    INNER JOIN cietrade.dbo.WKSDELIVERY AS wd ON bs.BuySellNo = wd.BuySellNo
    INNER JOIN cietrade.dbo.Counterparty AS C ON wd.VendorID = C.CPID
    INNER JOIN cietrade.dbo.CompanyInfo AS D ON bs.COID = D.COID
    WHERE
        bs.InvoiceDt >= @FromDate AND bs.InvoiceDt <= @ToDate
        AND bs.[Status] = 'I'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept);

    -- RECEIPTS
    INSERT #ICJournal
    SELECT
        'RECEIPTS',
        r.PaymentDt,
        D.CompanyDesc,
        D.COID,
        bs.TradeType,
        C.CompanyNm,
        C.CPID,
        ga.[Name],
        r.GLAcct,
        bs.BuySellNo,
        'Cash',
        '',
        ga.GLAcct,
        r.Amount
    FROM cietrade.dbo.Receipt AS r
    INNER JOIN cietrade.dbo.BuySell AS bs ON r.BuySellNo = bs.BuySellNo
    INNER JOIN cietrade.dbo.CompanyInfo AS D ON bs.COID = D.COID
    INNER JOIN cietrade.dbo.Counterparty AS C ON bs.CustID = C.CPID
    INNER JOIN cietrade.dbo.GLAccount AS ga ON r.GLAcct = ga.GLAcct
    WHERE
        r.PaymentDt >= @FromDate AND r.PaymentDt <= @ToDate
        AND r.PostingType = 'CRE'
        AND (r.CheckNo = 'INTERCOADV' OR SUBSTRING(r.CheckNo, 1, 6) = 'INTADV')
        AND bs.[Status] = 'I'
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept)
        AND r.GLAcct IN ('1422', '1423', '1424', '1426');

    UPDATE #ICJournal SET ToCompanyNm = 'COPAP EUROPE - USD', ToCompanyCPID = '' WHERE ToBankGLAcct = '1442';
    UPDATE #ICJournal SET ToCompanyNm = 'COPAP TRADING INC', ToCompanyCPID = '' WHERE ToBankGLAcct = '1424';
    UPDATE #ICJournal SET ToCompanyNm = 'SIGMA TRADE FINANCE INC', ToCompanyCPID = '' WHERE ToBankGLAcct = '1426';
    UPDATE #ICJournal SET ToCompanyNm = 'COPAP INC USD', ToCompanyCPID = '' WHERE ToBankGLAcct = '1423';

    /*
    1442=EUR
    1423=INC
    1424=TRADING
    1426=SIGMA
    */

    SELECT
        j.ToCompanyNm AS [INTER-COMPANY],
        j.Journal AS JOURNAL,
        j.InvoiceDt AS [POST DATE],
        j.WksNo AS [WKS#],
        j.OrderNo AS [ORDER#],
        j.TxType AS [TX-TYPE],
        j.FromCompanyNm AS [VENDOR],
        j.FromCompanyID AS [VENDOR ID],
        j.ToCompanyNm AS [CUSTOMER],
        j.ToCompanyCPID AS [CUSTOMER ID],
        BuyRep.[Name] AS [BUYER ID],
        SellRep.[Name] AS [SELLER ID],
        DBAAddress.CoName AS [DBA Co],
        COALESCE(tt.CanonicalTradeType, j.TradeType) AS [TRADE-TYPE],
        j.ToBankAccount AS [BANK AC],
        j.GLAcct AS [G/L ACCT],
        j.HcTxAmount AS [AMOUNT USD]
    FROM #ICJournal AS j
    LEFT JOIN cietrade.dbo.BuySell AS bs ON bs.BuySellNo = j.WksNo
    LEFT JOIN cietrade.dbo.Referrer AS BuyRep ON bs.ReferrerNo1 = BuyRep.ReferrerNo
    LEFT JOIN cietrade.dbo.Referrer AS SellRep ON bs.ReferrerNo2 = SellRep.ReferrerNo
    LEFT JOIN cietrade.dbo.DBAAddress ON bs.DBAAddrID = DBAAddress.CoAddrID
    /* CAC display rollup (e.g. AEM Trade / CNergiz -> PVC). Keeps the IC journal
       trade-type aligned with the ledger summary — see sql/CAC_TradeType_Alias.sql. */
    LEFT JOIN dbo.CAC_TradeType_Alias AS tt WITH (NOLOCK)
        ON tt.RawTradeType = j.TradeType
    ORDER BY j.ToCompanyNm, j.Journal, j.InvoiceDt DESC;
END;
GO
