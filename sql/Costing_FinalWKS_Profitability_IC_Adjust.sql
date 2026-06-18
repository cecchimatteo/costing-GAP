/*
  Final WKS cluster profitability from COPAP_TRANSACTION_LEDGER_V2 (same period as comparison page).

  - Ledger roll-up: Income Statement lines per cluster member (no IntercompanyElimination filter). GL 1061 and 4030
    (adjustments/expenses) are forced into the other bucket when present, even if absent from GL_Account_Profitability_Map.
  - Intercompany amounts: same family as COPAP_IntercompanyTransactionJournal (#ICJournal per WksNo/GL), but Receipt/bank
    interco advances (INTADV / GL 1422–1426) are not loaded into #ICJournal.
    Rows are mapped through GL_Account_Profitability_Map (Income Statement only). Amounts use -HcTxAmount to align
    with ledger amt = -HcAmount. Per worksheet: TotalSales = RawSales + ICSales; TotalPurchase = RawPurchase − ICPurchase;
    other buckets use Raw + IC (ic_amt typically negative for eliminations).
    ICEliminationSales / ICEliminationPurchase store SUM(ic_amt) per worksheet (same sign as −HcTxAmount roll-up).
  - Final row (#AggFinal): SUM of per-member adjusted amounts for each FinalBuySellNo.

  Cluster (#Cluster): union of (Final, self), IC manual links, and Related-worksheet IC rows. The same IC BuySellNo can
  appear in both IC_Link and Related (or twice with different finals); ledger is joined on MemberWksNo only, so duplicate
  (Final, Member) edges for the same member multiply amounts. Mitigation: (1) Related rows are skipped when an IC_Link row
  exists for that BuySellNo (manual link wins). (2) Non-self edges are deduped to one Final per MemberWksNo (prefer edge
  that matches IC_Link).

  Deploy to ledger DB (Risk_Management_Copap). Replaces prior net-of-4000/5000 journal version — drops and recreates cache tables.
*/

USE [Risk_Management_Copap];
GO
SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh;
GO

IF OBJECT_ID(N'dbo.Costing_FinalWKS_Member_Profitability_Cietrade', N'U') IS NOT NULL
    DROP TABLE dbo.Costing_FinalWKS_Member_Profitability_Cietrade;
GO

IF OBJECT_ID(N'dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade', N'U') IS NOT NULL
    DROP TABLE dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade;
GO

CREATE TABLE dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade (
    FinalBuySellNo VARCHAR(24) NOT NULL,
    PeriodFrom     DATE NOT NULL,
    PeriodTo       DATE NOT NULL,
    RefreshedUtc   DATETIME2(3) NOT NULL,
    MemberWksCount INT NOT NULL,
    TradeType      NVARCHAR(100) NULL,
    FinalCompanyNm NVARCHAR(200) NULL,
    TotalSales              DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_TS DEFAULT (0),
    TotalPurchase           DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_TP DEFAULT (0),
    Commission              DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_Com DEFAULT (0),
    CreditInsurance         DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_CI DEFAULT (0),
    OtherAmount             DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_Oth DEFAULT (0),
    LcFees                  DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_LC DEFAULT (0),
    ICEliminationSales      DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_ICETS DEFAULT (0),
    ICEliminationPurchase   DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CAC_ICEPur DEFAULT (0),
    CONSTRAINT PK_Costing_FinalWKS_IC_Adjust PRIMARY KEY (FinalBuySellNo, PeriodFrom, PeriodTo)
);
CREATE INDEX IX_Costing_FinalWKS_IC_Adjust_Period
    ON dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade (PeriodFrom, PeriodTo);
GO

