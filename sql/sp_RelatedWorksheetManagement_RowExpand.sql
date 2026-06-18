/*
  Per-row expand dropdown: RelNoExists + 1–2 detail rows (main BuySell + optional Final Rel worksheet).
  RelNo column = dbo.BuySell_RelatedWorksheets_Cietrade.FinalRelatedWorksheetNumeric for the expanded
  BuySell (same value on main and final rows when present).

  Copap entity = CompanyName only (no COID code). Sale / Purchases = SalesAmt / PSupplierCost.

  Deploy to ledger DB (Risk_Management_Copap). Requires dbo.Copap_Company_COID_Map.
*/

USE [Risk_Management_Copap];
GO

CREATE OR ALTER PROCEDURE dbo.sp_RelatedWorksheetManagement_RowExpand
    @BuySellNo NVARCHAR(24)
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Main NVARCHAR(100) = LTRIM(RTRIM(@BuySellNo));
    IF @Main = N''
    BEGIN
        RAISERROR(N'BuySellNo is required', 16, 1);
        RETURN;
    END;

    /* Result set 1: RelNoExists (NULL if no row in Related Worksheets). */
    SELECT rw.RelNoExists
    FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
    LEFT JOIN dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        ON rw.BuySellNo = LTRIM(RTRIM(bs.BuySellNo))
    WHERE LTRIM(RTRIM(bs.BuySellNo)) = @Main;

    /* Resolve joins once for main row + Final Rel target. */
    DECLARE
        @Manual BIGINT,
        @RwRel BIGINT,
        @PimRel BIGINT,
        @PimBr NVARCHAR(100),
        @IsIC BIT;

    SELECT
        @Manual = rw.ManualRelatedWorksheetNumeric,
        @RwRel = rw.RelatedWorksheetNumeric,
        @PimRel = im.RelNoNumeric,
        @PimBr = LTRIM(RTRIM(br.BuySellNo)),
        @IsIC = CASE WHEN COALESCE(cust.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
    FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
    LEFT JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK) ON cust.CPID = bs.CustID
    LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
        ON LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(bs.BuySellNo))
       AND im.SourceDatabase = N'Cietrade'
    LEFT JOIN dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        ON rw.BuySellNo = LTRIM(RTRIM(bs.BuySellNo))
    LEFT JOIN cietrade.dbo.BuySell AS br WITH (NOLOCK)
        ON im.RelNoNumeric IS NOT NULL
       AND LTRIM(RTRIM(br.BuySellNo)) = CAST(im.RelNoNumeric AS VARCHAR(24))
    WHERE LTRIM(RTRIM(bs.BuySellNo)) = @Main;

    DECLARE @FinalBSN NVARCHAR(100) = NULL;
    IF NULLIF(LTRIM(RTRIM(@PimBr)), N'') IS NOT NULL
        SET @FinalBSN = LTRIM(RTRIM(@PimBr));
    ELSE
    BEGIN
        DECLARE @N BIGINT = NULL;
        IF @IsIC = 1
            SET @N = COALESCE(@Manual, @RwRel, @PimRel);
        ELSE
            SET @N = @PimRel;

        IF @N IS NOT NULL
        BEGIN
            DECLARE @Ns VARCHAR(24) = CAST(@N AS VARCHAR(24));
            SELECT TOP (1) @FinalBSN = LTRIM(RTRIM(bs2.BuySellNo))
            FROM cietrade.dbo.BuySell AS bs2 WITH (NOLOCK)
            WHERE LTRIM(RTRIM(bs2.BuySellNo)) = @Ns;

            IF @FinalBSN IS NULL
                SELECT TOP (1) @FinalBSN = LTRIM(RTRIM(bs3.BuySellNo))
                FROM cietrade.dbo.BuySell AS bs3 WITH (NOLOCK)
                WHERE LTRIM(RTRIM(bs3.BuySellNo)) LIKE @Ns + N'%'
                ORDER BY LEN(LTRIM(RTRIM(bs3.BuySellNo)));
        END;
    END;

    IF @FinalBSN IS NOT NULL AND @FinalBSN = @Main
        SET @FinalBSN = NULL;

    /* Ledger FinalRelatedWorksheetNumeric for the expanded BuySell (same RelNo on both detail rows). */
    DECLARE @FinalRelNumeric BIGINT = NULL;
    SELECT @FinalRelNumeric = rw.FinalRelatedWorksheetNumeric
    FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
    WHERE rw.BuySellNo = @Main;

    /* Result set 2: detail rows (main always; second if Final resolved). */
    ;WITH main_row AS (
        SELECT
            1 AS RowOrder,
            LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo,
            NULLIF(LTRIM(RTRIM(CAST(@FinalRelNumeric AS NVARCHAR(50)))), N'') AS RelNo,
            ISNULL(cust.CompanyNm, N'') AS CustomerNm,
            ISNULL(vend.CompanyNm, N'') AS VendorNm,
            CASE
                WHEN bs.InvoiceDt IS NULL THEN N'—'
                ELSE RIGHT(N'0' + CAST(MONTH(bs.InvoiceDt) AS NVARCHAR(2)), 2) + N'-' + CAST(YEAR(bs.InvoiceDt) AS NVARCHAR(4))
            END AS InvoiceMonth,
            CASE
                WHEN cmap.CompanyName IS NULL OR LTRIM(RTRIM(cmap.CompanyName)) = N'' THEN N'—'
                ELSE LTRIM(RTRIM(cmap.CompanyName))
            END AS CopapEntity,
            bs.SalesAmt AS Sale,
            bs.PSupplierCost AS Purchases
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        LEFT JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK) ON cust.CPID = bs.CustID
        LEFT JOIN cietrade.dbo.Counterparty AS vend WITH (NOLOCK) ON vend.CPID = bs.VendorID
        LEFT JOIN dbo.Copap_Company_COID_Map AS cmap WITH (NOLOCK)
            ON bs.COID IS NOT NULL
           AND cmap.COID = RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(bs.COID AS NVARCHAR(20)))), 2)
        WHERE LTRIM(RTRIM(bs.BuySellNo)) = @Main
    ),
    final_row AS (
        SELECT
            2 AS RowOrder,
            LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo,
            NULLIF(LTRIM(RTRIM(CAST(@FinalRelNumeric AS NVARCHAR(50)))), N'') AS RelNo,
            ISNULL(cust.CompanyNm, N'') AS CustomerNm,
            ISNULL(vend.CompanyNm, N'') AS VendorNm,
            CASE
                WHEN bs.InvoiceDt IS NULL THEN N'—'
                ELSE RIGHT(N'0' + CAST(MONTH(bs.InvoiceDt) AS NVARCHAR(2)), 2) + N'-' + CAST(YEAR(bs.InvoiceDt) AS NVARCHAR(4))
            END AS InvoiceMonth,
            CASE
                WHEN cmap.CompanyName IS NULL OR LTRIM(RTRIM(cmap.CompanyName)) = N'' THEN N'—'
                ELSE LTRIM(RTRIM(cmap.CompanyName))
            END AS CopapEntity,
            bs.SalesAmt AS Sale,
            bs.PSupplierCost AS Purchases
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        LEFT JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK) ON cust.CPID = bs.CustID
        LEFT JOIN cietrade.dbo.Counterparty AS vend WITH (NOLOCK) ON vend.CPID = bs.VendorID
        LEFT JOIN dbo.Copap_Company_COID_Map AS cmap WITH (NOLOCK)
            ON bs.COID IS NOT NULL
           AND cmap.COID = RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(bs.COID AS NVARCHAR(20)))), 2)
        WHERE @FinalBSN IS NOT NULL
          AND LTRIM(RTRIM(bs.BuySellNo)) = @FinalBSN
    )
    SELECT
        BuySellNo,
        RelNo,
        CustomerNm,
        VendorNm,
        InvoiceMonth,
        CopapEntity,
        Sale,
        Purchases
    FROM (
        SELECT * FROM main_row
        UNION ALL
        SELECT * FROM final_row
    ) AS u
    ORDER BY RowOrder;
END
GO
