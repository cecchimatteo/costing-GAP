/*
  Limit monitoring — compares Cietrade departmental limits (Cred_00..Cred_05) to COPAP insurance extract
  rollups per the same linkage rules as dbo.sp_LimitOverview_Counterparties.

  Deploy to the COPAP database (e.g. Risk_Management_Copap).

  One row per customer x credit program (COID 00-04): Cietrade departmental limit vs mapped insurer extract(s).

  Perf: does not enumerate all Customer_identification rows — only CustIDs that have departmental limits (Cred_00..04)
       or match at least one COPAP insurer extract line. Drops full BuySell/PO exposure rollup (never returned).
       v2: CustWithExtractAny uses UNION of semi-joins; LmAgg_* pre-aggregate insurer extracts + LEFT JOIN into Base.
       v3: Pending requests — single ReqBase scan (Requests joined to AllCust), LmPendingKeys (CustID, COID) +
           LEFT JOIN to Mon (replaces per-row EXISTS on Requests).
  TCU (Cred_05) is excluded here — no CLM extract lane (see Limit Overview for TCU).
  COID is returned as NVARCHAR(2) text (e.g. ''00'', ''01'').
  Returns two result sets for limit_monitoring_service.py: (1) TotalRows (2) paged rows.
  When @SnapshotPersist = 1: writes dbo.CL_LimitMonitoring_Snapshot (if present), returns only TotalRows.
*/

USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.sp_LimitMonitoring_ByCopapEntity', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_LimitMonitoring_ByCopapEntity;
GO

CREATE PROCEDURE dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           sysname,
    @CopapDb             sysname,
    @CietradeDb          sysname,
    @IncludeTcuExtract    bit           = 0,
    @CustomerNameLike      nvarchar(300) = NULL,
    @ProgramCoidFilter     nchar(2)      = NULL,
    @OnlyMismatch          bit           = 1,
    @DifferenceSign        nvarchar(20)  = NULL,
    @InsurerFilter         nvarchar(30)  = NULL,
    @ExcludePending        bit           = 0,
    @OffsetRows            int           = 0,
    @FetchRows             int           = 50,
    @SnapshotPersist        bit           = 0
AS
BEGIN
    SET NOCOUNT ON;

    /* Full-rowset snapshot: ignore UI filters so #LmEntityFiltered holds every monitorable row. */
    IF @SnapshotPersist = 1
    BEGIN
        SET @ProgramCoidFilter = NULL;
        SET @OnlyMismatch = 0;
        SET @CustomerNameLike = NULL;
        SET @DifferenceSign = NULL;
        SET @InsurerFilter = NULL;
        SET @ExcludePending = 0;
        SET @OffsetRows = 0;
        SET @FetchRows = 2147483647;
    END;

    DECLARE @Qm   nvarchar(260) = QUOTENAME(@MasterDb);
    DECLARE @Qp   nvarchar(260) = QUOTENAME(@CopapDb);
    DECLARE @Qct  nvarchar(260) = QUOTENAME(@CietradeDb);

    DECLARE @CreditQ nvarchar(512) = QUOTENAME(@CietradeDb) + N'.dbo.' + QUOTENAME(N'Credit');
    DECLARE @CreditDepQ nvarchar(512) = QUOTENAME(@CietradeDb) + N'.dbo.' + QUOTENAME(N'CreditDepartment');
    IF OBJECT_ID(@CreditQ, N'U') IS NULL OR OBJECT_ID(@CreditDepQ, N'U') IS NULL
    BEGIN
        RAISERROR(N'Limit monitoring needs %s.dbo.Credit and CreditDepartment.', 16, 1, @CietradeDb);
        RETURN;
    END;

    DECLARE @exclFrag nvarchar(max) = N'';
    IF OBJECT_ID(@Qp + N'.dbo.CL_LimitMonitoring_Exception', N'U') IS NOT NULL
        SET @exclFrag = N'
  AND NOT EXISTS (
    SELECT 1
    FROM ' + @Qp + N'.dbo.CL_LimitMonitoring_Exception ex
    WHERE LTRIM(RTRIM(CAST(ex.CustID AS NVARCHAR(200)))) = LTRIM(RTRIM(CAST(z.CustomerID AS NVARCHAR(50))))
      AND LTRIM(RTRIM(ex.COID)) = LTRIM(RTRIM(CAST(z.COID AS NVARCHAR(2))))
  )';

    DECLARE @tcuSelect   nvarchar(500);
    DECLARE @tcuAggCte   nvarchar(max); /* , LmAgg_TCU AS (...)  when @IncludeTcuExtract = 1 */
    DECLARE @tcuJoinFrag nvarchar(500);  /* LEFT JOIN LmAgg_TCU tcu ON ... */

    IF @IncludeTcuExtract = 1
    BEGIN
        SET @tcuSelect = N'CAST(ISNULL(tcu.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_TCU_raw';
        SET @tcuAggCte = N',
