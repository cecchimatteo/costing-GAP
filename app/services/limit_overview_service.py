"""
Limit overview rows for /insurance/limit-overview.

Primary path: dbo.sp_LimitOverview_Counterparties (one round-trip; deploy sql/sp_LimitOverview_Counterparties.sql).
Fallback: LIMIT_OVERVIEW_USE_LEGACY_SQL=1 or if the proc fails (e.g. not deployed yet).
"""
from __future__ import annotations

import logging
import os
from decimal import Decimal
from typing import Any, Dict, List, Optional, Set, Tuple

logger = logging.getLogger(__name__)

_LIMIT_OVERVIEW_PROC = "EXEC dbo.sp_LimitOverview_Counterparties @MasterDb=?, @CopapDb=?, @CietradeDb=?, @IncludeTcuExtract=?"

_LIMIT_OVERVIEW_COLUMNS: Tuple[str, ...] = (
    "CpID",
    "Counterparty",
    "Country",
    "Rating",
    "Industry",
    "COID",
    "Limit_AIG_Allianz",
    "Limit_Atradius",
    "Limit_EDC",
    "Limit_Coface_EU",
    "Limit_Coface_Int",
    "Limit_TCU",
    "Limit_Programs_Sum",
    "InsuranceLimit",
    "OutstandingBalance",
    "PendingInvoices",
    "OpenOrders",
    "PendingOpenSO",
    "TotalAmount",
    "AvailableLimit1",
    "AvailableLimit2",
)

_NUMERIC_KEYS = frozenset(
    {
        "Limit_AIG_Allianz",
        "Limit_Atradius",
        "Limit_EDC",
        "Limit_Coface_EU",
        "Limit_Coface_Int",
        "Limit_TCU",
        "Limit_Programs_Sum",
        "InsuranceLimit",
        "OutstandingBalance",
        "PendingInvoices",
        "OpenOrders",
        "PendingOpenSO",
        "TotalAmount",
        "AvailableLimit1",
        "AvailableLimit2",
    }
)


def _float(v: Any) -> float:
    if v is None:
        return 0.0
    if isinstance(v, Decimal):
        return float(v)
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def _effective_insurance_by_coid(
    coid: str,
    lim_edc: float,
    lim_aig_allianz: float,
    lim_coface_eu: float,
    lim_atradius: float,
    lim_coface_int: float,
    lim_tcu: float,
) -> float:
    """Single program limit used for Available (1)/(2), matching Creditdepartment COID."""
    m = {
        "00": lim_edc,
        "01": lim_aig_allianz,
        "02": lim_coface_eu,
        "03": lim_atradius,
        "04": lim_coface_int,
        "05": lim_tcu,
    }
    return float(m.get(coid, 0.0) or 0.0)


def _rows_from_proc_to_dicts(rows: List[Any]) -> List[Dict[str, Any]]:
    out: List[Dict[str, Any]] = []
    for row in rows or []:
        d: Dict[str, Any] = {}
        for i, key in enumerate(_LIMIT_OVERVIEW_COLUMNS):
            v = row[i] if i < len(row) else None
            if key == "CpID":
                if v is None:
                    d[key] = ""
                else:
                    try:
                        d[key] = str(int(v))
                    except (TypeError, ValueError):
                        d[key] = str(v).strip()
            elif key in _NUMERIC_KEYS:
                d[key] = _float(v)
            else:
                d[key] = "" if v is None else str(v)
        out.append(d)
    return out


def _tcu_extract_sql_fragments(copap_db: str, include_tcu_table: bool) -> tuple[str, str]:
    """SELECT list expr for Limit_TCU, and optional OUTER APPLY (empty if table not deployed)."""
    if include_tcu_table:
        return (
            "CAST(ISNULL(tcu.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_TCU",
            f"""
OUTER APPLY (
    SELECT SUM(ISNULL(e.Credit_limit, 0) + ISNULL(e.Total_limit, 0)) AS SumLimit
    FROM [{copap_db}].dbo.CreditInsurance_TCU_Extract e
    WHERE (ISNULL(e.Credit_limit, 0) <> 0 OR ISNULL(e.Total_limit, 0) <> 0)
      AND (
            (
                NULLIF(LTRIM(RTRIM(ci.TCU_ID)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.TCU_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
            )
            OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Buyer_Name)), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
            )
        )
) tcu""",
        )
    return ("CAST(0 AS DECIMAL(19, 4)) AS Limit_TCU", "")


