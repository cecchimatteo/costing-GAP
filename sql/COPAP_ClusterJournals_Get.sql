/*
  dbo.COPAP_ClusterJournals_Get
  ---------------------------
  One database round-trip for the costing comparison cluster expand:
    Result set 1: merged rows from dbo.COPAP_TRANSACTION_LEDGER_V2 for each worksheet in @WksCsv
    Result set 2: dbo.COPAP_IntercompanyTransactionJournal for the period, filtered to those worksheets

  Deploy on the ledger database that already hosts COPAP_TRANSACTION_LEDGER_V2 and
  COPAP_IntercompanyTransactionJournal (e.g. Risk_Management_Copap).

  Performance note:
    Ledger rows still run COPAP_TRANSACTION_LEDGER_V2 once per distinct WksNo (same work as before,
    but no longer N app→SQL round trips). A future improvement could refactor V2 to accept a table
    of WksNo and filter #JOURNAL in a single pass.

  Requires: SQL Server 2016+ (STRING_SPLIT).
*/
USE [Risk_Management_Copap];
GO

IF OBJECT_ID(N'dbo.COPAP_ClusterJournals_Get', N'P') IS NOT NULL
    DROP PROCEDURE dbo.COPAP_ClusterJournals_Get;
GO

CREATE PROCEDURE dbo.COPAP_ClusterJournals_Get
    @FromDate DATE,
    @ToDate   DATE,
    @WksCsv   NVARCHAR(MAX)
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    IF @WksCsv IS NULL OR LTRIM(RTRIM(@WksCsv)) = N''
        RETURN;

    DECLARE @Wks TABLE (WksNo VARCHAR(24) NOT NULL PRIMARY KEY);

    INSERT INTO @Wks (WksNo)
    SELECT DISTINCT LTRIM(RTRIM(s.[value]))
    FROM STRING_SPLIT(@WksCsv, N',') AS s
    WHERE LTRIM(RTRIM(s.[value])) <> N''
      AND LEN(LTRIM(RTRIM(s.[value]))) <= 24;

    IF NOT EXISTS (SELECT 1 FROM @Wks)
        RETURN;

    IF (SELECT COUNT(*) FROM @Wks) > 80
    BEGIN
        RAISERROR(N'COPAP_ClusterJournals_Get: at most 80 worksheet numbers allowed.', 16, 1);
        RETURN;
    END;

    /* Must match final SELECT list of COPAP_TRANSACTION_LEDGER_V2 (column order + compatible types). */
    CREATE TABLE #LedgerAgg (
        TranType                VARCHAR(50)     NULL,
        WksNo                   VARCHAR(24)     NULL,
        InvoiceDt               DATE            NULL,
        TradeType               VARCHAR(100)    NULL,
        DeptNm                  VARCHAR(100)    NULL,
        OrderNo                 VARCHAR(50)     NULL,
        PostingDate             DATE            NULL,
        ReferenceDate           DATE            NULL,
        Customer                VARCHAR(100)    NULL,
        CustomerID              VARCHAR(100)    NULL,
        Vendor                  VARCHAR(100)    NULL,
        VendorID                VARCHAR(100)    NULL,
        GLAcct                  VARCHAR(50)     NULL,
        HcAmount                MONEY           NULL,
        CurrencyCd              CHAR(3)         NULL,
        FxRate                  DECIMAL(22, 8)  NULL,
        FxAmount                MONEY           NULL,
        ReferenceNo             VARCHAR(50)     NULL,
        SellerID                VARCHAR(50)     NULL,
        BuyerID                 VARCHAR(50)     NULL,
        FinalCompanyNm          VARCHAR(50)     NULL,
        TxID                    INT             NULL,
        IsInterCompany          VARCHAR(10)     NULL,
        IsOffsetTX              BIT             NULL,
        IsReversed              BIT             NULL,
        IntercompanyElimination BIT             NULL,
        [Description]           NVARCHAR(500)   NULL,
        StatementType           NVARCHAR(100)   NULL,
        ProfitabilityComponent  NVARCHAR(100)   NULL
    );

    DECLARE @OneWks VARCHAR(24);
    DECLARE cWks CURSOR LOCAL FAST_FORWARD FOR
        SELECT w.WksNo FROM @Wks AS w ORDER BY w.WksNo;

    OPEN cWks;
    FETCH cWks INTO @OneWks;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        INSERT INTO #LedgerAgg
        EXEC dbo.COPAP_TRANSACTION_LEDGER_V2
            @FromDate = @FromDate,
            @ToDate = @ToDate,
            @WksNo = @OneWks;

        FETCH cWks INTO @OneWks;
    END
    CLOSE cWks;
    DEALLOCATE cWks;

    SELECT *
    FROM #LedgerAgg
    ORDER BY WksNo, TranType DESC, TxID;

    DROP TABLE #LedgerAgg;

    /* IC journal: one execution, then restrict to cluster worksheets (same column order as IC proc output). */
    CREATE TABLE #ICRaw (
        InterCompanyParty   NVARCHAR(200) NULL,
        JournalNm           VARCHAR(20)   NULL,
        PostDate            DATE          NULL,
        WksNo               VARCHAR(24)   NULL,
        OrderNo             VARCHAR(50)   NULL,
        TxType              VARCHAR(50)   NULL,
        VendorNm            NVARCHAR(200) NULL,
        VendorID            VARCHAR(50)   NULL,
        CustomerNm          NVARCHAR(200) NULL,
        CustomerCPID        VARCHAR(50)   NULL,
        BuyerNm             NVARCHAR(200) NULL,
        SellerNm            NVARCHAR(200) NULL,
        DbaCo               NVARCHAR(200) NULL,
        TradeTypeIc         VARCHAR(100)  NULL,
        BankAc              NVARCHAR(200) NULL,
        GLAcct              VARCHAR(50)   NULL,
        AmountUsd           MONEY         NULL
    );

    INSERT INTO #ICRaw
    EXEC dbo.COPAP_IntercompanyTransactionJournal
        @ForInterCompanyDept = '',
        @FromDate = @FromDate,
        @ToDate = @ToDate;

    DELETE ic
    FROM #ICRaw AS ic
    WHERE NOT EXISTS (
        SELECT 1
        FROM @Wks AS w
        WHERE LTRIM(RTRIM(ic.WksNo)) = LTRIM(RTRIM(w.WksNo))
    );

    /* Same 17-column order as dbo.COPAP_IntercompanyTransactionJournal (client maps by index). */
    SELECT *
    FROM #ICRaw
    ORDER BY CustomerNm, JournalNm, PostDate DESC;

    DROP TABLE #ICRaw;
END;
GO

PRINT 'dbo.COPAP_ClusterJournals_Get created.';
GO
