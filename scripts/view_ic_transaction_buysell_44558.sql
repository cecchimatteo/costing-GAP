/*
  Underlying Cietrade tables for Intercompany Journal PURCHASES row (BuySell 44558).
  Same script for other WKS#/BuySellNo: see view_ic_transaction_buysell_45029.sql
  or change DECLARE @BuySellNo below.

  Run on the server that hosts cietrade (same as COPAP_IntercompanyTransactionJournal).

  Optional: paired BuySell 44474 — uncomment section 6 at file end.
*/

SET NOCOUNT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

DECLARE @BuySellNo VARCHAR(24) = '44558';

/* -------------------------------------------------------------------------
   1) BuySell — primary source for PURCHASES insert
------------------------------------------------------------------------- */
SELECT '1) cietrade.dbo.BuySell' AS Section, bs.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

/* -------------------------------------------------------------------------
   2) Counterparty — IC filter uses VendorID; names/CPID feed INTER-COMPANY / CUSTOMER
------------------------------------------------------------------------- */
SELECT '2a) Counterparty — VendorID (intercompany check)' AS Section, c.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
INNER JOIN cietrade.dbo.Counterparty AS c WITH (NOLOCK) ON bs.VendorID = c.CPID
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

SELECT '2b) Counterparty — CustID (for context)' AS Section, c.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
LEFT JOIN cietrade.dbo.Counterparty AS c WITH (NOLOCK) ON bs.CustID = c.CPID
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

/* -------------------------------------------------------------------------
   3) CompanyInfo — COID on BuySell feeds [VENDOR] column (CompanyDesc) and VENDOR ID
------------------------------------------------------------------------- */
SELECT '3) cietrade.dbo.CompanyInfo — book entity' AS Section, d.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
INNER JOIN cietrade.dbo.CompanyInfo AS d WITH (NOLOCK) ON bs.COID = d.COID
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

/* -------------------------------------------------------------------------
   4) Referrer / DBA — same joins as final SELECT (BUYER ID, SELLER ID, DBA Co)
------------------------------------------------------------------------- */
SELECT '4a) Referrer — ReferrerNo1 (BUYER ID)' AS Section, r.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
LEFT JOIN cietrade.dbo.Referrer AS r WITH (NOLOCK) ON bs.ReferrerNo1 = r.ReferrerNo
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

SELECT '4b) Referrer — ReferrerNo2 (SELLER ID)' AS Section, r.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
LEFT JOIN cietrade.dbo.Referrer AS r WITH (NOLOCK) ON bs.ReferrerNo2 = r.ReferrerNo
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

SELECT '4c) DBAAddress — DBAAddrID' AS Section, dba.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
LEFT JOIN cietrade.dbo.DBAAddress AS dba WITH (NOLOCK) ON bs.DBAAddrID = dba.CoAddrID
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

/* -------------------------------------------------------------------------
   5) Related detail (not used in PURCHASES IC insert, but same BuySell)
------------------------------------------------------------------------- */
IF OBJECT_ID(N'cietrade.dbo.payables', N'U') IS NOT NULL
    SELECT '5a) payables' AS Section, p.*
    FROM cietrade.dbo.payables AS p WITH (NOLOCK)
    WHERE LTRIM(RTRIM(p.buysellno)) = LTRIM(RTRIM(@BuySellNo));

IF OBJECT_ID(N'cietrade.dbo.WKSDELIVERY', N'U') IS NOT NULL
    SELECT '5b) WKSDELIVERY' AS Section, wd.*
    FROM cietrade.dbo.WKSDELIVERY AS wd WITH (NOLOCK)
    WHERE LTRIM(RTRIM(wd.Buysellno)) = LTRIM(RTRIM(@BuySellNo));

IF OBJECT_ID(N'cietrade.dbo.GPLedger', N'U') IS NOT NULL
    SELECT '5c) GPLedger' AS Section, g.*
    FROM cietrade.dbo.GPLedger AS g WITH (NOLOCK)
    WHERE LTRIM(RTRIM(g.BuySellNo)) = LTRIM(RTRIM(@BuySellNo));

/* -------------------------------------------------------------------------
   6) Optional: paired BuySell 44474 (same REFPONo) for side-by-side comparison
------------------------------------------------------------------------- */
/*
DECLARE @Other VARCHAR(24) = '44474';
SELECT '6) BuySell 44474' AS Section, bs.*
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
WHERE LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(@Other));
*/