def _limit_overview_main_sql(master_db: str, copap_db: str, include_tcu_table: bool) -> str:
    tcu_sel, tcu_apply = _tcu_extract_sql_fragments(copap_db, include_tcu_table)
    return f"""
SELECT
    ci.CustID AS CpID,
    ci.Company_Name AS Counterparty,
    ISNULL(NULLIF(LTRIM(RTRIM(ci.Country)), N''), N'Unknown') AS Country,
    N'N/A' AS Rating,
    ISNULL(NULLIF(LTRIM(RTRIM(ci.Industry)), N''), N'Unknown') AS Industry,
    CASE
        WHEN cm.CustomerID IS NULL THEN N''
        ELSE RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(ISNULL(cm.COID, N'') AS NVARCHAR(20)))), 2)
    END AS COID_Normalized,
    CAST(ISNULL(aig.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_AIG,
    CAST(ISNULL(allz.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Allianz,
    CAST(ISNULL(atr.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Atradius,
    CAST(ISNULL(edc.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_EDC,
    CAST(ISNULL(cf_eu.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Coface_EU,
    CAST(ISNULL(cf_int.SumLimit, 0) AS DECIMAL(19, 4)) AS Limit_Coface_Int,
    {tcu_sel},
    CAST(ISNULL(cm.Internal_Limit, 0) AS DECIMAL(19, 4)) AS Internal_Limit
FROM [{copap_db}].dbo.Customer_identification ci
LEFT JOIN [{master_db}].dbo.Customer_Master cm
    ON TRY_CAST(LTRIM(RTRIM(CAST(cm.CustomerID AS NVARCHAR(100)))) AS INT) = ci.CustID
OUTER APPLY (
    SELECT SUM(e.Total_limit) AS SumLimit
    FROM [{copap_db}].dbo.CreditInsurance_AIG_Extract e
    WHERE e.Total_limit IS NOT NULL AND e.Total_limit > 0
      AND (
            (
                NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.AIG_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
            )
            OR (
                (
                    NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'') IS NULL
                    OR NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'') IS NULL
                )
                AND NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer_Name))
            )
        )
) aig
OUTER APPLY (
    SELECT SUM(e.Credit_limit_amount) AS SumLimit
    FROM [{copap_db}].dbo.CreditInsurance_Allianz_Extract e
    WHERE e.Credit_limit_amount IS NOT NULL AND e.Credit_limit_amount > 0
      AND (
            (
                NULLIF(LTRIM(RTRIM(ci.Allianz_ID)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200)))), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Allianz_ID)) = LTRIM(RTRIM(CAST(e.Identifier AS NVARCHAR(200))))
            )
            OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
            )
        )
) allz
OUTER APPLY (
    SELECT SUM(x.Total_credit_limit_decision_amount_policy_currency) AS SumLimit
    FROM (
        SELECT Total_credit_limit_decision_amount_policy_currency, Buyer_Id
        FROM [{copap_db}].dbo.CreditInsurance_Atradius_BNC_Extract
        WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
          AND Total_credit_limit_decision_amount_policy_currency > 0
        UNION ALL
        SELECT Total_credit_limit_decision_amount_policy_currency, Buyer_Id
        FROM [{copap_db}].dbo.CreditInsurance_Atradius_CIBC_Extract
        WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
          AND Total_credit_limit_decision_amount_policy_currency > 0
    ) x
    WHERE NULLIF(LTRIM(RTRIM(ci.Atradius_ID)), N'') IS NOT NULL
      AND LTRIM(RTRIM(CAST(ci.Atradius_ID AS NVARCHAR(120)))) = LTRIM(RTRIM(CAST(x.Buyer_Id AS NVARCHAR(120))))
) atr
OUTER APPLY (
    SELECT SUM(e.Approved_Amount) AS SumLimit
    FROM [{copap_db}].dbo.CreditInsurance_EDC_Extract e
    WHERE e.Approved_Amount IS NOT NULL AND e.Approved_Amount > 0
      AND (
            (
                NULLIF(LTRIM(RTRIM(ci.EDC_ID)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200)))), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.EDC_ID)) = LTRIM(RTRIM(CAST(e.CID AS NVARCHAR(200))))
            )
            OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Buyer)), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Buyer))
            )
        )
) edc
OUTER APPLY (
    SELECT SUM(e.Amount_agreed) AS SumLimit
    FROM [{copap_db}].dbo.CreditInsurance_Coface_Europe_Extract e
    WHERE e.Amount_agreed IS NOT NULL AND e.Amount_agreed > 0
      AND (
            (
                NULLIF(LTRIM(RTRIM(ci.Coface_ID)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120)))), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Coface_ID)) = LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120))))
            )
            OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
            )
        )
) cf_eu
OUTER APPLY (
    SELECT SUM(e.Amount_agreed) AS SumLimit
    FROM [{copap_db}].dbo.CreditInsurance_Coface_International_Extract e
    WHERE e.Amount_agreed IS NOT NULL AND e.Amount_agreed > 0
      AND (
            (
                NULLIF(LTRIM(RTRIM(ci.Coface_ID)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120)))), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Coface_ID)) = LTRIM(RTRIM(CAST(e.Easy_No AS NVARCHAR(120))))
            )
            OR (
                NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
                AND NULLIF(LTRIM(RTRIM(e.Company_name)), N'') IS NOT NULL
                AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(e.Company_name))
            )
        )
) cf_int{tcu_apply}
WHERE 1 = 1
ORDER BY ci.Company_Name;
"""


