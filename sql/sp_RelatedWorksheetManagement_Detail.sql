/*
  Related Worksheet Management — extended columns for collapsible detail table.
  Same filter logic as dbo.sp_RelatedWorksheetManagement_List.

  Deploy to the ledger database (Risk_Management_Copap).
  Requires dbo.Copap_Company_COID_Map (see Copap_Company_COID_Map.sql).
*/

USE [Risk_Management_Copap];
GO

CREATE OR ALTER PROCEDURE dbo.sp_RelatedWorksheetManagement_Detail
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
        INNER JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK)
            ON cust.CPID = bs.CustID
        LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
            ON im.SourceDatabase = N'Cietrade'
           AND LTRIM(RTRIM(im.BuySellNo)) = c.BuySellNoTrim
        LEFT JOIN dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
            ON rw.BuySellNo = c.BuySellNoTrim
        WHERE (@CustomerLike IS NULL OR cust.CompanyNm LIKE @CustomerLike)
          AND (@IcOnly = 0 OR COALESCE(cust.IsInterCompany, 0) = 1);
    END

    SELECT COUNT_BIG(*) AS TotalRows
    FROM #RwmFiltered;

    SELECT
        LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo,
        NULLIF(
            LTRIM(RTRIM(CAST(bs.RelNo AS NVARCHAR(100)))),
            N''
        ) AS RelNo,
        cust.CompanyNm AS Customer,
        vend.CompanyNm AS Vendor,
        bs.InvoiceDt,
        CASE
            WHEN bs.COID IS NULL THEN NULL
            ELSE RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(bs.COID AS NVARCHAR(20)))), 2)
        END AS COID,
        cmap.CompanyName AS COIDEntityName,
        bs.SalesAmt,
        bs.PSupplierCost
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
    LEFT JOIN dbo.Copap_Company_COID_Map AS cmap WITH (NOLOCK)
        ON bs.COID IS NOT NULL
       AND cmap.COID = RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(bs.COID AS NVARCHAR(20)))), 2)
    ORDER BY pg.BuySellNoTrim;
END
GO
