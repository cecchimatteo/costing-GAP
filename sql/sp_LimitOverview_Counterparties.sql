$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$overview = Join-Path $root 'sp_LimitOverview_Counterparties.sql'
$outSql = Join-Path $root 'sp_LimitMonitoring_ByCopapEntity.sql'

$ov = @(Get-Content -LiteralPath $overview)

# Verbatim overview dynamic batch head: lines 73–317 (1-based) = DECLARE @sql ... through line before "    ) cf_int"
if ($ov.Count -lt 317) { throw "Overview file too short" }
$headChunk = ($ov[72..315] -join "`r`n")

# Same closing as overview's Base CTE, but comma so Mon can follow in the same WITH.
$cfAndMonOpen = @'
    ) cf_int' + @tcuApply + CHAR(10) + N')' + N',' + N'
Mon AS (
'@

# Logical SQL for Mon + rest (this text is exactly what sp_executesql should execute for this segment).
$logicalTail = @'
    SELECT
        b.CpID AS CustomerID,
        b.Counterparty AS CustomerName,
        CAST(
            CASE
                WHEN NULLIF(LTRIM(RTRIM(b.COID_Normalized)), N'') IS NULL THEN REPLICATE(NCHAR(32), 2)
                ELSE RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(b.COID_Normalized AS NVARCHAR(10)))), 2)
            END
        AS NCHAR(2)) AS COID,
        CAST(N'Overview' AS NVARCHAR(32)) AS ProgramLabel,
        CAST(
            ISNULL(b.Cred_00, 0) + ISNULL(b.Cred_01, 0) + ISNULL(b.Cred_02, 0)
            + ISNULL(b.Cred_03, 0) + ISNULL(b.Cred_04, 0) + ISNULL(b.Cred_05, 0)
            AS DECIMAL(19, 4)
        ) AS CietradeLimit,
        CAST(
            ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0) + ISNULL(b.Limit_Atradius, 0)
            + ISNULL(b.Limit_EDC, 0) + ISNULL(b.Limit_Coface_EU, 0) + ISNULL(b.Limit_Coface_Int, 0)
            + ISNULL(b.Limit_TCU_raw, 0)
            AS DECIMAL(19, 4)
        ) AS InsuranceExtractSum,
        CAST(
            CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM ' + @Qp + N'.dbo.Requests r
                    WHERE r.CustID = b.CpID
                      AND ISNULL(r.Finalized, N'NO') = N'NO'
                      AND ISNULL(r.Cancelled, 0) = 0
                )
                THEN 1
                ELSE 0
            END AS BIT
        ) AS Has_Pending_Request
    FROM Base b
    WHERE (
            @ProgramCoidFilter IS NULL
            OR (
                LTRIM(RTRIM(@ProgramCoidFilter)) = N'00'
                AND (
                    (CASE WHEN ISNULL(b.Cred_00, 0) < 0 THEN -ISNULL(b.Cred_00, 0) ELSE ISNULL(b.Cred_00, 0) END)
                  + (CASE WHEN ISNULL(b.Limit_EDC, 0) < 0 THEN -ISNULL(b.Limit_EDC, 0) ELSE ISNULL(b.Limit_EDC, 0) END)
                ) > 0.0001
            )
            OR (
                LTRIM(RTRIM(@ProgramCoidFilter)) = N'01'
                AND (
                    (CASE WHEN ISNULL(b.Cred_01, 0) < 0 THEN -ISNULL(b.Cred_01, 0) ELSE ISNULL(b.Cred_01, 0) END)
                  + (CASE WHEN ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0) < 0
                          THEN -(ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0))
                          ELSE ISNULL(b.Limit_AIG, 0) + ISNULL(b.Limit_Allianz, 0) END)
                ) > 0.0001
            )
            OR (
                LTRIM(RTRIM(@ProgramCoidFilter)) = N'02'
                AND (
                    (CASE WHEN ISNULL(b.Cred_02, 0) < 0 THEN -ISNULL(b.Cred_02, 0) ELSE ISNULL(b.Cred_02, 0) END)
                  + (CASE WHEN ISNULL(b.Limit_Coface_EU, 0) < 0 THEN -ISNULL(b.Limit_Coface_EU, 0) ELSE ISNULL(b.Limit_Coface_EU, 0) END)
                ) > 0.0001
            )
            OR (
                LTRIM(RTRIM(@ProgramCoidFilter)) = N'03'
                AND (
                    (CASE WHEN ISNULL(b.Cred_03, 0) < 0 THEN -ISNULL(b.Cred_03, 0) ELSE ISNULL(b.Cred_03, 0) END)
                  + (CASE WHEN ISNULL(b.Limit_Atradius, 0) < 0 THEN -ISNULL(b.Limit_Atradius, 0) ELSE ISNULL(b.Limit_Atradius, 0) END)
                ) > 0.0001
            )
            OR (
                LTRIM(RTRIM(@ProgramCoidFilter)) = N'04'
                AND (
                    (CASE WHEN ISNULL(b.Cred_04, 0) < 0 THEN -ISNULL(b.Cred_04, 0) ELSE ISNULL(b.Cred_04, 0) END)
                  + (CASE WHEN ISNULL(b.Limit_Coface_Int, 0) < 0 THEN -ISNULL(b.Limit_Coface_Int, 0) ELSE ISNULL(b.Limit_Coface_Int, 0) END)
                ) > 0.0001
            )
            OR (
                LTRIM(RTRIM(@ProgramCoidFilter)) = N'05'
                AND (
                    (CASE WHEN ISNULL(b.Cred_05, 0) < 0 THEN -ISNULL(b.Cred_05, 0) ELSE ISNULL(b.Cred_05, 0) END)
                  + (CASE WHEN ISNULL(b.Limit_TCU_raw, 0) < 0 THEN -ISNULL(b.Limit_TCU_raw, 0) ELSE ISNULL(b.Limit_TCU_raw, 0) END)
                ) > 0.0001
            )
        )
),
LmEnriched AS (
    SELECT
        m.CustomerID,
        m.CustomerName,
        m.COID,
        m.ProgramLabel,
        m.CietradeLimit,
        m.InsuranceExtractSum,
        m.Has_Pending_Request,
        CAST(ISNULL(m.InsuranceExtractSum, 0) - ISNULL(m.CietradeLimit, 0) AS DECIMAL(19, 4)) AS TotalDifference,
        CAST(CASE WHEN ISNULL(m.CietradeLimit, 0) > 0.0001 THEN 1 ELSE 0 END AS BIT) AS Has_Cietrade_Limit,
        CAST(CASE WHEN ISNULL(m.InsuranceExtractSum, 0) > 0.0001 THEN 1 ELSE 0 END AS BIT) AS Has_Insurance_Extract
    FROM Mon m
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
        OR (@DifferenceSign = N'positive' AND ISNULL(z.TotalDifference, 0) > 0.0001)
        OR (@DifferenceSign = N'negative' AND ISNULL(z.TotalDifference, 0) < -0.0001)
      );