def _balances_sql(cietrade_db: str) -> str:
    return f"""
SELECT
    b.cid AS CustID,
    CAST(SUM(CASE WHEN b.st NOT IN (N'W', N'X') THEN ISNULL(b.SBalanceDue, 0) ELSE 0 END) AS DECIMAL(19, 4)) AS OutstandingBalance,
    CAST(SUM(CASE WHEN b.st = N'W' THEN ISNULL(b.SBalanceDue, 0) ELSE 0 END) AS DECIMAL(19, 4)) AS PendingInvoices
FROM (
    SELECT
        bs.SBalanceDue,
        UPPER(LTRIM(RTRIM(CAST(ISNULL(bs.Status, N'') AS NVARCHAR(20))))) AS st,
        TRY_CAST(LTRIM(RTRIM(CAST(bs.CustID AS NVARCHAR(50)))) AS INT) AS cid
    FROM [{cietrade_db}].dbo.BuySell bs
    WHERE TRY_CAST(LTRIM(RTRIM(CAST(bs.CustID AS NVARCHAR(50)))) AS INT) IS NOT NULL
) b
GROUP BY b.cid;
"""


def _open_orders_sql(cietrade_db: str) -> str:
    return f"""
SELECT
    TRY_CAST(LTRIM(RTRIM(CAST(po.CpID AS NVARCHAR(50)))) AS INT) AS CustID,
    CAST(SUM(ISNULL(ot.TotalOrderAmount, 0) - ISNULL(iv.InvoicedAmount, 0)) AS DECIMAL(19, 4)) AS OpenOrders
FROM [{cietrade_db}].dbo.PO po
LEFT JOIN (
    SELECT PONumber, SUM(Amount) AS TotalOrderAmount
    FROM [{cietrade_db}].dbo.PODetail
    GROUP BY PONumber
) ot ON po.PONumber = ot.PONumber
LEFT JOIN (
    SELECT RefSoNo, SUM(SalesAmt) AS InvoicedAmount
    FROM [{cietrade_db}].dbo.BuySell
    WHERE RefSoNo IS NOT NULL
    GROUP BY RefSoNo
) iv ON LTRIM(RTRIM(CAST(po.PONumber AS NVARCHAR(100)))) = LTRIM(RTRIM(CAST(iv.RefSoNo AS NVARCHAR(100))))
WHERE po.Source = N'SO'
  AND po.Status = N'Open'
  AND TRY_CAST(LTRIM(RTRIM(CAST(po.CpID AS NVARCHAR(50)))) AS INT) IS NOT NULL
  AND (ISNULL(ot.TotalOrderAmount, 0) - ISNULL(iv.InvoicedAmount, 0)) > 0
GROUP BY TRY_CAST(LTRIM(RTRIM(CAST(po.CpID AS NVARCHAR(50)))) AS INT);
"""