CREATE TABLE dbo.Costing_FinalWKS_Member_Profitability_Cietrade (
    FinalBuySellNo VARCHAR(24) NOT NULL,
    MemberWksNo    VARCHAR(24) NOT NULL,
    PeriodFrom     DATE NOT NULL,
    PeriodTo       DATE NOT NULL,
    TradeType      NVARCHAR(100) NULL,
    CompanyNm      NVARCHAR(200) NULL,
    TotalSales              DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_TS DEFAULT (0),
    TotalPurchase           DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_TP DEFAULT (0),
    Commission              DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_Com DEFAULT (0),
    CreditInsurance         DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_CI DEFAULT (0),
    OtherAmount             DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_Oth DEFAULT (0),
    LcFees                  DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_LC DEFAULT (0),
    ICEliminationSales      DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_ICETS DEFAULT (0),
    ICEliminationPurchase   DECIMAL(19, 4) NOT NULL CONSTRAINT DF_CACm_ICEPur DEFAULT (0),
    CONSTRAINT PK_Costing_FinalWKS_Member PRIMARY KEY (FinalBuySellNo, MemberWksNo, PeriodFrom, PeriodTo)
);
CREATE INDEX IX_Costing_FinalWKS_Member_Period
    ON dbo.Costing_FinalWKS_Member_Profitability_Cietrade (PeriodFrom, PeriodTo);
GO