SELECT CAST(COUNT_BIG(1) AS INT) AS TotalRows FROM #LmEntityFiltered;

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
FROM #LmEntityFiltered
ORDER BY
    CASE WHEN TotalDifference < 0 THEN -TotalDifference WHEN TotalDifference IS NULL THEN 0 ELSE TotalDifference END DESC,
    CustomerName,
    COID
OFFSET @OffsetRows ROWS FETCH NEXT @FetchRows ROWS ONLY;

IF OBJECT_ID(N'tempdb..#LmEntityFiltered', N'U') IS NOT NULL DROP TABLE #LmEntityFiltered;
'@

# Requests table must use dynamic DB name like the overview extracts; split so only that part + escapes are special.
$logicalTail = $logicalTail -replace "FROM ' \+ @Qp \+ N'\.dbo\.Requests", 'FROM {{QP_REQUESTS}}'

$tailForOverviewInterior = $logicalTail.Replace("'", "''")
$tailForOverviewInterior = $tailForOverviewInterior.Replace('{{QP_REQUESTS}}', ''' + @Qp + N''.dbo.Requests')

# Assemble the middle part that sits inside DECLARE @sql = N' ... ';
$middle = $cfAndMonOpen + $tailForOverviewInterior

# Full @sql assignment body (overview-compatible escaping throughout).
$sqlAssign = $headChunk + "`r`n" + $middle + "`r`n'"

$procPreamble = @'
/*
  Limit monitoring: same "Base" CTE as dbo.sp_LimitOverview_Counterparties (verbatim batch text), then Mon → LmEnriched.

  Deploy to COPAP (e.g. Risk_Management_Copap).

  Returns two result sets per limit_monitoring_service.py: (1) TotalRows (2) paged rows.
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
    @DifferenceSign        nvarchar(20) = NULL,
    @OffsetRows            int           = 0,
    @FetchRows             int           = 50
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @Qm   nvarchar(260) = QUOTENAME(@MasterDb);
    DECLARE @Qp   nvarchar(260) = QUOTENAME(@CopapDb);
    DECLARE @Qct  nvarchar(260) = QUOTENAME(@CietradeDb);

    DECLARE @CreditQ nvarchar(512) = QUOTENAME(@CietradeDb) + N'.dbo.' + QUOTENAME(N'Credit');
    DECLARE @CreditDepQ nvarchar(512) = QUOTENAME(@CietradeDb) + N'.dbo.' + QUOTENAME(N'CreditDepartment');
    IF OBJECT_ID(@CreditQ, N'U') IS NULL
        OR OBJECT_ID(@CreditDepQ, N'U') IS NULL
    BEGIN
        RAISERROR(
            N'Limit monitoring expects %s.dbo.Credit and CreditDepartment. Check @CietradeDb.',
            16,
            1,
            @CietradeDb
        );
        RETURN;
    END;

    DECLARE @tcuSelect nvarchar(500);
    DECLARE @tcuApply  nvarchar(max);

    IF @IncludeTcuExtract = 1
    BEGIN
        SET @tcuSelect = N'CAST(ISNULL(tcu.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_TCU_raw';
        SET @tcuApply = N'
OUTER APPLY (
    SELECT SUM(ISNULL(e.Credit_limit, 0) + ISNULL(e.Total_limit, 0)) AS SumLimit
    FROM ' + @Qp + N'.dbo.CreditInsurance_TCU_Extract e
    WHERE (ISNULL(e.Credit_limit, 0) <> 0 OR ISNULL(e.Total_limit, 0) <> 0)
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
) tcu';
    END
    ELSE
    BEGIN
        SET @tcuSelect = N'CAST(0 AS DECIMAL(19, 4)) AS Limit_TCU_raw';
        SET @tcuApply = N'';
    END;

    IF OBJECT_ID(N'tempdb..#LmEntityFiltered', N'U') IS NOT NULL
        DROP TABLE #LmEntityFiltered;

'@

$procEpilogue = @'

    DECLARE @parm nvarchar(600) =
        N'@CustomerNameLike nvarchar(300),
@ProgramCoidFilter nchar(2),
@OnlyMismatch bit,
@DifferenceSign nvarchar(20),
@OffsetRows int,
@FetchRows int';

    EXECUTE sys.sp_executesql @sql,
        @parm,
        @CustomerNameLike = @CustomerNameLike,
        @ProgramCoidFilter = @ProgramCoidFilter,
        @OnlyMismatch = @OnlyMismatch,
        @DifferenceSign = @DifferenceSign,
        @OffsetRows = @OffsetRows,
        @FetchRows = @FetchRows;
END
GO
'@

$indent = '    DECLARE @sql nvarchar(max) = N''';
# Re-open: preamble ends with newline; we need "    DECLARE @sql nvarchar(max) = N'" + content + "';"
# $sqlAssign already includes leading from overview: "    DECLARE @sql nvarchar(max) = N'" from line 73... 

Wait - $headChunk includes line 73 `DECLARE @sql nvarchar(max) = N'` 
So $sqlAssign = headChunk + middle + `'` 
Actually $headChunk ends with line 317 `            )` - without line 318 `    ) cf_int`

Let me verify overview lines 315-318:
316: AND LTRIM...
317:                )
318:            )
319:    ) cf_int

So line 317 is `                )` - closing OR branch
Line 318: `            )` - closing AND
We need through 318 before cf_int!

Overview:
315|                    AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
316|                )
317|            )
318|            )
319|    ) cf_int

Actually read again - line 316-319 from earlier offset 305 read:
```
   318|            )
   319|    ) cf_int' + @tcuApply
```

So 318 is `            )` - 8 spaces?
I'll re-read 310-320



Read