def _master_coid_internal_by_cust_ids(
    db_service: Any, master_db: str, cust_ids: List[int]
) -> Dict[int, Tuple[str, float]]:
    out: Dict[int, Tuple[str, float]] = {}
    if not cust_ids or not master_db:
        return out
    chunk = 400
    for i in range(0, len(cust_ids), chunk):
        part = [int(x) for x in cust_ids[i : i + chunk] if x is not None]
        if not part:
            continue
        ph = ",".join(str(x) for x in part)
        q = f"""
SELECT
    TRY_CAST(LTRIM(RTRIM(CAST(cm.CustomerID AS NVARCHAR(100)))) AS INT) AS CustID,
    CASE
        WHEN cm.CustomerID IS NULL THEN N''
        ELSE RIGHT(REPLICATE(N'0', 2) + LTRIM(RTRIM(CAST(ISNULL(cm.COID, N'') AS NVARCHAR(20)))), 2)
    END AS COID_Normalized,
    CAST(ISNULL(cm.Internal_Limit, 0) AS DECIMAL(19, 4)) AS Internal_Limit
FROM [{master_db}].dbo.Customer_Master cm
WHERE TRY_CAST(LTRIM(RTRIM(CAST(cm.CustomerID AS NVARCHAR(100)))) AS INT) IN ({ph})
"""
        try:
            mrows = db_service.execute_query(q, database_name=master_db) or []
        except Exception as e:
            logger.warning("limit overview Customer_Master chunk failed: %s", e)
            continue
        for mr in mrows:
            cid = int(mr[0]) if mr[0] is not None else None
            if cid is None:
                continue
            coid = (mr[1] or "").strip() if mr[1] is not None else ""
            out[cid] = (coid, _float(mr[2]))
    return out


def _counterparty_names_by_cust_ids(
    db_service: Any, cietrade_db: str, cust_ids: List[int]
) -> Dict[int, str]:
    out: Dict[int, str] = {}
    if not cust_ids or not cietrade_db:
        return out
    chunk = 400
    for i in range(0, len(cust_ids), chunk):
        part = [int(x) for x in cust_ids[i : i + chunk] if x is not None]
        if not part:
            continue
        ph = ",".join(str(x) for x in part)
        q = f"""
SELECT
    TRY_CAST(LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(50)))) AS INT) AS CustID,
    MAX(LTRIM(RTRIM(ISNULL(cp.CompanyNm, N'')))) AS CompanyNm
FROM [{cietrade_db}].dbo.Counterparty cp
WHERE TRY_CAST(LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(50)))) AS INT) IN ({ph})
GROUP BY TRY_CAST(LTRIM(RTRIM(CAST(cp.CpID AS NVARCHAR(50)))) AS INT)
"""
        try:
            crows = db_service.execute_query(q, database_name=cietrade_db) or []
        except Exception as e:
            logger.warning("limit overview Counterparty name chunk failed: %s", e)
            continue
        for cr in crows:
            cid = int(cr[0]) if cr[0] is not None else None
            if cid is None:
                continue
            nm = str(cr[1]).strip() if cr[1] is not None else ""
            if nm:
                out[cid] = nm
    return out


