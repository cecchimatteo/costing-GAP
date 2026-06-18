/*
  Related Worksheet Management list: count + paginated BuySell rows.
  Deploy to the ledger database (default: Risk_Management_Copap; see app config LEDGER_DATABASE).

  Unlinked IC only (fast path):
  - Start from dbo.BuySell_RelatedWorksheets_Cietrade where Interco1_Customer = 1,
    FinalRelatedWorksheetNumeric IS NULL, and no row in BuySell_FinalWKS_IC_Link_Cietrade.
  - Join cietrade BuySell + Counterparty for date / customer / BuySell pattern filters.

  Default path: #BsCand from BuySell (date + BuySell LIKE), then joins for customer / IC / PIM+rw unlinked rule.
  Counterparty is LEFT JOIN'd so BuySell rows with placeholder customer IDs
  (e.g. '(INV)' for Inventory worksheets) are not silently dropped. The display
  falls back to a friendly label for '(INV)' and to the raw CustID otherwise.

  Last column: IC_Sale_Final_Purchase_Mismatch (deploy BuySell_RelatedWorksheets_Cietrade_Alter_amt_columns.sql).

  Suggested: INDEX on dbo.BuySell_RelatedWorksheets_Cietrade (Interco1_Customer) INCLUDE (BuySellNo).
*/

USE [Risk_Management_Copap];
GO

CREATE OR ALTER PROCEDURE dbo.sp_RelatedWorksheetManagement_List
    @Offset INT,
    @PageSize INT,
    @BuySellLike NVARCHAR(100) = NULL,
    @CustomerLike NVARCHAR(200) = NULL,
    @DateFrom DATE = NULL,
    @DateTo DATE = NULL,
    @IcOnly BIT = 0,
    @UnlinkedIcOnly BIT = 0
