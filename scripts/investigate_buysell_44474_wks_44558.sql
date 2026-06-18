/*
  Diagnostic: relate BuySell 44474 vs WKS / worksheet 44558 (and order 39705 from screenshots).

  Run against the same SQL Server database your COPAP procedures use (often cietrade).
  Use the Cietrade database (Accounting); if your catalog name differs, replace [cietrade] below.

  This does NOT assume BuySell.WksNo exists; section 8 lists columns whose names contain "Wks"
  so you can extend filters after you confirm the real worksheet column.
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

DECLARE @BuySellNo   VARCHAR(24) = '44474';   -- header buy/sell from screenshot
DECLARE @WksOrLedger VARCHAR(24) = '44558';   -- "WKS#" / worksheet from screenshot
DECLARE @OrderNo     VARCHAR(24) = '39705';   -- ORDER# from purchase screenshot (often REFPONo)

/* -------------------------------------------------------------------------
   1) BuySell: exact key + any row starting with 44474 (e.g. display keys)
------------------------------------------------------------------------- */
SELECT 'BuySell — BuySellNo = @BuySellNo' AS Section, bs.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

SELECT 'BuySell — BuySellNo LIKE 44474%' AS Section, bs.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
WHERE bs.BuySellNo LIKE @BuySellNo + '%';

/* Is 44558 itself a separate BuySell header? (explains two "numbers" for one deal.) */
SELECT 'BuySell — BuySellNo = @WksOrLedger' AS Section, bs.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@WksOrLedger));

/* Order link (purchase side often REFPONo; sales REFSONo) */
SELECT 'BuySell — REFPONo / REFSONo match @OrderNo' AS Section, bs.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
WHERE LTRIM(RTRIM(bs.REFPONo)) = LTRIM(RTRIM(@OrderNo))
   OR LTRIM(RTRIM(bs.REFSONo)) = LTRIM(RTRIM(@OrderNo));

/* -------------------------------------------------------------------------
   2) GPLedger: all rows tied to either identifier (if both are BuySellNo values)
------------------------------------------------------------------------- */
SELECT 'GPLedger — BuySellNo in (44474, 44558)' AS Section, gl.*
FROM cietrade.dbo.GPLedger AS gl WITH (NOLOCK)
WHERE LTRIM(RTRIM(gl.BuySellNo)) IN (LTRIM(RTRIM(@BuySellNo)), LTRIM(RTRIM(@WksOrLedger)))
ORDER BY gl.BuySellNo, gl.LedgerID;

/* -------------------------------------------------------------------------
   3) Payables (inventory purchase / AP lines)
------------------------------------------------------------------------- */
SELECT 'Payables — buysellno = 44474' AS Section, p.*
FROM cietrade.dbo.payables AS p WITH (NOLOCK)
WHERE LTRIM(RTRIM(p.buysellno)) = LTRIM(RTRIM(@BuySellNo));

SELECT 'Payables — buysellno = 44558' AS Section, p.*
FROM cietrade.dbo.payables AS p WITH (NOLOCK)
WHERE LTRIM(RTRIM(p.buysellno)) = LTRIM(RTRIM(@WksOrLedger));

/* -------------------------------------------------------------------------
   4) WKSDELIVERY (freight/expense; joins BuySell on Buysellno in your ledger proc)
------------------------------------------------------------------------- */
SELECT 'WKSDELIVERY — Buysellno = 44474' AS Section, wd.*
FROM cietrade.dbo.WKSDELIVERY AS wd WITH (NOLOCK)
WHERE LTRIM(RTRIM(wd.Buysellno)) = LTRIM(RTRIM(@BuySellNo));

/* If your build stores worksheet id on WKSDELIVERY, try uncommenting after you see section 8:
WHERE LTRIM(RTRIM(wd.Buysellno)) = LTRIM(RTRIM(@BuySellNo))
   OR LTRIM(RTRIM(wd.WksNo)) = LTRIM(RTRIM(@WksOrLedger));
*/

