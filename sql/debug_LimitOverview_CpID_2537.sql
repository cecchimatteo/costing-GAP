/*
  Diagnostics for limit overview / CPID 2537 (adjust @CpID and database names).

  Mirrors dbo.sp_LimitOverview_Counterparties:
    @MasterDb   — Customer_Master
    @CopapDb    — Customer_identification + insurance extracts
    @CietradeDb — Credit, CreditDepartment, Counterparty, BuySell, PO
*/

DECLARE @CpID INT = 2537;

DECLARE @MasterDb   sysname = N'Risk_management';        -- Customer_Master
DECLARE @CopapDb    sysname = N'Risk_Management_Copap';  -- Customer_identification, extracts
DECLARE @CietradeDb sysname = N'Cietrade';               -- or your CIETRADE_DATABASE

DECLARE @Qm  nvarchar(260) = QUOTENAME(@MasterDb);
DECLARE @Qp  nvarchar(260) = QUOTENAME(@CopapDb);
DECLARE @Qct nvarchar(260) = QUOTENAME(@CietradeDb);

/* ----- 1) Cietrade: raw Credit + CreditDepartment (same filters as CreditLim in the proc) ----- */
PRINT N'--- 1) Credit + CreditDepartment (approved, CreditLimit > 1 treated as 0 in pivot if <=1) ---';