AS
BEGIN
    SET NOCOUNT ON;

    IF @Offset < 0 SET @Offset = 0;
    IF @PageSize < 1 SET @PageSize = 15;
    IF @PageSize > 200 SET @PageSize = 200;

    IF OBJECT_ID('tempdb..#BsCand') IS NOT NULL
        DROP TABLE #BsCand;
    IF OBJECT_ID('tempdb..#RwmFiltered') IS NOT NULL
        DROP TABLE #RwmFiltered;

    CREATE TABLE #RwmFiltered (
        BuySellNoTrim VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
        PRIMARY KEY (BuySellNoTrim)
    );

    IF @UnlinkedIcOnly = 1
    BEGIN
        INSERT INTO #RwmFiltered (BuySellNoTrim)
        SELECT rw.BuySellNo
        FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        INNER JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
            ON LTRIM(RTRIM(bs.BuySellNo)) = rw.BuySellNo
        INNER JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK)
            ON cust.CPID = bs.CustID
        WHERE rw.Interco1_Customer = 1
          AND rw.FinalRelatedWorksheetNumeric IS NULL
          AND NOT EXISTS (
              SELECT 1
              FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
              WHERE l.ICBuySellNo = rw.BuySellNo
          )
          AND (@BuySellLike IS NULL OR rw.BuySellNo LIKE @BuySellLike)
          AND (@CustomerLike IS NULL OR cust.CompanyNm LIKE @CustomerLike)
          AND (@IcOnly = 0 OR COALESCE(cust.IsInterCompany, 0) = 1)
          AND (@DateFrom IS NULL OR CAST(bs.InvoiceDt AS DATE) >= @DateFrom)
          AND (@DateTo IS NULL OR CAST(bs.InvoiceDt AS DATE) <= @DateTo);
    END
    ELSE
    BEGIN
        CREATE TABLE #BsCand (
            BuySellNoTrim VARCHAR(100) COLLATE DATABASE_DEFAULT NOT NULL,
            PRIMARY KEY (BuySellNoTrim)
        );

        INSERT INTO #BsCand (BuySellNoTrim)
        SELECT DISTINCT LTRIM(RTRIM(bs.BuySellNo))
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        WHERE (@BuySellLike IS NULL OR LTRIM(RTRIM(bs.BuySellNo)) LIKE @BuySellLike)
          AND (@DateFrom IS NULL OR CAST(bs.InvoiceDt AS DATE) >= @DateFrom)
          AND (@DateTo IS NULL OR CAST(bs.InvoiceDt AS DATE) <= @DateTo);

        INSERT INTO #RwmFiltered (BuySellNoTrim)
        SELECT c.BuySellNoTrim
        FROM #BsCand AS c WITH (NOLOCK)
        INNER JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
            ON LTRIM(RTRIM(bs.BuySellNo)) = c.BuySellNoTrim
        /* LEFT JOIN so placeholder CustIDs (e.g. '(INV)' for Inventory worksheets)
           are not dropped. cust.IsInterCompany NULL -> 0 via COALESCE so the
           @IcOnly = 1 filter still correctly excludes Inventory rows. */
        LEFT JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK)
            ON cust.CPID = bs.CustID
        LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
            ON im.SourceDatabase = N'Cietrade'
           AND LTRIM(RTRIM(im.BuySellNo)) = c.BuySellNoTrim
        LEFT JOIN dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
            ON rw.BuySellNo = c.BuySellNoTrim
        WHERE (
                @CustomerLike IS NULL
                OR cust.CompanyNm LIKE @CustomerLike
                /* Let users find Inventory / placeholder rows by typing the
                   CustID ('INV', 'PLANT', …) in the customer filter box. */
                OR LTRIM(RTRIM(bs.CustID)) LIKE @CustomerLike
                OR (LTRIM(RTRIM(bs.CustID)) = N'(INV)' AND N'(Inventory)' LIKE @CustomerLike)
              )
          AND (@IcOnly = 0 OR COALESCE(cust.IsInterCompany, 0) = 1);
    END

    SELECT COUNT_BIG(*) AS TotalRows
    FROM #RwmFiltered;

    SELECT
        LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo,
        /* Display fallback for placeholder CustIDs that don't resolve to a
           Counterparty row (Inventory and friends). Real customers keep their
           CompanyNm; '(INV)' renders as '(Inventory)'; any other unrecognised
           placeholder shows its raw CustID so it's still searchable / actionable. */
        COALESCE(
            cust.CompanyNm,
            CASE
                WHEN LTRIM(RTRIM(bs.CustID)) = N'(INV)' THEN N'(Inventory)'
                ELSE LTRIM(RTRIM(bs.CustID))
            END
        ) AS CompanyNm,
        vend.CompanyNm AS Vendor,
        bs.InvoiceDt,
        NULLIF(LTRIM(RTRIM(CAST(bs.TradeType AS NVARCHAR(80)))), N'') AS TradeType,
        CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END AS IsIntercompany,
        rw.ManualRelatedWorksheetNumeric,
        rw.RelatedWorksheetNumeric,
        im.RelNoNumeric AS PimRelNo,
        NULLIF(LTRIM(RTRIM(im.RelNo)), N'') AS PimRelNoRaw,
        LTRIM(RTRIM(br.BuySellNo)) AS PimRelatedBuySellNo,
        STUFF((
            SELECT N', ' + l.FinalBuySellNo
            FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l
            WHERE l.ICBuySellNo = LTRIM(RTRIM(bs.BuySellNo))
            ORDER BY l.FinalBuySellNo
            FOR XML PATH(N''), TYPE
        ).value(N'.', N'NVARCHAR(MAX)'), 1, 2, N'') AS LinkedFinalWKS,
        rw.RelNoExists AS RelNoExists,
        COALESCE(rw.IC_Sale_Final_Purchase_Mismatch, CAST(0 AS BIT)) AS IC_Sale_Final_Purchase_Mismatch
    FROM (
        SELECT BuySellNoTrim
        FROM #RwmFiltered
        ORDER BY BuySellNoTrim
        OFFSET @Offset ROWS FETCH NEXT @PageSize ROWS ONLY
    ) AS pg
    INNER JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        ON LTRIM(RTRIM(bs.BuySellNo)) = pg.BuySellNoTrim
    LEFT JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK) ON cust.CPID = bs.CustID
    LEFT JOIN cietrade.dbo.Counterparty AS vend WITH (NOLOCK) ON vend.CPID = bs.VendorID
    LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
        ON LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(bs.BuySellNo))
       AND im.SourceDatabase = N'Cietrade'
    LEFT JOIN dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        ON rw.BuySellNo = LTRIM(RTRIM(bs.BuySellNo))
    LEFT JOIN cietrade.dbo.BuySell AS br WITH (NOLOCK)
        ON im.RelNoNumeric IS NOT NULL
       AND LTRIM(RTRIM(br.BuySellNo)) = CAST(im.RelNoNumeric AS VARCHAR(24))
    ORDER BY pg.BuySellNoTrim;
END
GO