CREATE PROCEDURE dbo.sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh
    @PeriodFrom DATE,
    @PeriodTo   DATE,
    @ForInterCompanyDept CHAR(2) = N'' /* reserved; not used in ledger roll-up */
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    IF @PeriodFrom IS NULL OR @PeriodTo IS NULL OR @PeriodFrom > @PeriodTo
    BEGIN
        RAISERROR(N'Invalid period: PeriodFrom and PeriodTo required, From <= To.', 16, 1);
        RETURN;
    END;

    DECLARE @Now DATETIME2(3) = SYSUTCDATETIME();

    CREATE TABLE #Ledger (
        TranType               VARCHAR(20) NULL,
        WksNo                  VARCHAR(30) NULL,
        InvoiceDt              DATE NULL,
        TradeType              VARCHAR(100) NULL,
        DeptNm                 VARCHAR(100) NULL,
        OrderNo                VARCHAR(30) NULL,
        PostingDate            DATE NULL,
        ReferenceDate          DATE NULL,
        Customer               VARCHAR(200) NULL,
        CustomerID             VARCHAR(100) NULL,
        Vendor                 VARCHAR(200) NULL,
        VendorID               VARCHAR(100) NULL,
        GLAcct                 VARCHAR(30) NULL,
        HcAmount               MONEY NULL,
        CurrencyCd             CHAR(3) NULL,
        FxRate                 DECIMAL(22, 8) NULL,
        FxAmount               MONEY NULL,
        ReferenceNo            VARCHAR(100) NULL,
        SellerID               VARCHAR(100) NULL,
        BuyerID                VARCHAR(100) NULL,
        FinalCompanyNm         VARCHAR(200) NULL,
        TxID                   INT NULL,
        IsInterCompany         CHAR(1) NULL,
        IsOffsetTX             BIT NULL,
        IsReversed             BIT NULL,
        IntercompanyElimination BIT NULL,
        [Description]          VARCHAR(500) NULL,
        StatementType          VARCHAR(100) NULL,
        ProfitabilityComponent VARCHAR(200) NULL
    );

    INSERT INTO #Ledger
    EXEC dbo.COPAP_TRANSACTION_LEDGER_V2 @FromDate = @PeriodFrom, @ToDate = @PeriodTo, @WksNo = N'';

    IF OBJECT_ID('tempdb..#FinalKeys') IS NOT NULL
        DROP TABLE #FinalKeys;
    CREATE TABLE #FinalKeys (FinalBuySellNo VARCHAR(24) NOT NULL PRIMARY KEY);

    INSERT INTO #FinalKeys (FinalBuySellNo)
    SELECT LTRIM(RTRIM(f.BuySellNo))
    FROM dbo.BuySell_FinalWKS_Cietrade AS f WITH (NOLOCK)
    INNER JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        ON LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(f.BuySellNo))
    WHERE bs.[Status] = N'I'
      AND bs.InvoiceDt >= @PeriodFrom
      AND bs.InvoiceDt <= @PeriodTo
      /* Inventory ('(INV)') worksheets sit in BuySell_FinalWKS_Cietrade so they
         can be picked as a manual IC link target on the Related Worksheet
         Management page. They should only enter the period cache when they
         actually have an IC link pointing at them — otherwise every inventory
         entry in the period would render as a standalone $0 row on the CAC
         page. */
      AND (
            LTRIM(RTRIM(bs.CustID)) <> N'(INV)'
            OR EXISTS (
                SELECT 1
                FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
                WHERE LTRIM(RTRIM(l.FinalBuySellNo)) = LTRIM(RTRIM(f.BuySellNo))
            )
          );

    IF OBJECT_ID('tempdb..#Cluster') IS NOT NULL
        DROP TABLE #Cluster;
    CREATE TABLE #Cluster (
        FinalBuySellNo VARCHAR(24) NOT NULL,
        MemberWksNo    VARCHAR(24) NOT NULL,
        PRIMARY KEY (FinalBuySellNo, MemberWksNo)
    );

    INSERT INTO #Cluster (FinalBuySellNo, MemberWksNo)
    SELECT DISTINCT
        u.FinalBuySellNo,
        u.MemberWksNo
    FROM (
        SELECT fk.FinalBuySellNo AS FinalBuySellNo, fk.FinalBuySellNo AS MemberWksNo
        FROM #FinalKeys AS fk
        UNION ALL
        SELECT LTRIM(RTRIM(l.FinalBuySellNo)), LTRIM(RTRIM(l.ICBuySellNo))
        FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
        INNER JOIN #FinalKeys AS fk2 ON fk2.FinalBuySellNo = LTRIM(RTRIM(l.FinalBuySellNo))
        UNION ALL
        SELECT
            LTRIM(RTRIM(CAST(rw.FinalRelatedWorksheetNumeric AS VARCHAR(24)))),
            LTRIM(RTRIM(rw.BuySellNo))
        FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        WHERE rw.Interco1_Customer = 1
          AND rw.FinalRelatedWorksheetNumeric IS NOT NULL
          /* Bogus RelNo = 0 used to slip through (NOT NULL is true for 0) and
             collapsed every IC worksheet with RelNo='0' onto a fake Final '0'
             on the CAC page (showed up as 'ID 0 / Demurrage' cluster with
             ~20 unrelated members). 0 is not a valid worksheet number. */
          AND rw.FinalRelatedWorksheetNumeric > 0
          /* Manual IC link already defines parent/IC worksheet; Related would duplicate or conflict on Final. */
          AND NOT EXISTS (
              SELECT 1
              FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS lic WITH (NOLOCK)
              WHERE LTRIM(RTRIM(lic.ICBuySellNo)) = LTRIM(RTRIM(rw.BuySellNo))
          )
    ) AS u
    WHERE u.FinalBuySellNo IS NOT NULL
      AND u.MemberWksNo IS NOT NULL
      AND LTRIM(RTRIM(u.FinalBuySellNo)) <> N''
      AND LTRIM(RTRIM(u.MemberWksNo)) <> N''
      /* Numeric-zero / all-zeros BuySellNo ('0', '00', etc.) is the same
         garbage cluster key — accept any alphanumeric ID, exclude only
         the BIGINT-zero case. COALESCE -1 lets non-numeric IDs through. */
      AND COALESCE(TRY_CAST(LTRIM(RTRIM(u.FinalBuySellNo)) AS BIGINT), -1) <> 0
      AND COALESCE(TRY_CAST(LTRIM(RTRIM(u.MemberWksNo)) AS BIGINT), -1) <> 0;

    /*
      One rollup parent per IC member worksheet: if the same MemberWksNo appeared under multiple finals (e.g. Related
      vs link drift), keep a single edge — prefer the pair that matches BuySell_FinalWKS_IC_Link_Cietrade.
    */
    ;WITH DupCluster AS (
        SELECT
            c.FinalBuySellNo,
            c.MemberWksNo,
            ROW_NUMBER() OVER (
                PARTITION BY LTRIM(RTRIM(c.MemberWksNo))
                ORDER BY
                    CASE
                        WHEN EXISTS (
                            SELECT 1
                            FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
                            WHERE LTRIM(RTRIM(l.FinalBuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
                              AND LTRIM(RTRIM(l.ICBuySellNo)) = LTRIM(RTRIM(c.MemberWksNo))
                        ) THEN 0
                        ELSE 1
                    END,
                    LTRIM(RTRIM(c.FinalBuySellNo))
            ) AS rn
        FROM #Cluster AS c
        WHERE LTRIM(RTRIM(c.FinalBuySellNo)) <> LTRIM(RTRIM(c.MemberWksNo))
    )
    DELETE c
    FROM #Cluster AS c
    INNER JOIN DupCluster AS d
        ON LTRIM(RTRIM(c.FinalBuySellNo)) = LTRIM(RTRIM(d.FinalBuySellNo))
       AND LTRIM(RTRIM(c.MemberWksNo)) = LTRIM(RTRIM(d.MemberWksNo))
    WHERE d.rn > 1;

    /*
      If a worksheet has a non-self parent edge, do not also keep it as its own self-final.
      Otherwise the same worksheet is emitted twice in final outputs: once under parent and once standalone.
    */
    ;WITH MembersWithParent AS (
        SELECT DISTINCT LTRIM(RTRIM(c.MemberWksNo)) AS MemberWksNo
        FROM #Cluster AS c
        WHERE LTRIM(RTRIM(c.FinalBuySellNo)) <> LTRIM(RTRIM(c.MemberWksNo))
    )
    DELETE s
    FROM #Cluster AS s
    INNER JOIN MembersWithParent AS p
        ON LTRIM(RTRIM(s.MemberWksNo)) = p.MemberWksNo
    WHERE LTRIM(RTRIM(s.FinalBuySellNo)) = LTRIM(RTRIM(s.MemberWksNo));

    /* Related IC can reference a Final Rel BuySell not present in BuySell_FinalWKS_Cietrade (#FinalKeys seed).
       Add implied finals so adjust + member outputs stay aligned with #Cluster. */
    INSERT INTO #FinalKeys (FinalBuySellNo)
    SELECT DISTINCT LTRIM(RTRIM(c.FinalBuySellNo))
    FROM #Cluster AS c
    WHERE NOT EXISTS (
        SELECT 1
        FROM #FinalKeys AS fk
        WHERE LTRIM(RTRIM(fk.FinalBuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
    );

    /* Remove standalone finals that were demoted to member-only by parent consolidation. */
    DELETE fk
    FROM #FinalKeys AS fk
    WHERE EXISTS (
        SELECT 1
        FROM #Cluster AS c
        WHERE LTRIM(RTRIM(c.MemberWksNo)) = LTRIM(RTRIM(fk.FinalBuySellNo))
          AND LTRIM(RTRIM(c.FinalBuySellNo)) <> LTRIM(RTRIM(c.MemberWksNo))
    );

    /* Same intercompany lines as COPAP_IntercompanyTransactionJournal (per WksNo / GL). */
    IF OBJECT_ID('tempdb..#ICJournal') IS NOT NULL
        DROP TABLE #ICJournal;
    CREATE TABLE #ICJournal (
        Journal        CHAR(10),
        InvoiceDt      DATE,
        FromCompanyNm  VARCHAR(100),
        FromCompanyID  CHAR(2),
        TradeType      VARCHAR(100),
        ToCompanyNm    VARCHAR(100),
        ToCompanyCPID  CHAR(12),
        ToBankAccount  VARCHAR(100),
        ToBankGLacct   CHAR(12),
        WksNo          CHAR(12),
        TxType         VARCHAR(50),
        OrderNo        CHAR(15),
        GLAcct         CHAR(12),
        HcTxAmount     MONEY
    );

    INSERT INTO #ICJournal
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
        bs.InvoiceDt >= @PeriodFrom AND bs.InvoiceDt <= @PeriodTo
        AND bs.[Status] = 'I'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept);

    INSERT INTO #ICJournal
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
        AND G.TradeDt >= @PeriodFrom AND G.TradeDt <= @PeriodTo
        AND G.AdjPosted = 'Y'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR B.COID = @ForInterCompanyDept);

    INSERT INTO #ICJournal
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
        bs.InvoiceDt >= @PeriodFrom AND bs.InvoiceDt <= @PeriodTo
        AND bs.[Status] = 'I'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept);

    INSERT INTO #ICJournal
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
        AND G.TradeDt >= @PeriodFrom AND G.TradeDt <= @PeriodTo
        AND G.AdjPosted = 'Y'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR B.COID = @ForInterCompanyDept);

    INSERT INTO #ICJournal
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
        bs.InvoiceDt >= @PeriodFrom AND bs.InvoiceDt <= @PeriodTo
        AND bs.[Status] = 'I'
        AND COALESCE(C.IsInterCompany, 0) = 1
        AND (@ForInterCompanyDept = '' OR bs.COID = @ForInterCompanyDept);

    /* Receipt / intercompany bank-advance lines (INTADV, GL 1422–1426) intentionally excluded from #ICJournal. */

    IF OBJECT_ID('tempdb..#ICBucketed') IS NOT NULL
        DROP TABLE #ICBucketed;
    SELECT
        LTRIM(RTRIM(j.WksNo)) AS WksNo,
        CASE
            WHEN LTRIM(RTRIM(glm.ProfitabilityComponent)) IN (N'Sales', N'Sales Adjustment') THEN N'total_sales'
            WHEN LTRIM(RTRIM(glm.ProfitabilityComponent)) IN (N'Purchase', N'Purchase Adjustment', N'Demurrage', N'FreightAmount') THEN N'purchase'
            WHEN LTRIM(RTRIM(glm.ProfitabilityComponent)) = N'Commission' THEN N'commission'
            WHEN LTRIM(RTRIM(glm.ProfitabilityComponent)) = N'Credit Insurance' THEN N'credit_insurance'
            WHEN LTRIM(RTRIM(glm.ProfitabilityComponent)) = N'LC Fees' THEN N'lc_fees'
            ELSE N'other'
        END AS bucket,
        -CAST(j.HcTxAmount AS DECIMAL(19, 4)) AS ic_amt
    INTO #ICBucketed
    FROM #ICJournal AS j
    INNER JOIN dbo.GL_Account_Profitability_Map AS glm
        ON glm.GLAccount = LTRIM(RTRIM(j.GLAcct))
    WHERE glm.StatementType = N'Income Statement';

    IF OBJECT_ID('tempdb..#ICByWks') IS NOT NULL
        DROP TABLE #ICByWks;
    SELECT
        WksNo,
        SUM(CASE WHEN bucket = N'total_sales' THEN ic_amt ELSE 0 END) AS ICSales,
        SUM(CASE WHEN bucket = N'purchase' THEN ic_amt ELSE 0 END) AS ICPurchase,
        SUM(CASE WHEN bucket = N'commission' THEN ic_amt ELSE 0 END) AS ICCommission,
        SUM(CASE WHEN bucket = N'credit_insurance' THEN ic_amt ELSE 0 END) AS ICCreditInsurance,
        SUM(CASE WHEN bucket = N'other' THEN ic_amt ELSE 0 END) AS ICOther,
        SUM(CASE WHEN bucket = N'lc_fees' THEN ic_amt ELSE 0 END) AS ICLcFees
    INTO #ICByWks
    FROM #ICBucketed
    GROUP BY WksNo;

    IF OBJECT_ID('tempdb..#Bucketed') IS NOT NULL
        DROP TABLE #Bucketed;
    SELECT
        c.FinalBuySellNo,
        c.MemberWksNo,
        CASE
            WHEN LTRIM(RTRIM(j.ProfitabilityComponent)) IN (N'Sales', N'Sales Adjustment') THEN N'total_sales'
            WHEN LTRIM(RTRIM(j.ProfitabilityComponent)) IN (N'Purchase', N'Purchase Adjustment', N'Demurrage', N'FreightAmount') THEN N'purchase'
            WHEN LTRIM(RTRIM(j.ProfitabilityComponent)) = N'Commission' THEN N'commission'
            WHEN LTRIM(RTRIM(j.ProfitabilityComponent)) = N'Credit Insurance' THEN N'credit_insurance'
            WHEN LTRIM(RTRIM(j.ProfitabilityComponent)) = N'LC Fees' THEN N'lc_fees'
            ELSE N'other'
        END AS bucket,
        -CAST(j.HcAmount AS DECIMAL(19, 4)) AS amt
    INTO #Bucketed
    FROM #Ledger AS j
    INNER JOIN #Cluster AS c ON LTRIM(RTRIM(j.WksNo)) = LTRIM(RTRIM(c.MemberWksNo))
    WHERE j.StatementType = N'Income Statement';

    IF OBJECT_ID('tempdb..#RawMember') IS NOT NULL
        DROP TABLE #RawMember;
    SELECT
        FinalBuySellNo,
        MemberWksNo,
        SUM(CASE WHEN bucket = N'total_sales' THEN amt ELSE 0 END) AS RawSales,
        SUM(CASE WHEN bucket = N'purchase' THEN amt ELSE 0 END) AS RawPurchase,
        SUM(CASE WHEN bucket = N'commission' THEN amt ELSE 0 END) AS RawCommission,
        SUM(CASE WHEN bucket = N'credit_insurance' THEN amt ELSE 0 END) AS RawCreditInsurance,
        SUM(CASE WHEN bucket = N'other' THEN amt ELSE 0 END) AS RawOther,
        SUM(CASE WHEN bucket = N'lc_fees' THEN amt ELSE 0 END) AS RawLcFees
    INTO #RawMember
    FROM #Bucketed
    GROUP BY FinalBuySellNo, MemberWksNo;

    IF OBJECT_ID('tempdb..#AggMember') IS NOT NULL
        DROP TABLE #AggMember;
    SELECT
        r.FinalBuySellNo,
        r.MemberWksNo,
        r.RawSales + COALESCE(ic.ICSales, 0) AS TotalSales,
        r.RawPurchase - COALESCE(ic.ICPurchase, 0) AS TotalPurchase,
        r.RawCommission + COALESCE(ic.ICCommission, 0) AS Commission,
        r.RawCreditInsurance + COALESCE(ic.ICCreditInsurance, 0) AS CreditInsurance,
        r.RawOther + COALESCE(ic.ICOther, 0) AS OtherAmount,
        r.RawLcFees + COALESCE(ic.ICLcFees, 0) AS LcFees,
        COALESCE(ic.ICSales, 0) AS ICEliminationSales,
        COALESCE(ic.ICPurchase, 0) AS ICEliminationPurchase
    INTO #AggMember
    FROM #RawMember AS r
    LEFT JOIN #ICByWks AS ic ON LTRIM(RTRIM(ic.WksNo)) = LTRIM(RTRIM(r.MemberWksNo));

    IF OBJECT_ID('tempdb..#AggFinal') IS NOT NULL
        DROP TABLE #AggFinal;
    SELECT
        FinalBuySellNo,
        SUM(TotalSales) AS TotalSales,
        SUM(TotalPurchase) AS TotalPurchase,
        SUM(Commission) AS Commission,
        SUM(CreditInsurance) AS CreditInsurance,
        SUM(OtherAmount) AS OtherAmount,
        SUM(LcFees) AS LcFees,
        SUM(ICEliminationSales) AS ICEliminationSales,
        SUM(ICEliminationPurchase) AS ICEliminationPurchase
    INTO #AggFinal
    FROM #AggMember
    GROUP BY FinalBuySellNo;

    IF OBJECT_ID('tempdb..#MCount') IS NOT NULL
        DROP TABLE #MCount;
    CREATE TABLE #MCount (FinalBuySellNo VARCHAR(24) NOT NULL PRIMARY KEY, Cnt INT NOT NULL);
    INSERT INTO #MCount (FinalBuySellNo, Cnt)
    SELECT FinalBuySellNo, COUNT(*) FROM #Cluster GROUP BY FinalBuySellNo;

    DELETE FROM dbo.Costing_FinalWKS_Member_Profitability_Cietrade
    WHERE PeriodFrom = @PeriodFrom AND PeriodTo = @PeriodTo;

    DELETE FROM dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade
    WHERE PeriodFrom = @PeriodFrom AND PeriodTo = @PeriodTo;

    INSERT INTO dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade (
        FinalBuySellNo, PeriodFrom, PeriodTo, RefreshedUtc, MemberWksCount, TradeType, FinalCompanyNm,
        TotalSales, TotalPurchase, Commission, CreditInsurance, OtherAmount, LcFees,
        ICEliminationSales, ICEliminationPurchase
    )
    SELECT
        fk.FinalBuySellNo,
        @PeriodFrom,
        @PeriodTo,
        @Now,
        mc.Cnt,
        /* CAC display rollup (e.g. AEM Trade / CNergiz -> PVC). Stored in the
           period cache so every downstream reader (Python merge, COPAP_CAC_WorksheetDetail_Get,
           direct SELECTs from this table) sees the canonical value with zero
           per-request work. See sql/CAC_TradeType_Alias.sql. */
        COALESCE(tt.CanonicalTradeType, bs.TradeType),
        ci.CompanyDesc,
        COALESCE(a.TotalSales, 0),
        COALESCE(a.TotalPurchase, 0),
        COALESCE(a.Commission, 0),
        COALESCE(a.CreditInsurance, 0),
        COALESCE(a.OtherAmount, 0),
        COALESCE(a.LcFees, 0),
        COALESCE(a.ICEliminationSales, 0),
        COALESCE(a.ICEliminationPurchase, 0)
    FROM #FinalKeys AS fk
    INNER JOIN #MCount AS mc ON mc.FinalBuySellNo = fk.FinalBuySellNo
    LEFT JOIN #AggFinal AS a ON a.FinalBuySellNo = fk.FinalBuySellNo
    LEFT JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        ON LTRIM(RTRIM(bs.BuySellNo)) = fk.FinalBuySellNo
    LEFT JOIN cietrade.dbo.CompanyInfo AS ci WITH (NOLOCK) ON bs.COID = ci.COID
    LEFT JOIN dbo.CAC_TradeType_Alias AS tt WITH (NOLOCK)
        ON tt.RawTradeType = bs.TradeType
    ORDER BY fk.FinalBuySellNo;

    INSERT INTO dbo.Costing_FinalWKS_Member_Profitability_Cietrade (
        FinalBuySellNo, MemberWksNo, PeriodFrom, PeriodTo, TradeType, CompanyNm,
        TotalSales, TotalPurchase, Commission, CreditInsurance, OtherAmount, LcFees,
        ICEliminationSales, ICEliminationPurchase
    )
    SELECT
        m.FinalBuySellNo,
        m.MemberWksNo,
        @PeriodFrom,
        @PeriodTo,
        /* CAC display rollup — see sql/CAC_TradeType_Alias.sql */
        COALESCE(tt.CanonicalTradeType, bs.TradeType),
        ci.CompanyDesc,
        COALESCE(a.TotalSales, 0),
        COALESCE(a.TotalPurchase, 0),
        COALESCE(a.Commission, 0),
        COALESCE(a.CreditInsurance, 0),
        COALESCE(a.OtherAmount, 0),
        COALESCE(a.LcFees, 0),
        COALESCE(a.ICEliminationSales, 0),
        COALESCE(a.ICEliminationPurchase, 0)
    FROM #Cluster AS m
    LEFT JOIN #AggMember AS a
        ON a.FinalBuySellNo = m.FinalBuySellNo
       AND a.MemberWksNo = m.MemberWksNo
    LEFT JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        ON LTRIM(RTRIM(bs.BuySellNo)) = m.MemberWksNo
    LEFT JOIN cietrade.dbo.CompanyInfo AS ci WITH (NOLOCK) ON bs.COID = ci.COID
    LEFT JOIN dbo.CAC_TradeType_Alias AS tt WITH (NOLOCK)
        ON tt.RawTradeType = bs.TradeType
    ORDER BY m.FinalBuySellNo, m.MemberWksNo;

    SELECT CAST(1 AS INT) AS RefreshedOk;
END
GO