def _build_out_dict(
    cpid: int,
    counterparty: str,
    country: str,
    rating: str,
    industry: str,
    coid_n: str,
    lim_aig_allianz: float,
    lim_atr: float,
    lim_edc: float,
    lim_cf_eu: float,
    lim_cf_int: float,
    lim_tcu_raw: float,
    internal: float,
    ob: float,
    pi: float,
    oo: float,
) -> Dict[str, Any]:
    lim_tcu = lim_tcu_raw
    if coid_n == "05":
        lim_tcu = max(lim_tcu_raw, internal)
    lim_programs_sum = (
        lim_aig_allianz + lim_atr + lim_edc + lim_cf_eu + lim_cf_int + lim_tcu
    )
    total_amt = ob + pi + oo
    eff = _effective_insurance_by_coid(
        coid_n, lim_edc, lim_aig_allianz, lim_cf_eu, lim_atr, lim_cf_int, lim_tcu
    )
    av1 = eff - ob
    av2 = eff - total_amt
    pending_open_so = pi + oo
    return {
        "CpID": str(cpid),
        "Counterparty": counterparty,
        "Country": country,
        "Rating": rating,
        "Industry": industry,
        "COID": coid_n,
        "Limit_AIG_Allianz": lim_aig_allianz,
        "Limit_Atradius": lim_atr,
        "Limit_EDC": lim_edc,
        "Limit_Coface_EU": lim_cf_eu,
        "Limit_Coface_Int": lim_cf_int,
        "Limit_TCU": lim_tcu,
        "Limit_Programs_Sum": lim_programs_sum,
        "InsuranceLimit": eff,
        "OutstandingBalance": ob,
        "PendingInvoices": pi,
        "OpenOrders": oo,
        "PendingOpenSO": pending_open_so,
        "TotalAmount": total_amt,
        "AvailableLimit1": av1,
        "AvailableLimit2": av2,
    }


def _has_any_limit_or_exposure(d: Dict[str, Any]) -> bool:
    return (
        _float(d.get("Limit_Programs_Sum")) > 1e-9
        or _float(d.get("OutstandingBalance")) > 1e-9
        or _float(d.get("PendingInvoices")) > 1e-9
        or _float(d.get("OpenOrders")) > 1e-9
    )


def _tcu_extract_table_exists(db_service: Any, copap_db: str) -> bool:
    q = """
SELECT CASE WHEN OBJECT_ID(N'dbo.CreditInsurance_TCU_Extract', N'U') IS NOT NULL THEN 1 ELSE 0 END
"""
    try:
        r = db_service.execute_query(q, database_name=copap_db)
        return bool(r and r[0] is not None and int(r[0][0]) == 1)
    except Exception:
        return False


