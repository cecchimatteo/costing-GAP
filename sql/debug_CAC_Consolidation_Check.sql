/*
  Debug SQL for costing-accounting-comparison consolidation issues.

  Purpose:
    1) Show which FinalBuySellNo a worksheet belongs to in cache cluster output.
    2) Detect members assigned to multiple finals.
    3) Inspect manual IC links + related-worksheet mapping for target worksheet IDs.
*/

USE [Risk_Management_Copap];
GO

DECLARE @PeriodFrom DATE = '2026-03-01';
DECLARE @PeriodTo   DATE = '2026-03-31';

/* Put suspect worksheet IDs here (from UI rows that should have consolidated). */
DECLARE @Suspect TABLE (BuySellNo VARCHAR(24) PRIMARY KEY);
INSERT INTO @Suspect (BuySellNo)
VALUES ('45877'), ('45878');

PRINT N'--- A) Cache rows (final + member) for suspect IDs ---';
SELECT
    m.FinalBuySellNo,
    m.MemberWksNo,
    m.TradeType,
    m.CompanyNm,
    m.TotalSales,
    m.TotalPurchase,
    m.Commission,
    m.CreditInsurance,
    m.OtherAmount,
    m.LcFees
FROM dbo.Costing_FinalWKS_Member_Profitability_Cietrade AS m WITH (NOLOCK)
WHERE m.PeriodFrom = @PeriodFrom
  AND m.PeriodTo = @PeriodTo
  AND (
        EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = LTRIM(RTRIM(m.MemberWksNo)))
     OR EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = LTRIM(RTRIM(m.FinalBuySellNo)))
  )
ORDER BY m.MemberWksNo, m.FinalBuySellNo;

PRINT N'--- B) Members assigned to multiple finals (should be zero after consolidation fix) ---';
SELECT
    LTRIM(RTRIM(m.MemberWksNo)) AS MemberWksNo,
    COUNT(DISTINCT LTRIM(RTRIM(m.FinalBuySellNo))) AS FinalCount
FROM dbo.Costing_FinalWKS_Member_Profitability_Cietrade AS m WITH (NOLOCK)
WHERE m.PeriodFrom = @PeriodFrom
  AND m.PeriodTo = @PeriodTo
GROUP BY LTRIM(RTRIM(m.MemberWksNo))
HAVING COUNT(DISTINCT LTRIM(RTRIM(m.FinalBuySellNo))) > 1
ORDER BY FinalCount DESC, MemberWksNo;

PRINT N'--- C) Manual IC link table rows for suspects ---';
SELECT
    LTRIM(RTRIM(l.FinalBuySellNo)) AS FinalBuySellNo,
    LTRIM(RTRIM(l.ICBuySellNo)) AS ICBuySellNo,
    l.CreatedAtUtc,
    l.CreatedBy
FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
WHERE EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = LTRIM(RTRIM(l.FinalBuySellNo)))
   OR EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = LTRIM(RTRIM(l.ICBuySellNo)))
ORDER BY FinalBuySellNo, ICBuySellNo;

PRINT N'--- D) Related worksheet rows feeding consolidation for suspects ---';
SELECT
    LTRIM(RTRIM(rw.BuySellNo)) AS BuySellNo,
    rw.FinalRelatedWorksheetNumeric,
    rw.RelatedWorksheetNumeric,
    rw.ManualRelatedWorksheetNumeric,
    rw.Interco1_Customer,
    rw.Interco2_Customer,
    rw.RelNoExists
FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
WHERE EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = LTRIM(RTRIM(rw.BuySellNo)))
   OR EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = CAST(rw.FinalRelatedWorksheetNumeric AS VARCHAR(24)))
ORDER BY rw.BuySellNo;

PRINT N'--- E) Final table presence for suspect IDs ---';
SELECT
    LTRIM(RTRIM(f.BuySellNo)) AS FinalBuySellNo,
    f.InvoiceMasterID,
    f.LastRefreshedUtc
FROM dbo.BuySell_FinalWKS_Cietrade AS f WITH (NOLOCK)
WHERE EXISTS (SELECT 1 FROM @Suspect s WHERE s.BuySellNo = LTRIM(RTRIM(f.BuySellNo)))
ORDER BY f.BuySellNo;