DECLARE @sql1 nvarchar(max) = N'
SELECT
    c.ProtocolID,
    c.CpID,
    c.Status AS CreditStatus,
    cd.COID AS COID_Raw,
    RIGHT(REPLICATE(N''0'', 2) + LTRIM(RTRIM(CAST(ISNULL(cd.COID, N'''') AS NVARCHAR(20)))), 2) AS COID_Norm,
    cd.CreditLimit,
    cd.CurCode
FROM ' + @Qct + N'.dbo.Credit c
INNER JOIN ' + @Qct + N'.dbo.CreditDepartment cd ON cd.ProtocolID = c.ProtocolID
WHERE TRY_CAST(LTRIM(RTRIM(CAST(c.CpID AS NVARCHAR(50)))) AS INT) = @CpID
ORDER BY c.ProtocolID, COID_Norm;
';
EXEC sys.sp_executesql @sql1, N'@CpID INT', @CpID = @CpID;

/* ----- 2) Pivot like CreditLim (Cred_00 .. Cred_05) ----- */
DECLARE @sql2 nvarchar(max) = N'
;WITH z AS (
    SELECT
        TRY_CAST(LTRIM(RTRIM(CAST(c.CpID AS NVARCHAR(50)))) AS INT) AS cid,
        RIGHT(REPLICATE(N''0'', 2) + LTRIM(RTRIM(CAST(ISNULL(cd.COID, N'''') AS NVARCHAR(20)))), 2) AS co,
        CASE
            WHEN ISNULL(cd.CreditLimit, 0) <= 1 THEN CAST(0 AS DECIMAL(19, 4))
            ELSE CAST(cd.CreditLimit AS DECIMAL(19, 4))
        END AS cl
    FROM ' + @Qct + N'.dbo.Credit c
    INNER JOIN ' + @Qct + N'.dbo.CreditDepartment cd ON cd.ProtocolID = c.ProtocolID
    WHERE TRY_CAST(LTRIM(RTRIM(CAST(c.CpID AS NVARCHAR(50)))) AS INT) = @CpID
      AND LOWER(LTRIM(RTRIM(ISNULL(c.Status, N'''')))) = N''approved''
)
SELECT
    cid,
    CAST(SUM(CASE WHEN co = N''00'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_00,
    CAST(SUM(CASE WHEN co = N''01'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_01,
    CAST(SUM(CASE WHEN co = N''02'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_02,
    CAST(SUM(CASE WHEN co = N''03'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_03,
    CAST(SUM(CASE WHEN co = N''04'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_04,
    CAST(SUM(CASE WHEN co = N''05'' THEN cl ELSE 0 END) AS DECIMAL(19, 4)) AS Cred_05
FROM z
GROUP BY cid;
';
EXEC sys.sp_executesql @sql2, N'@CpID INT', @CpID = @CpID;

/* ----- 3) All Credit rows for this CpID regardless of status (see if status blocks pivot) ----- */
DECLARE @sql3 nvarchar(max) = N'
SELECT c.ProtocolID, c.CpID, c.Status, COUNT(*) AS DeptRows
FROM ' + @Qct + N'.dbo.Credit c
INNER JOIN ' + @Qct + N'.dbo.CreditDepartment cd ON cd.ProtocolID = c.ProtocolID
WHERE TRY_CAST(LTRIM(RTRIM(CAST(c.CpID AS NVARCHAR(50)))) AS INT) = @CpID
GROUP BY c.ProtocolID, c.CpID, c.Status
ORDER BY c.ProtocolID;
';
EXEC sys.sp_executesql @sql3, N'@CpID INT', @CpID = @CpID;

/* ----- 4) COPAP: Customer_identification ----- */
DECLARE @sql4 nvarchar(max) = N'
SELECT ci.*
FROM ' + @Qp + N'.dbo.Customer_identification ci
WHERE ci.CustID = @CpID;
';
EXEC sys.sp_executesql @sql4, N'@CpID INT', @CpID = @CpID;

/* ----- 5) Master: Customer_Master (COID, Internal_Limit) ----- */
DECLARE @sql5 nvarchar(max) = N'
SELECT cm.CustomerID, cm.CustomerName, cm.COID, cm.Internal_Limit, cm.AIG_ID, cm.Atradius_ID
FROM ' + @Qm + N'.dbo.Customer_Master cm
WHERE TRY_CAST(LTRIM(RTRIM(CAST(cm.CustomerID AS NVARCHAR(100)))) AS INT) = @CpID;
';
EXEC sys.sp_executesql @sql5, N'@CpID INT', @CpID = @CpID;

/* ----- 6) Cietrade: Counterparty name ----- */
DECLARE @sql6 nvarchar(max) = N'
SELECT cp.CpID, cp.CompanyNm
FROM ' + @Qct + N'.dbo.Counterparty cp
WHERE TRY_CAST(LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(50)))) AS INT) = @CpID;
';
EXEC sys.sp_executesql @sql6, N'@CpID INT', @CpID = @CpID;

/* ----- 7) COPAP extract rollups — three separate SELECTs (avoids UNION/CTE parenthesis issues) ----- */
PRINT N'--- 7a) AIG extract rollup ---';

IF OBJECT_ID('tempdb..#ci_dbg') IS NOT NULL DROP TABLE #ci_dbg;
CREATE TABLE #ci_dbg (
    CustID INT,
    Company_Name NVARCHAR(500),
    AIG_ID NVARCHAR(200),
    Allianz_ID NVARCHAR(200),
    Atradius_ID NVARCHAR(120),
    EDC_ID NVARCHAR(200),
    Coface_ID NVARCHAR(120),
    TCU_ID NVARCHAR(200)
);

DECLARE @sql7a nvarchar(max) = N'
INSERT INTO #ci_dbg (CustID, Company_Name, AIG_ID, Allianz_ID, Atradius_ID, EDC_ID, Coface_ID, TCU_ID)
SELECT ci.CustID, ci.Company_Name, ci.AIG_ID, ci.Allianz_ID, ci.Atradius_ID, ci.EDC_ID, ci.Coface_ID, ci.TCU_ID
FROM ' + @Qp + N'.dbo.Customer_identification ci
WHERE ci.CustID = @CpID;
';
EXEC sys.sp_executesql @sql7a, N'@CpID INT', @CpID = @CpID;

IF NOT EXISTS (SELECT 1 FROM #ci_dbg)
    SELECT N'No Customer_identification row for this CustID' AS Msg;
ELSE
BEGIN
    DECLARE @sql7b nvarchar(max) = N'
    SELECT N''AIG'' AS Src, CAST(SUM(e.Total_limit) AS DECIMAL(19, 4)) AS SumLimit
    FROM ' + @Qp + N'.dbo.CreditInsurance_AIG_Extract e
    CROSS JOIN #ci_dbg ci
    WHERE e.Total_limit IS NOT NULL AND e.Total_limit > 0
      AND (
            (NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'''') IS NOT NULL AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
             AND LTRIM(RTRIM(ci.AIG_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))))
         OR (
                (NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'''') IS NULL OR NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NULL)
                AND NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
            )
        );
    ';
    EXEC sys.sp_executesql @sql7b;

    PRINT N'--- 7b) Allianz extract rollup ---';
    DECLARE @sql7c nvarchar(max) = N'
    SELECT N''Allianz'' AS Src, CAST(SUM(e.Credit_limit_amount) AS DECIMAL(19, 4)) AS SumLimit
    FROM ' + @Qp + N'.dbo.CreditInsurance_Allianz_Extract e
    CROSS JOIN #ci_dbg ci
    WHERE e.Credit_limit_amount IS NOT NULL AND e.Credit_limit_amount > 0
      AND (
            (NULLIF(LTRIM(RTRIM(ci.Allianz_ID)), N'''') IS NOT NULL AND NULLIF(LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200)))), N'''') IS NOT NULL
             AND LTRIM(RTRIM(ci.Allianz_ID)) = LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200)))))
         OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'''') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
            )
        );
    ';
    EXEC sys.sp_executesql @sql7c;

    PRINT N'--- 7c) TCU extract rollup ---';
    DECLARE @sql7d nvarchar(max) = N'
    SELECT N''TCU_extract'' AS Src, CAST(SUM(ISNULL(e.Credit_limit, 0) + ISNULL(e.Total_limit, 0)) AS DECIMAL(19, 4)) AS SumLimit
    FROM ' + @Qp + N'.dbo.CreditInsurance_TCU_Extract e
    CROSS JOIN #ci_dbg ci
    WHERE (ISNULL(e.Credit_limit, 0) <> 0 OR ISNULL(e.Total_limit, 0) <> 0)
      AND (
            (NULLIF(LTRIM(RTRIM(ci.TCU_ID)), N'''') IS NOT NULL AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'''') IS NOT NULL
             AND LTRIM(RTRIM(ci.TCU_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))))
         OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'''') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Buyer_Name)), N'''') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
            )
        );
    ';
    EXEC sys.sp_executesql @sql7d;
END;

DROP TABLE #ci_dbg;

/* ----- 8) Same row as the live proc (if deployed) ----- */
PRINT N'--- 8) Stored procedure output row (if dbo.sp_LimitOverview_Counterparties exists) ---';

IF OBJECT_ID(QUOTENAME(@CopapDb) + N'.dbo.sp_LimitOverview_Counterparties', N'P') IS NOT NULL
BEGIN
    /* INSERT #lo EXEC(@cmd): @cmd is a literal EXEC [Copap].dbo.proc … string (not sp_executesql). */
    IF OBJECT_ID('tempdb..#lo') IS NOT NULL DROP TABLE #lo;
    CREATE TABLE #lo (
        CpID INT, Counterparty NVARCHAR(500), Country NVARCHAR(200), Rating NVARCHAR(50), Industry NVARCHAR(200),
        COID NVARCHAR(10), Limit_AIG_Allianz DECIMAL(19, 4), Limit_Atradius DECIMAL(19, 4), Limit_EDC DECIMAL(19, 4),
        Limit_Coface_EU DECIMAL(19, 4), Limit_Coface_Int DECIMAL(19, 4), Limit_TCU DECIMAL(19, 4),
        Limit_Programs_Sum DECIMAL(19, 4), InsuranceLimit DECIMAL(19, 4),
        OutstandingBalance DECIMAL(19, 4), PendingInvoices DECIMAL(19, 4), OpenOrders DECIMAL(19, 4),
        PendingOpenSO DECIMAL(19, 4), TotalAmount DECIMAL(19, 4), AvailableLimit1 DECIMAL(19, 4), AvailableLimit2 DECIMAL(19, 4)
    );

    DECLARE @runProc nvarchar(max) =
          N'EXEC ' + @Qp + N'.dbo.sp_LimitOverview_Counterparties @MasterDb=' + QUOTENAME(@MasterDb, '''')
        + N', @CopapDb=' + QUOTENAME(@CopapDb, '''')
        + N', @CietradeDb=' + QUOTENAME(@CietradeDb, '''')
        + N', @IncludeTcuExtract=1';

    INSERT INTO #lo
    EXEC (@runProc);

    SELECT * FROM #lo WHERE CpID = @CpID;
    DROP TABLE #lo;
END
ELSE
    SELECT N'sp_LimitOverview_Counterparties not found on ' + @CopapDb AS Msg;