/* -------------------------------------------------------------------------
   5) Receipt (used in intercompany journal)
------------------------------------------------------------------------- */
IF OBJECT_ID(N'cietrade.dbo.Receipt', N'U') IS NOT NULL
BEGIN
    SELECT 'Receipt — BuySellNo = 44474' AS Section, r.*
    FROM cietrade.dbo.Receipt AS r WITH (NOLOCK)
    WHERE LTRIM(RTRIM(r.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));
END;

/* -------------------------------------------------------------------------
   6) One-row summary: do 44474 and 44558 both exist as BuySellNo?
      (If yes, your "WKS" view may be labeling BuySellNo 44558 while detail shows 44474+suffix.)
------------------------------------------------------------------------- */
SELECT
    CASE WHEN EXISTS (SELECT 1 FROM cietrade.dbo.BuySell WITH (NOLOCK) WHERE LTRIM(RTRIM(BuySellNo)) = LTRIM(RTRIM(@BuySellNo)))  THEN 1 ELSE 0 END AS BuySellExists_44474,
    CASE WHEN EXISTS (SELECT 1 FROM cietrade.dbo.BuySell WITH (NOLOCK) WHERE LTRIM(RTRIM(BuySellNo)) = LTRIM(RTRIM(@WksOrLedger))) THEN 1 ELSE 0 END AS BuySellExists_44558,
    (SELECT COUNT(*) FROM cietrade.dbo.GPLedger WITH (NOLOCK) WHERE LTRIM(RTRIM(BuySellNo)) = LTRIM(RTRIM(@BuySellNo)))   AS GPLedgerRows_44474,
    (SELECT COUNT(*) FROM cietrade.dbo.GPLedger WITH (NOLOCK) WHERE LTRIM(RTRIM(BuySellNo)) = LTRIM(RTRIM(@WksOrLedger))) AS GPLedgerRows_44558;

/* -------------------------------------------------------------------------
   7) Counterparty sanity check (COPAP USA / COPAP TRADING from screenshot)
------------------------------------------------------------------------- */
SELECT cp.CPID, cp.CompanyNm, cp.IsInterCompany
FROM cietrade.dbo.Counterparty AS cp WITH (NOLOCK)
WHERE cp.CPID IN ('3786', '1')  -- adjust if your CPIDs differ
   OR cp.CompanyNm LIKE '%COPAP USA%'
   OR cp.CompanyNm LIKE '%COPAP TRADING%';

/* -------------------------------------------------------------------------
   8) Schema discovery: columns containing "Wks" / "Work" / "Sheet" on key tables
      Use results to filter on the real worksheet column for 44558.
      (Run in a database that can resolve cietrade.INFORMATION_SCHEMA, or
       replace cietrade with your linked catalog name.)
------------------------------------------------------------------------- */
SELECT
    c.TABLE_SCHEMA,
    c.TABLE_NAME,
    c.COLUMN_NAME,
    c.DATA_TYPE,
    c.CHARACTER_MAXIMUM_LENGTH
FROM cietrade.INFORMATION_SCHEMA.COLUMNS AS c
WHERE c.TABLE_SCHEMA = N'dbo'
  AND c.TABLE_NAME IN (
        N'BuySell', N'WKSDELIVERY', N'GPLedger', N'payables', N'Receipt', N'wksSalesTax'
      )
  AND (
        c.COLUMN_NAME LIKE '%Wks%'
        OR c.COLUMN_NAME LIKE '%Work%'
        OR c.COLUMN_NAME LIKE '%Sheet%'
      )
ORDER BY c.TABLE_NAME, c.COLUMN_NAME;

/*
  -------------------------------------------------------------------------
  Optional: same script against another database if your environment splits data:
  USE Cietrade;  -- then re-run sections 1–6 as needed.
  -------------------------------------------------------------------------
*/