def _fetch_limit_overview_legacy(db_service: Any, master_db: str, copap_db: str, cietrade_db: str) -> List[Dict[str, Any]]:
    include_tcu = _tcu_extract_table_exists(db_service, copap_db)
    if not include_tcu:
        logger.info("limit overview (legacy): dbo.CreditInsurance_TCU_Extract not found; TCU limits default to 0")

    sql = _limit_overview_main_sql(master_db, copap_db, include_tcu)
    try:
        rows = db_service.execute_query(sql, database_name=copap_db) or []
    except Exception as e:
        logger.exception("limit overview main query failed: %s", e)
        return []

    balances: Dict[int, Tuple[float, float, float]] = {}
    try:
        bsql = _balances_sql(cietrade_db)
        brow = db_service.execute_query(bsql, database_name=cietrade_db) or []
        for r in brow:
            cid = int(r[0]) if r[0] is not None else None
            if cid is None:
                continue
            balances[cid] = (_float(r[1]), _float(r[2]), 0.0)
    except Exception as e:
        logger.warning("limit overview BuySell balances skipped (%s): %s", cietrade_db, e)

    open_by_cust: Dict[int, float] = {}
    try:
        osql = _open_orders_sql(cietrade_db)
        orows = db_service.execute_query(osql, database_name=cietrade_db) or []
        for r in orows:
            cid = int(r[0]) if r[0] is not None else None
            if cid is None:
                continue
            open_by_cust[cid] = _float(r[1])
    except Exception as e:
        logger.warning("limit overview open orders skipped (%s): %s", cietrade_db, e)

    for cid, oo in open_by_cust.items():
        ob, pi, _ = balances.get(cid, (0.0, 0.0, 0.0))
        balances[cid] = (ob, pi, oo)

    out: List[Dict[str, Any]] = []
    seen_ci: Set[int] = set()
    for row in rows:
        cpid = int(row[0]) if row[0] is not None else None
        if cpid is None:
            continue
        seen_ci.add(cpid)
        lim_aig = _float(row[6])
        lim_allz = _float(row[7])
        lim_aig_allianz = lim_aig + lim_allz
        lim_atr = _float(row[8])
        lim_edc = _float(row[9])
        lim_cf_eu = _float(row[10])
        lim_cf_int = _float(row[11])
        lim_tcu_raw = _float(row[12])
        internal = _float(row[13]) if len(row) > 13 else 0.0
        coid_n = (row[5] or "").strip() if row[5] is not None else ""
        ob, pi, oo = balances.get(cpid, (0.0, 0.0, 0.0))
        out.append(
            _build_out_dict(
                cpid,
                str(row[1]) if row[1] is not None else "",
                str(row[2]) if row[2] is not None else "Unknown",
                str(row[3]) if row[3] is not None else "N/A",
                str(row[4]) if row[4] is not None else "Unknown",
                coid_n,
                lim_aig_allianz,
                lim_atr,
                lim_edc,
                lim_cf_eu,
                lim_cf_int,
                lim_tcu_raw,
                internal,
                ob,
                pi,
                oo,
            )
        )

    exposure_ids: List[int] = []
    for cid, triple in balances.items():
        ob, pi, oo = triple
        if ob + pi + oo > 1e-9 and cid not in seen_ci:
            exposure_ids.append(cid)
    names = _counterparty_names_by_cust_ids(db_service, cietrade_db, exposure_ids)
    master_map = _master_coid_internal_by_cust_ids(db_service, master_db, exposure_ids)
    for cid in exposure_ids:
        coid_n, internal = master_map.get(cid, ("", 0.0))
        nm = names.get(cid) or f"Customer {cid}"
        ob, pi, oo = balances.get(cid, (0.0, 0.0, 0.0))
        out.append(
            _build_out_dict(
                cid,
                nm,
                "Unknown",
                "N/A",
                "Unknown",
                coid_n,
                0.0,
                0.0,
                0.0,
                0.0,
                0.0,
                0.0,
                internal,
                ob,
                pi,
                oo,
            )
        )

    out = [d for d in out if _has_any_limit_or_exposure(d)]
    out.sort(key=lambda x: (x.get("Counterparty") or "").lower())
    return out


def fetch_limit_overview_rows(db_service: Any) -> List[Dict[str, Any]]:
    from app.config import Config

    master_db = (Config.DB_DATABASE or "").strip()
    copap_db = (getattr(Config, "INSURANCE_REQUESTS_DATABASE", None) or Config.LEDGER_DATABASE or "").strip()
    cietrade_db = (os.environ.get("CIETRADE_DATABASE") or "Cietrade").strip()

    if not master_db or not copap_db:
        logger.error("limit overview: missing DB_DATABASE or INSURANCE_REQUESTS_DATABASE")
        return []

    legacy = os.environ.get("LIMIT_OVERVIEW_USE_LEGACY_SQL", "").strip().lower() in (
        "1",
        "true",
        "yes",
    )
    if legacy:
        logger.info("limit overview: using legacy SQL (LIMIT_OVERVIEW_USE_LEGACY_SQL)")
        return _fetch_limit_overview_legacy(db_service, master_db, copap_db, cietrade_db)

    include_tcu = _tcu_extract_table_exists(db_service, copap_db)
    try:
        rows = db_service.execute_query(
            _LIMIT_OVERVIEW_PROC,
            (master_db, copap_db, cietrade_db, 1 if include_tcu else 0),
            database_name=copap_db,
        )
        return _rows_from_proc_to_dicts(list(rows or []))
    except Exception as e:
        logger.warning("limit overview stored proc failed, using legacy SQL: %s", e)
        return _fetch_limit_overview_legacy(db_service, master_db, copap_db, cietrade_db)