LmAgg_TCU AS (
    SELECT
        ci.CustID,
        CAST(SUM(ISNULL(e.Credit_limit, 0) + ISNULL(e.Total_limit, 0)) AS DECIMAL(38, 4)) AS SumLimit
    FROM ' + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN ' + @Qp + N'.dbo.CreditInsurance_TCU_Extract e
        ON (ISNULL(e.Credit_limit, 0) <> 0 OR ISNULL(e.Total_limit, 0) <> 0)
       AND ci.CustID IS NOT NULL
       AND (
            (
                NULLIF(LTRIM(RTRIM(ci.TCU_ID)), N'''') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
                AND LTRIM(RTRIM(ci.TCU_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
            )
            OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Buyer_Name)), N'''') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
            )
        )
    GROUP BY ci.CustID
)';
        SET @tcuJoinFrag = N'
    LEFT JOIN LmAgg_TCU tcu ON tcu.CustID = ac.cid';
    END
    ELSE
    BEGIN
        SET @tcuSelect = N'CAST(0 AS DECIMAL(19, 4)) AS Limit_TCU_raw';
        SET @tcuAggCte = N'';
        SET @tcuJoinFrag = N'';
    END;

    IF OBJECT_ID(N'tempdb..#LmEntityFiltered', N'U') IS NOT NULL
        DROP TABLE #LmEntityFiltered;

    DECLARE @sql nvarchar(max);
    SET @sql = N'';

    /* CreditLim + narrow customer universe (eliminates CI-only rows with no departmental limits / no extracts) */
    SET @sql = @sql + N';WITH CreditLim AS (
    SELECT
        cid,
        CAST(SUM(CASE WHEN co = N''00'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_00,
        CAST(SUM(CASE WHEN co = N''01'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_01,
        CAST(SUM(CASE WHEN co = N''02'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_02,
        CAST(SUM(CASE WHEN co = N''03'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_03,
        CAST(SUM(CASE WHEN co = N''04'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_04,
        CAST(SUM(CASE WHEN co = N''05'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_05
    FROM (
        SELECT
            TRY_CAST(LTRIM(RTRIM(CAST(c.CpID AS NVARCHAR(50)))) AS INT) AS cid,
            RIGHT(REPLICATE(N''0'', 2) + LTRIM(RTRIM(CAST(ISNULL(cd.COID, N'''') AS NVARCHAR(20)))), 2) AS co,
            CASE
                WHEN ISNULL(cd.CreditLimit, 0) <= 1 THEN CAST(0 AS DECIMAL(19, 4))
                ELSE CAST(cd.CreditLimit AS DECIMAL(19, 4))
            END AS cl
        FROM ';
    SET @sql = @sql + @Qct + N'.dbo.Credit c
        INNER JOIN ';
    SET @sql = @sql + @Qct + N'.dbo.CreditDepartment cd ON cd.ProtocolID = c.ProtocolID
        WHERE TRY_CAST(LTRIM(RTRIM(CAST(c.CpID AS NVARCHAR(50)))) AS INT) IS NOT NULL
          AND LOWER(LTRIM(RTRIM(ISNULL(c.Status, N'''')))) = N''approved''
    ) z
    GROUP BY cid
),
CustWithDeptLimit AS (
    SELECT cl.cid
    FROM CreditLim cl
    WHERE ABS(ISNULL(cl.Cred_00, 0)) + ABS(ISNULL(cl.Cred_01, 0)) + ABS(ISNULL(cl.Cred_02, 0))
       + ABS(ISNULL(cl.Cred_03, 0)) + ABS(ISNULL(cl.Cred_04, 0)) > 0.0001
),
CustWithExtractAny AS (
    SELECT v.cid
    FROM (
        SELECT DISTINCT ci.CustID AS cid
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
        INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_AIG_Extract e
            ON e.Total_limit IS NOT NULL AND e.Total_limit > 0
           AND ci.CustID IS NOT NULL
           AND (
                   (
                       NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.AIG_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
                   )
                   OR (
                       (
                           NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'''') IS NULL
                           OR NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NULL
                       )
                       AND NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(e.Buyer_Name)), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
                   )
               )
        UNION
        SELECT DISTINCT ci.CustID AS cid
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
        INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Allianz_Extract e
            ON e.Credit_limit_amount IS NOT NULL AND e.Credit_limit_amount > 0
           AND ci.CustID IS NOT NULL
           AND (
                   (
                       NULLIF(LTRIM(RTRIM(ci.Allianz_ID)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200)))), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Allianz_ID)) = LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200))))
                   )
                   OR (
                       NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
                   )
               )
        UNION
        SELECT DISTINCT ci.CustID AS cid
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
        INNER JOIN (
            SELECT atru.Buyer_Id
            FROM ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Atradius_BNC_Extract atru
            WHERE atru.Total_credit_limit_decision_amount_policy_currency IS NOT NULL
              AND atru.Total_credit_limit_decision_amount_policy_currency > 0
            UNION ALL
            SELECT atr2.Buyer_Id
            FROM ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Atradius_CIBC_Extract atr2
            WHERE atr2.Total_credit_limit_decision_amount_policy_currency IS NOT NULL
              AND atr2.Total_credit_limit_decision_amount_policy_currency > 0
        ) ax
            ON ci.CustID IS NOT NULL
           AND NULLIF(LTRIM(RTRIM(ci.Atradius_ID)), N'''') IS NOT NULL
           AND LTRIM(RTRIM(CAST(ci.Atradius_ID AS NVARCHAR(120)))) = LTRIM(RTRIM(CAST(ax.Buyer_Id AS NVARCHAR(120))))
        UNION
        SELECT DISTINCT ci.CustID AS cid
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
        INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_EDC_Extract e
            ON e.Approved_Amount IS NOT NULL AND e.Approved_Amount > 0
           AND ci.CustID IS NOT NULL
           AND (
                   (
                       NULLIF(LTRIM(RTRIM(ci.EDC_ID)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.EDC_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
                   )
                   OR (
                       NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(e.Buyer)), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer))
                   )
               )
        UNION
        SELECT DISTINCT ci.CustID AS cid
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
        INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Coface_Europe_Extract e
            ON e.Amount_agreed IS NOT NULL AND e.Amount_agreed > 0
           AND ci.CustID IS NOT NULL
           AND (
                   (
                       NULLIF(LTRIM(RTRIM(ci.Coface_ID)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120)))), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Coface_ID)) = LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120))))
                   )
                   OR (
                       NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
                   )
               )
        UNION
        SELECT DISTINCT ci.CustID AS cid
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
        INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Coface_International_Extract e
            ON e.Amount_agreed IS NOT NULL AND e.Amount_agreed > 0
           AND ci.CustID IS NOT NULL
           AND (
                   (
                       NULLIF(LTRIM(RTRIM(ci.Coface_ID)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120)))), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Coface_ID)) = LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120))))
                   )
                   OR (
                       NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                       AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                       AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
                   )
               )
    ) v
),
LmAgg_AIG AS (
    SELECT
        ci.CustID,
        CAST(SUM(e.Total_limit) AS DECIMAL(38, 4)) AS SumLimit
    FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_AIG_Extract e
        ON e.Total_limit IS NOT NULL AND e.Total_limit > 0
       AND ci.CustID IS NOT NULL
       AND (
               (
                   NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.AIG_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
               )
               OR (
                       (
                           NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'''') IS NULL
                           OR NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NULL
                       )
                   AND NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
               )
           )
    GROUP BY ci.CustID
),
LmAgg_Allianz AS (
    SELECT
        ci.CustID,
        CAST(SUM(e.Credit_limit_amount) AS DECIMAL(38, 4)) AS SumLimit
    FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Allianz_Extract e
        ON e.Credit_limit_amount IS NOT NULL AND e.Credit_limit_amount > 0
       AND ci.CustID IS NOT NULL
       AND (
               (
                   NULLIF(LTRIM(RTRIM(ci.Allianz_ID)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200)))), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Allianz_ID)) = LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200))))
               )
               OR (
                   NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
               )
           )
    GROUP BY ci.CustID
),
LmAgg_Atradius AS (
    SELECT
        ci.CustID,
        CAST(SUM(x.Total_credit_limit_decision_amount_policy_currency) AS DECIMAL(38, 4)) AS SumLimit
    FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN (
        SELECT Total_credit_limit_decision_amount_policy_currency, Buyer_Id
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Atradius_BNC_Extract
        WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
          AND Total_credit_limit_decision_amount_policy_currency > 0
        UNION ALL
        SELECT Total_credit_limit_decision_amount_policy_currency, Buyer_Id
        FROM ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Atradius_CIBC_Extract
        WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
          AND Total_credit_limit_decision_amount_policy_currency > 0
    ) x
        ON ci.CustID IS NOT NULL
       AND NULLIF(LTRIM(RTRIM(ci.Atradius_ID)), N'''') IS NOT NULL
       AND LTRIM(RTRIM(CAST(ci.Atradius_ID AS NVARCHAR(120)))) = LTRIM(RTRIM(CAST(x.Buyer_Id AS NVARCHAR(120))))
    GROUP BY ci.CustID
),
LmAgg_EDC AS (
    SELECT
        ci.CustID,
        CAST(SUM(e.Approved_Amount) AS DECIMAL(38, 4)) AS SumLimit
    FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_EDC_Extract e
        ON e.Approved_Amount IS NOT NULL AND e.Approved_Amount > 0
       AND ci.CustID IS NOT NULL
       AND (
               (
                   NULLIF(LTRIM(RTRIM(ci.EDC_ID)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.EDC_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
               )
               OR (
                   NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(e.Buyer)), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer))
               )
           )
    GROUP BY ci.CustID
),
LmAgg_Coface_EU AS (
    SELECT
        ci.CustID,
        CAST(SUM(e.Amount_agreed) AS DECIMAL(38, 4)) AS SumLimit
    FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Coface_Europe_Extract e
        ON e.Amount_agreed IS NOT NULL AND e.Amount_agreed > 0
       AND ci.CustID IS NOT NULL
       AND (
               (
                   NULLIF(LTRIM(RTRIM(ci.Coface_ID)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120)))), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Coface_ID)) = LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120))))
               )
               OR (
                   NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
               )
           )
    GROUP BY ci.CustID
),
LmAgg_Coface_Int AS (
    SELECT
        ci.CustID,
        CAST(SUM(e.Amount_agreed) AS DECIMAL(38, 4)) AS SumLimit
    FROM ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci
    INNER JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.CreditInsurance_Coface_International_Extract e
        ON e.Amount_agreed IS NOT NULL AND e.Amount_agreed > 0
       AND ci.CustID IS NOT NULL
       AND (
               (
                   NULLIF(LTRIM(RTRIM(ci.Coface_ID)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120)))), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Coface_ID)) = LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120))))
               )
               OR (
                   NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                   AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                   AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
               )
           )
    GROUP BY ci.CustID
)';
    SET @sql = @sql + ISNULL(@tcuAggCte, N'') + N',
AllCust AS (
    SELECT cid FROM CustWithDeptLimit
    UNION
    SELECT cid FROM CustWithExtractAny
),
';

    /* Base outer shell + SELECT list start */
    SET @sql = @sql + N'Base AS (
    SELECT
        ac.cid AS CpID,
        COALESCE(
            NULLIF(LTRIM(RTRIM(ci.Company_Name)), N''''),
            NULLIF(LTRIM(RTRIM(cp.CompanyNm)), N''''),
            CONCAT(N''Customer '', CAST(ac.cid AS nvarchar(20)))
        ) AS Counterparty,
        ISNULL(NULLIF(LTRIM(RTRIM(ci.Country)), N''''), N''Unknown'') AS Country,
        N''N/A'' AS Rating,
        ISNULL(NULLIF(LTRIM(RTRIM(ci.Industry)), N''''), N''Unknown'') AS Industry,
        CASE
            WHEN cm.CustomerID IS NULL THEN N''''
            ELSE RIGHT(REPLICATE(N''0'', 2) + LTRIM(RTRIM(CAST(ISNULL(cm.COID, N'''') AS NVARCHAR(20)))), 2)
        END AS COID_Normalized,
        CAST(ISNULL(cm.Internal_Limit, 0) AS DECIMAL(19, 4)) AS Internal_Limit,
        CAST(ISNULL(aig.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_AIG,
        CAST(ISNULL(allz.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Allianz,
        CAST(ISNULL(atr.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Atradius,
        CAST(ISNULL(edc.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_EDC,
        CAST(ISNULL(cf_eu.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Coface_EU,
        CAST(ISNULL(cf_int.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Coface_Int,
        ';
    SET @sql = @sql + @tcuSelect + N',
        CAST(ISNULL(cr.Cred_00, 0) AS DECIMAL(19, 4)) AS Cred_00,
        CAST(ISNULL(cr.Cred_01, 0) AS DECIMAL(19, 4)) AS Cred_01,
        CAST(ISNULL(cr.Cred_02, 0) AS DECIMAL(19, 4)) AS Cred_02,
        CAST(ISNULL(cr.Cred_03, 0) AS DECIMAL(19, 4)) AS Cred_03,
        CAST(ISNULL(cr.Cred_04, 0) AS DECIMAL(19, 4)) AS Cred_04,
        CAST(ISNULL(cr.Cred_05, 0) AS DECIMAL(19, 4)) AS Cred_05
    FROM AllCust ac
    LEFT JOIN CreditLim cr ON cr.cid = ac.cid
    LEFT JOIN ';
    SET @sql = @sql + @Qp + N'.dbo.Customer_identification ci ON ci.CustID = ac.cid
    LEFT JOIN ';
    SET @sql = @sql + @Qm + N'.dbo.Customer_Master cm
        ON TRY_CAST(LTRIM(RTRIM(CAST(cm.CustomerID AS NVARCHAR(100)))) AS INT) = ac.cid
    LEFT JOIN ';
    SET @sql = @sql + @Qct + N'.dbo.Counterparty cp
        ON TRY_CAST(LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(50)))) AS INT) = ac.cid
';

    /* Insurer limits: pre-aggregated in LmAgg_* (single pass per table) + LEFT JOIN */
    SET @sql = @sql + N'
    LEFT JOIN LmAgg_AIG aig ON aig.CustID = ac.cid
    LEFT JOIN LmAgg_Allianz allz ON allz.CustID = ac.cid
    LEFT JOIN LmAgg_Atradius atr ON atr.CustID = ac.cid
    LEFT JOIN LmAgg_EDC edc ON edc.CustID = ac.cid
    LEFT JOIN LmAgg_Coface_EU cf_eu ON cf_eu.CustID = ac.cid
    LEFT JOIN LmAgg_Coface_Int cf_int ON cf_int.CustID = ac.cid';
    SET @sql = @sql + ISNULL(@tcuJoinFrag, N'') + N'
)';

    /* Mon: one row per Base customer x COID (00-05); COID as NVARCHAR(2) text */
    SET @sql = @sql + N',
Mon AS (
    SELECT u.CustomerID, u.CustomerName, u.COID, u.ProgramLabel, u.CietradeLimit, u.InsuranceExtractSum, u.Has_Pending_Request
    FROM (
        SELECT
            b.CpID AS CustomerID,
            b.Counterparty AS CustomerName,
            CAST(N''00'' AS NVARCHAR(2)) AS COID,
            CAST(N''00 - EDC'' AS NVARCHAR(32)) AS ProgramLabel,
            CAST(ISNULL(b.Cred_00, 0) AS DECIMAL(19, 4)) AS CietradeLimit,
            CAST(ISNULL(b.Limit_EDC, 0) AS DECIMAL(19, 4)) AS InsuranceExtractSum,
            CAST(0 AS BIT) AS Has_Pending_Request
        FROM Base b
        WHERE (@ProgramCoidFilter IS NULL OR LTRIM(RTRIM(@ProgramCoidFilter)) = N''00'')
          AND (
                (CASE WHEN ISNULL(b.Cred_00, 0) < 0 THEN -ISNULL(b.Cred_00, 0) ELSE ISNULL(b.Cred_00, 0) END)
              + (CASE WHEN ISNULL(b.Limit_EDC, 0) < 0 THEN -ISNULL(b.Limit_EDC, 0) ELSE ISNULL(b.Limit_EDC, 0) END)
            ) > 0.0001
        UNION ALL
        SELECT
            b.CpID,
            b.Counterparty,
            CAST(N''01'' AS NVARCHAR(2)),
            CAST(N''01 - AIG & Allianz'' AS NVARCHAR(32)),
            CAST(ISNULL(b.Cred_01, 0) AS DECIMAL(19, 4)),
            CAST(ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0) AS DECIMAL(19, 4)),
            CAST(0 AS BIT) AS Has_Pending_Request
        FROM Base b
        WHERE (@ProgramCoidFilter IS NULL OR LTRIM(RTRIM(@ProgramCoidFilter)) = N''01'')
          AND (
                (CASE WHEN ISNULL(b.Cred_01, 0) < 0 THEN -ISNULL(b.Cred_01, 0) ELSE ISNULL(b.Cred_01, 0) END)
              + (CASE WHEN ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0) < 0
                      THEN -(ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0))
                      ELSE ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0) END)
            ) > 0.0001
        UNION ALL
        SELECT
            b.CpID,
            b.Counterparty,
            CAST(N''02'' AS NVARCHAR(2)),
            CAST(N''02 - Coface EU'' AS NVARCHAR(32)),
            CAST(ISNULL(b.Cred_02, 0) AS DECIMAL(19, 4)),
            CAST(ISNULL(b.Limit_Coface_EU, 0) AS DECIMAL(19, 4)),
            CAST(0 AS BIT) AS Has_Pending_Request
        FROM Base b
        WHERE (@ProgramCoidFilter IS NULL OR LTRIM(RTRIM(@ProgramCoidFilter)) = N''02'')
          AND (
                (CASE WHEN ISNULL(b.Cred_02, 0) < 0 THEN -ISNULL(b.Cred_02, 0) ELSE ISNULL(b.Cred_02, 0) END)
              + (CASE WHEN ISNULL(b.Limit_Coface_EU, 0) < 0 THEN -ISNULL(b.Limit_Coface_EU, 0) ELSE ISNULL(b.Limit_Coface_EU, 0) END)
            ) > 0.0001
        UNION ALL
        SELECT
            b.CpID,
            b.Counterparty,
            CAST(N''03'' AS NVARCHAR(2)),
            CAST(N''03 - Atradius'' AS NVARCHAR(32)),
            CAST(ISNULL(b.Cred_03, 0) AS DECIMAL(19, 4)),
            CAST(ISNULL(b.Limit_Atradius, 0) AS DECIMAL(19, 4)),
            CAST(0 AS BIT) AS Has_Pending_Request
        FROM Base b
        WHERE (@ProgramCoidFilter IS NULL OR LTRIM(RTRIM(@ProgramCoidFilter)) = N''03'')
          AND (
                (CASE WHEN ISNULL(b.Cred_03, 0) < 0 THEN -ISNULL(b.Cred_03, 0) ELSE ISNULL(b.Cred_03, 0) END)
              + (CASE WHEN ISNULL(b.Limit_Atradius, 0) < 0 THEN -ISNULL(b.Limit_Atradius, 0) ELSE ISNULL(b.Limit_Atradius, 0) END)
            ) > 0.0001
        UNION ALL
        SELECT
            b.CpID,
            b.Counterparty,
            CAST(N''04'' AS NVARCHAR(2)),
            CAST(N''04 - Coface Intl'' AS NVARCHAR(32)),
            CAST(ISNULL(b.Cred_04, 0) AS DECIMAL(19, 4)),
            CAST(ISNULL(b.Limit_Coface_Int, 0) AS DECIMAL(19, 4)),
            CAST(0 AS BIT) AS Has_Pending_Request
        FROM Base b
        WHERE (@ProgramCoidFilter IS NULL OR LTRIM(RTRIM(@ProgramCoidFilter)) = N''04'')
          AND (
                (CASE WHEN ISNULL(b.Cred_04, 0) < 0 THEN -ISNULL(b.Cred_04, 0) ELSE ISNULL(b.Cred_04, 0) END)
              + (CASE WHEN ISNULL(b.Limit_Coface_Int, 0) < 0 THEN -ISNULL(b.Limit_Coface_Int, 0) ELSE ISNULL(b.Limit_Coface_Int, 0) END)
            ) > 0.0001
        /* TCU (COID 05) omitted — no CLM extract lane; Limit Overview TCU remains separate. */
    ) u
),
ReqBase AS (
    SELECT
        r.CustID,
        UPPER(LTRIM(RTRIM(ISNULL(r.Copap_Entity, N'''')))) AS EntU,
        UPPER(LTRIM(RTRIM(ISNULL(r.InsuranceCompany, N'''')))) AS InsU
    FROM ' + @Qp + N'.dbo.Requests r
    INNER JOIN AllCust ac ON ac.cid = r.CustID
    WHERE ISNULL(r.Cancelled, 0) = 0
      AND UPPER(LTRIM(RTRIM(ISNULL(r.ClosedStatus, N'''')))) <> N''COMPLETED''
),
LmPendingKeys AS (
    SELECT DISTINCT
        v.CustID,
        v.COID
    FROM ReqBase b
    CROSS APPLY (
        SELECT b.CustID, CAST(N''00'' AS NVARCHAR(2)) AS COID
        WHERE (b.EntU LIKE N''%COPAP INC%'' OR b.EntU LIKE N''%COPAP_INC%'') AND b.InsU = N''EDC''
        UNION ALL
        SELECT b.CustID, N''01''
        WHERE (b.EntU LIKE N''%COPAP TRADING%'' OR b.EntU LIKE N''%COPAP_TRADING%'')
          AND b.InsU IN (N''AIG'', N''ALLIANZ'')
        UNION ALL
        SELECT b.CustID, N''02''
        WHERE (b.EntU LIKE N''%COPAP EUROPE%'' OR b.EntU LIKE N''%COPAP_EUROPE%'')
          AND b.InsU LIKE N''COFACE%''
        UNION ALL
        SELECT b.CustID, N''03''
        WHERE (b.EntU LIKE N''%SIGMA TRADE FINANCE%'' OR b.EntU LIKE N''%SIGMA_TFI%'')
          AND b.InsU = N''ATRADIUS''
        UNION ALL
        SELECT b.CustID, N''04''
        WHERE (b.EntU LIKE N''%COPAP INTERNATIONAL%'' OR b.EntU LIKE N''%COPAP_INTL%'')
          AND b.InsU LIKE N''COFACE%''
    ) v
),
LmEnriched AS (
    SELECT
        m.CustomerID,
        m.CustomerName,
        m.COID,
        m.ProgramLabel,
        m.CietradeLimit,
        m.InsuranceExtractSum,
        CAST(CASE WHEN pk.CustID IS NOT NULL THEN 1 ELSE 0 END AS BIT) AS Has_Pending_Request,
        CAST(ISNULL(m.InsuranceExtractSum, 0) - ISNULL(m.CietradeLimit, 0) AS DECIMAL(19, 4)) AS TotalDifference,
        CAST(CASE WHEN ISNULL(m.CietradeLimit, 0) > 0.0001 THEN 1 ELSE 0 END AS BIT) AS Has_Cietrade_Limit,
        CAST(CASE WHEN ISNULL(m.InsuranceExtractSum, 0) > 0.0001 THEN 1 ELSE 0 END AS BIT) AS Has_Insurance_Extract
    FROM Mon m
    LEFT JOIN LmPendingKeys pk ON pk.CustID = m.CustomerID AND pk.COID = m.COID
)
SELECT
        z.CustomerID,
        z.CustomerName,
        z.COID,
        z.ProgramLabel,
        z.CietradeLimit,
        z.InsuranceExtractSum,
        z.TotalDifference,
        z.Has_Pending_Request,
        z.Has_Cietrade_Limit,
        z.Has_Insurance_Extract
    INTO #LmEntityFiltered
FROM LmEnriched z
WHERE
      ((CASE WHEN ISNULL(z.CietradeLimit, 0) < 0 THEN -ISNULL(z.CietradeLimit, 0) ELSE ISNULL(z.CietradeLimit, 0) END)
          + (CASE WHEN ISNULL(z.InsuranceExtractSum, 0) < 0 THEN -ISNULL(z.InsuranceExtractSum, 0) ELSE ISNULL(z.InsuranceExtractSum, 0) END)) > 0.0001
  AND (@OnlyMismatch = 0 OR (ISNULL(z.TotalDifference, 0) > 0.0001 OR ISNULL(z.TotalDifference, 0) < -0.0001))
  AND (@CustomerNameLike IS NULL OR z.CustomerName LIKE @CustomerNameLike)
  AND (
        @DifferenceSign IS NULL
        OR (@DifferenceSign = N''positive'' AND ISNULL(z.TotalDifference, 0) > 0.0001)
        OR (@DifferenceSign = N''negative'' AND ISNULL(z.TotalDifference, 0) < -0.0001)
      )
  AND (
        @ExcludePending = 0
        OR ISNULL(z.Has_Pending_Request, 0) = 0
      )
  AND (
        @InsurerFilter IS NULL
        OR (UPPER(LTRIM(RTRIM(@InsurerFilter))) = N''EDC'' AND z.COID = N''00'')
        OR (UPPER(LTRIM(RTRIM(@InsurerFilter))) = N''AIG'' AND z.COID = N''01'')
        OR (UPPER(LTRIM(RTRIM(@InsurerFilter))) = N''ALLIANZ'' AND z.COID = N''01'')
        OR (UPPER(LTRIM(RTRIM(@InsurerFilter))) = N''COFACE'' AND z.COID IN (N''02'', N''04''))
        OR (UPPER(LTRIM(RTRIM(@InsurerFilter))) = N''ATRADIUS'' AND z.COID = N''03'')
      )@@EXCL_MARKER@@;

IF (@SnapshotPersist = 1 AND OBJECT_ID(N''dbo.CL_LimitMonitoring_Snapshot'', N''U'') IS NOT NULL)
BEGIN
    BEGIN TRY
        BEGIN TRANSACTION;
        TRUNCATE TABLE dbo.CL_LimitMonitoring_Snapshot;
        INSERT INTO dbo.CL_LimitMonitoring_Snapshot (
            CustomerID,
            CustomerName,
            COID,
            ProgramLabel,
            CietradeLimit,
            InsuranceExtractSum,
            TotalDifference,
            Has_Pending_Request,
            Has_Cietrade_Limit,
            Has_Insurance_Extract
        )
        SELECT
            CustomerID,
            CustomerName,
            COID,
            ProgramLabel,
            CietradeLimit,
            InsuranceExtractSum,
            TotalDifference,
            Has_Pending_Request,
            Has_Cietrade_Limit,
            Has_Insurance_Extract
        FROM #LmEntityFiltered;
        COMMIT TRANSACTION;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;
        THROW;
    END CATCH;
END;

SELECT CAST(COUNT_BIG(1) AS INT) AS TotalRows FROM #LmEntityFiltered;

IF (@SnapshotPersist = 0)
BEGIN
    SELECT
        CustomerID,
        CustomerName,
        CAST(COID AS NVARCHAR(2)) AS COID,
        ProgramLabel,
        CietradeLimit,
        InsuranceExtractSum,
        TotalDifference,
        Has_Pending_Request,
        Has_Cietrade_Limit,
        Has_Insurance_Extract
    FROM #LmEntityFiltered
    ORDER BY
        CASE WHEN TotalDifference < 0 THEN -TotalDifference WHEN TotalDifference IS NULL THEN 0 ELSE TotalDifference END DESC,
        CustomerName,
        COID
    OFFSET @OffsetRows ROWS FETCH NEXT @FetchRows ROWS ONLY;
END;

IF OBJECT_ID(N''tempdb..#LmEntityFiltered'', N''U'') IS NOT NULL DROP TABLE #LmEntityFiltered;
';

    SET @sql = REPLACE(@sql, N'@@EXCL_MARKER@@', ISNULL(@exclFrag, N''));

    DECLARE @parm nvarchar(800) =
        N'@CustomerNameLike nvarchar(300),
@ProgramCoidFilter nchar(2),
@OnlyMismatch bit,
@DifferenceSign nvarchar(20),
@InsurerFilter nvarchar(30),
@ExcludePending bit,
@OffsetRows int,
@FetchRows int,
@SnapshotPersist bit';

    EXECUTE sys.sp_executesql @sql, @parm,
        @CustomerNameLike = @CustomerNameLike,
        @ProgramCoidFilter = @ProgramCoidFilter,
        @OnlyMismatch = @OnlyMismatch,
        @DifferenceSign = @DifferenceSign,
        @InsurerFilter = @InsurerFilter,
        @ExcludePending = @ExcludePending,
        @OffsetRows = @OffsetRows,
        @FetchRows = @FetchRows,
        @SnapshotPersist = @SnapshotPersist;
END
GO

/*
  Further performance (where you can help on the SQL Server side)
  - Run sql/Debug_LimitMonitoring_Perf.sql with STATISTICS IO ON and an actual execution plan; highest logical-read
    tables are the first place to add or tune indexes.
  - After large extract imports, UPDATE STATISTICS on the CreditInsurance_*_Extract tables (and Customer_identification).
  - Optional nonclustered indexes on extract predicates (validate with the plan — no one-size-fits-all):
      AIG/EDC: lead key on normalized CID (or persistent computed column for LTRIM/RTRIM(CID)) if scans dominate.
      Allianz: Identifier; Atradius: Buyer_Id; Coface: Easy_No; name-based fallbacks may still require scans unless
      data hygiene enables narrower keys.
  - dbo.Requests: a nonclustered index on CustID, filtered or including (Cancelled, ClosedStatus, Copap_Entity,
    InsuranceCompany), speeds ReqBase (join from AllCust to Requests).
*/
