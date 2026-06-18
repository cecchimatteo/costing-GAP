from flask import Blueprint, redirect, render_template, jsonify, request
from werkzeug.urls import url_encode
from app.services.database import db_service
from app.config import Config
from collections import OrderedDict, defaultdict
from datetime import date, datetime
import logging
import os
import threading
import time

logger = logging.getLogger(__name__)

# In-process memo for _fetch_cac_comparison_data. The function runs three heavy
# stored procs / large SELECTs on every page hit (COPAP_TRANSACTION_LEDGER_V2,
# _CAC_MEMBER_SQL, COPAP_CAC_WorksheetDetail_Get) plus several Python aggregation
# passes. The result is fully determined by (date_from, date_to, ledger_db) and
# the freshness signals already probed at the top of the function
# (cache_count / cache_last_refresh from Costing_FinalWKS_Profitability_IC_Adjust_Cietrade
# and source_last_refresh from BuySell_FinalWKS / BuySell_RelatedWorksheets /
# BuySell_FinalWKS_IC_Link), so we can safely return a memoized payload whenever
# those signals are unchanged. Keeps the page snappy across pagination, filter
# chip changes that round-trip, and back-button navigation, without ever serving
# stale data when the underlying tables have moved.
_CAC_CACHE_LOCK = threading.Lock()
_CAC_CACHE: "OrderedDict[tuple, dict]" = OrderedDict()
_CAC_CACHE_MAX_ENTRIES = 8
_CAC_CACHE_TTL_SEC = 600  # belt-and-suspenders hard ceiling on cache age


def _cac_consolidation_ttl_sec() -> int:
    """How recent the BuySell consolidation tables must be before we skip
    dbo.sp_Refresh_BuySell_Consolidation_Cietrade on a CAC page load.

    Profiling on prod shows that SP costs ~90 s because it MERGEs every row in
    cietrade.dbo.BuySell on every call, but its output (BuySell_FinalWKS,
    BuySell_RelatedWorksheets, BuySell_FinalWKS_IC_Link) only changes when an
    upstream PIM/BuySell refresh happens or when a user edits IC / Related
    links. As long as those tables were touched within this window, the
    per-period FinalWKS refresh (sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh,
    ~1 s) is enough to keep the page accurate. Force-refresh paths
    (?refresh_pim=1, ?refresh_cache=1) still rerun consolidation unconditionally.
    Override via env CAC_CONSOLIDATION_TTL_SEC.
    """
    raw = os.environ.get("CAC_CONSOLIDATION_TTL_SEC")
    if raw:
        try:
            v = int(raw)
            if v >= 0:
                return v
        except (TypeError, ValueError):
            pass
    return 4 * 3600  # 4 hours

# Column indices for COPAP_TRANSACTION_LEDGER_V2 result set (keep in sync with SQL procedure)
_COL_WKS_NO = 1
_COL_TRADE_TYPE = 3
_COL_GL_ACCT = 12
_COL_HC_AMOUNT = 13
_COL_DESCRIPTION = 26
_COL_FINAL_COMPANY_NM = 20  # GroupNm aliased as FinalCompanyNm in procedure output
_COL_STATEMENT_TYPE = 27
_COL_PROFITABILITY_COMPONENT = 28

# COPAP_IntercompanyTransactionJournal wide SELECT (see dbo.COPAP_IntercompanyTransactionJournal)
_COL_ICJ_WKS = 3
_COL_ICJ_TRADE_TYPE = 13
_COL_ICJ_GL = 15
_COL_ICJ_AMT = 16

_PCS_TOTAL_SALES = frozenset({"Sales", "Sales Adjustment"})
_PCS_PURCHASE_COMBINED = frozenset(
    {"Purchase", "Purchase Adjustment", "Demurrage", "FreightAmount"}
)
_SUMMARY_SECTION_KEYS = [
    "total_sales",
    "purchase",
    "commission",
    "credit_insurance",
    "other",
    "lc_fees",
    "ic_elim_sales",
    "ic_elim_purchase",
]
_SUMMARY_LABELS = {
    "total_sales": "Total sales",
    "purchase": "Purchase",
    "commission": "Commission",
    "credit_insurance": "Credit insurance",
    "other": "Other",
    "lc_fees": "LC fees",
    "ic_elim_sales": "IC elimination sales",
    "ic_elim_purchase": "IC elimination purchase",
}

# Summary matrix: rows = trade type, columns = six buckets + gross profit (sum of six).
_SUMMARY_TRANSPOSE_METRICS = [
    ("total_sales", "Total sales"),
    ("purchase", "Total purchase"),
    ("commission", "Commission"),
    ("credit_insurance", "Credit insurance"),
    ("other", "Other"),
    ("lc_fees", "LC fees"),
]


def _norm_str(val):
    return (str(val).strip() if val is not None else "") or ""


# Note on CAC trade-type rollups (e.g. AEM Trade / CNergiz -> PVC):
# the alias map is intentionally pushed down to SQL â€” see
# sql/CAC_TradeType_Alias.sql. The ledger/IC/period-cache SPs all
# COALESCE against that table, so every TradeType reaching this module
# is already canonical. Add new rollups via INSERT on the alias table,
# not here.


def _is_zero_numeric(raw):
    """True when ``raw`` parses to a non-positive integer (handles '0', '00', '-1')."""
    if raw is None:
        return False
    try:
        f = float(str(raw).strip().replace(",", ""))
    except (TypeError, ValueError):
        return False
    if abs(f - round(f)) > 1e-9:
        return False
    return int(round(f)) <= 0


def _norm_buysell_key(val):
    """Canonical BuySell key for dicts / roll-up (43433 and 43433.0 match).

    Numeric IDs <= 0 collapse to an empty key. Cietrade journal entries
    sometimes carry WksNo = '0' (e.g. demurrage charges not tied to a
    worksheet), and stale `RelatedWorksheetNumeric = 0` rows can leak into
    the cluster cache. Treating those as "no key" prevents the CAC merge
    from rolling unrelated worksheets up under a phantom Final BuySell '0'.
    Alphanumeric IDs are preserved as-is.
    """
    s = _norm_str(val)
    if not s or s == "â€”":
        return s
    try:
        f = float(s.replace(",", ""))
        if abs(f - round(f)) < 1e-9:
            n = int(round(f))
            if n <= 0:
                return ""
            return str(n)
    except (TypeError, ValueError):
        pass
    return s


_CAC_CLUSTER_MAP_CHUNK = 500

# Same cluster edges as dbo.sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh #Cluster + dedup,
# but Finals = all BuySell_FinalWKS (Status <> X) â€” not limited to finals with InvoiceDt in refresh period.
# Related-IC rows use FinalRelatedWorksheetNumeric even when that BuySell is not in BuySell_FinalWKS_Cietrade
# (Related Worksheet Management can show a Final Rel # before/without a Final WKS anchor row).
#
# {tail} expands to either "" (full map) or "WHERE LTRIM(RTRIM(MemberWksNo)) IN (...)"
# for the legacy chunked path (kept as a fallback when source_last_refresh is unavailable).
_CAC_WKS_TO_FINAL_CLUSTER_SQL = """
WITH Finals AS (
    SELECT LTRIM(RTRIM(f.BuySellNo)) AS FinalBuySellNo
    FROM dbo.BuySell_FinalWKS_Cietrade AS f WITH (NOLOCK)
    INNER JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        ON LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(f.BuySellNo))
    WHERE LTRIM(RTRIM(bs.[Status])) <> N'X'
),
RawCluster AS (
    SELECT DISTINCT u.FinalBuySellNo, u.MemberWksNo
    FROM (
        SELECT fk.FinalBuySellNo, fk.FinalBuySellNo AS MemberWksNo FROM Finals AS fk
        UNION ALL
        SELECT LTRIM(RTRIM(l.FinalBuySellNo)), LTRIM(RTRIM(l.ICBuySellNo))
        FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
        INNER JOIN Finals AS fk2 ON fk2.FinalBuySellNo = LTRIM(RTRIM(l.FinalBuySellNo))
        UNION ALL
        SELECT
            LTRIM(RTRIM(CAST(rw.FinalRelatedWorksheetNumeric AS VARCHAR(24)))),
            LTRIM(RTRIM(rw.BuySellNo))
        FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        WHERE rw.Interco1_Customer = 1
          AND rw.FinalRelatedWorksheetNumeric IS NOT NULL
          AND NOT EXISTS (
              SELECT 1
              FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS lic WITH (NOLOCK)
              WHERE LTRIM(RTRIM(lic.ICBuySellNo)) = LTRIM(RTRIM(rw.BuySellNo))
          )
    ) AS u
    WHERE u.FinalBuySellNo IS NOT NULL AND u.MemberWksNo IS NOT NULL
      AND LTRIM(RTRIM(u.FinalBuySellNo)) <> N''
      AND LTRIM(RTRIM(u.MemberWksNo)) <> N''
),
DupRank AS (
    SELECT
        c.FinalBuySellNo,
        c.MemberWksNo,
        ROW_NUMBER() OVER (
            PARTITION BY LTRIM(RTRIM(c.MemberWksNo))
            ORDER BY
                CASE
                    WHEN EXISTS (
                        SELECT 1
                        FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l WITH (NOLOCK)
                        WHERE LTRIM(RTRIM(l.FinalBuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
                          AND LTRIM(RTRIM(l.ICBuySellNo)) = LTRIM(RTRIM(c.MemberWksNo))
                    ) THEN 0
                    ELSE 1
                END,
                LTRIM(RTRIM(c.FinalBuySellNo))
        ) AS rn
    FROM RawCluster AS c
    WHERE LTRIM(RTRIM(c.FinalBuySellNo)) <> LTRIM(RTRIM(c.MemberWksNo))
),
ClusterEdges AS (
    SELECT LTRIM(RTRIM(FinalBuySellNo)) AS FinalBuySellNo, LTRIM(RTRIM(MemberWksNo)) AS MemberWksNo
    FROM RawCluster
    WHERE LTRIM(RTRIM(FinalBuySellNo)) = LTRIM(RTRIM(MemberWksNo))
    UNION ALL
    SELECT LTRIM(RTRIM(FinalBuySellNo)), LTRIM(RTRIM(MemberWksNo))
    FROM DupRank
    WHERE rn = 1
)
SELECT LTRIM(RTRIM(MemberWksNo)) AS MemberWksNo, LTRIM(RTRIM(FinalBuySellNo)) AS FinalBuySellNo
FROM ClusterEdges
{tail}
"""

# In-process cache for the FULL wksâ†’final cluster map. The map only changes
# when the BuySell_FinalWKS / BuySell_FinalWKS_IC_Link / BuySell_RelatedWorksheets
# tables are touched, which is exactly what source_last_refresh tracks in
# _fetch_cac_comparison_data. By caching the unfiltered map keyed on
# (ledger_db, source_last_refresh), we avoid re-running the expensive CTE on
# every page hit. The map is sliced in Python (O(N) dict lookups) for each
# request's wks_set, so per-request cost drops from ~8s to ~0s on warm hits.
_CAC_FULL_CLUSTER_MAP_LOCK = threading.Lock()
_CAC_FULL_CLUSTER_MAP_CACHE: "OrderedDict[tuple, dict]" = OrderedDict()
_CAC_FULL_CLUSTER_MAP_MAX_ENTRIES = 4
_CAC_FULL_CLUSTER_MAP_TTL_SEC = 600


def _cac_full_wks_to_final_cluster_map(ledger_db, source_last_refresh):
    """Return the entire MemberWksNo â†’ FinalBuySellNo map for ``ledger_db``.

    Cached in-process keyed on ``source_last_refresh`` (the consolidation tables'
    MAX timestamp), so a single SQL fetch serves every request until consolidation
    actually runs again. Returns ``None`` if we have no freshness signal (in which
    case the caller falls back to the legacy chunked path).
    """
    if not ledger_db or source_last_refresh is None:
        return None
    cache_key = (ledger_db, source_last_refresh)
    now = time.monotonic()
    with _CAC_FULL_CLUSTER_MAP_LOCK:
        entry = _CAC_FULL_CLUSTER_MAP_CACHE.get(cache_key)
        if entry is not None and now - entry["cached_at"] < _CAC_FULL_CLUSTER_MAP_TTL_SEC:
            _CAC_FULL_CLUSTER_MAP_CACHE.move_to_end(cache_key)
            entry["hits"] = entry.get("hits", 0) + 1
            return entry["map"]

    t0 = time.perf_counter()
    sql = _CAC_WKS_TO_FINAL_CLUSTER_SQL.replace("{tail}", "")
    try:
        raw = db_service.execute_query(sql, (), database_name=ledger_db)
    except Exception as e:
        logger.warning("cac full cluster map (wksâ†’final) failed: %s", e)
        return None
    out = {}
    for r in raw or []:
        if not r or len(r) < 2:
            continue
        mw = _norm_buysell_key(r[0])
        fin = _norm_buysell_key(r[1])
        if mw and fin:
            out[mw] = fin
    elapsed = time.perf_counter() - t0
    with _CAC_FULL_CLUSTER_MAP_LOCK:
        _CAC_FULL_CLUSTER_MAP_CACHE[cache_key] = {
            "map": out,
            "cached_at": time.monotonic(),
            "hits": 0,
        }
        _CAC_FULL_CLUSTER_MAP_CACHE.move_to_end(cache_key)
        while len(_CAC_FULL_CLUSTER_MAP_CACHE) > _CAC_FULL_CLUSTER_MAP_MAX_ENTRIES:
            _CAC_FULL_CLUSTER_MAP_CACHE.popitem(last=False)
    logger.warning(
        "[CAC PERF] full cluster map built: ledger_db=%s rows=%d elapsed=%.3fs source_last_refresh=%s",
        ledger_db, len(out), elapsed, source_last_refresh,
    )
    return out


def _cac_fetch_wks_to_final_cluster_map(ledger_db, wks_keys, source_last_refresh=None):
    """
    MemberWksNo -> FinalBuySellNo for Final WKS / IC link / Related-IC edges.
    Uses all active finals (not period-filtered), so ledger rows still roll up when the costing
    refresh omitted the cluster (e.g. final InvoiceDt outside the selected range).

    Fast path: when ``source_last_refresh`` is provided, fetches the entire mapping
    once (cached in-process by source freshness) and slices it in Python â€” avoids
    the ~8s/page CTE re-execution measured in production. Legacy chunked path is
    kept as a fallback when no freshness signal is available.
    """
    if not ledger_db or not wks_keys:
        return {}
    keys = sorted({_norm_buysell_key(w) for w in wks_keys if _norm_buysell_key(w) and _norm_buysell_key(w) != "â€”"})
    if not keys:
        return {}

    full_map = _cac_full_wks_to_final_cluster_map(ledger_db, source_last_refresh)
    if full_map is not None:
        wanted = set(keys)
        return {k: v for k, v in full_map.items() if k in wanted}

    out = {}
    chunk = _CAC_CLUSTER_MAP_CHUNK
    for i in range(0, len(keys), chunk):
        part = keys[i : i + chunk]
        ph = ",".join("?" * len(part))
        sql = _CAC_WKS_TO_FINAL_CLUSTER_SQL.replace(
            "{tail}", "WHERE LTRIM(RTRIM(MemberWksNo)) IN (" + ph + ")"
        )
        try:
            raw = db_service.execute_query(sql, tuple(part), database_name=ledger_db)
        except Exception as e:
            logger.warning("cac cluster map (wksâ†’final) failed: %s", e)
            continue
        for r in raw or []:
            if not r or len(r) < 2:
                continue
            mw = _norm_buysell_key(r[0])
            fin = _norm_buysell_key(r[1])
            if mw and fin:
                out[mw] = fin
    return out


def _ledger_amount(row):
    try:
        return float(row[_COL_HC_AMOUNT] or 0)
    except (TypeError, ValueError):
        return 0.0


def _neg_amount(row):
    """Display sign is opposite of ledger HcAmount."""
    return -_ledger_amount(row)


def _norm_pc(row):
    return _norm_str(row[_COL_PROFITABILITY_COMPONENT]) or "(Unmapped)"


def _summary_bucket(pc: str) -> str:
    if pc in _PCS_TOTAL_SALES:
        return "total_sales"
    if pc in _PCS_PURCHASE_COMBINED:
        return "purchase"
    if pc == "Commission":
        return "commission"
    if pc == "Credit Insurance":
        return "credit_insurance"
    if pc == "LC Fees":
        return "lc_fees"
    return "other"


def _iter_income_statement_ledger(rows):
    """Income-statement rows only (full ledger; IC journal applied separately for summary)."""
    for row in rows or []:
        if len(row) < 29:
            continue
        if row[_COL_STATEMENT_TYPE] != "Income Statement":
            continue
        yield row


def _apply_ic_journal_to_summary(section_tt_amounts, date_from, date_to, ledger_db):
    """
    Same logic as costing cache: COPAP_IntercompanyTransactionJournal per WksNo/GL, mapped via
    GL_Account_Profitability_Map: add ic_amt to total_sales (and ic_elim_sales); subtract ic_amt from purchase (ic_elim_purchase sums ic_amt); add ic_amt to other buckets.
    """
    gl_rows = db_service.execute_query(
        "SELECT LTRIM(RTRIM(GLAccount)), ProfitabilityComponent FROM dbo.GL_Account_Profitability_Map WHERE StatementType = N'Income Statement'",
        (),
        database_name=ledger_db,
    )
    gl_map = {}
    for r in gl_rows or []:
        if r and len(r) >= 2:
            ga = _norm_str(r[0])
            if ga:
                gl_map[ga] = _norm_str(r[1])
    ic_rows = db_service.execute_query(
        "EXEC dbo.COPAP_IntercompanyTransactionJournal ?, ?, ?",
        ("", date_from, date_to),
        database_name=ledger_db,
    )
    for row in ic_rows or []:
        if len(row) <= _COL_ICJ_AMT:
            continue
        gl = _norm_str(row[_COL_ICJ_GL])
        pc = gl_map.get(gl)
        if not pc:
            continue
        # TradeType arrives canonical from COPAP_IntercompanyTransactionJournal
        # (CAC_TradeType_Alias JOIN on the final SELECT) â€” no Python rollup needed.
        tt = _norm_str(row[_COL_ICJ_TRADE_TYPE]) or "â€”"
        try:
            hx = float(row[_COL_ICJ_AMT] or 0)
        except (TypeError, ValueError):
            hx = 0.0
        ic_amt = -hx
        bucket = _summary_bucket(pc)
        if bucket == "total_sales":
            section_tt_amounts["total_sales"][tt] += ic_amt
            section_tt_amounts["ic_elim_sales"][tt] += ic_amt
        elif bucket == "purchase":
            section_tt_amounts["purchase"][tt] -= ic_amt
            section_tt_amounts["ic_elim_purchase"][tt] += ic_amt
        elif bucket == "commission":
            section_tt_amounts["commission"][tt] += ic_amt
        elif bucket == "credit_insurance":
            section_tt_amounts["credit_insurance"][tt] += ic_amt
        elif bucket == "other":
            section_tt_amounts["other"][tt] += ic_amt
        elif bucket == "lc_fees":
            section_tt_amounts["lc_fees"][tt] += ic_amt


def _apply_ic_journal_to_wks_buckets(wks_buckets, date_from, date_to, ledger_db):
    """
    Same IC journal amounts as _apply_ic_journal_to_summary, allocated by IC row WksNo
    (not trade type). Keeps per-worksheet buckets aligned with summary trade-type totals
    when summed (each IC line hits one WksNo).
    """
    gl_rows = db_service.execute_query(
        "SELECT LTRIM(RTRIM(GLAccount)), ProfitabilityComponent FROM dbo.GL_Account_Profitability_Map WHERE StatementType = N'Income Statement'",
        (),
        database_name=ledger_db,
    )
    gl_map = {}
    for r in gl_rows or []:
        if r and len(r) >= 2:
            ga = _norm_str(r[0])
            if ga:
                gl_map[ga] = _norm_str(r[1])
    ic_rows = db_service.execute_query(
        "EXEC dbo.COPAP_IntercompanyTransactionJournal ?, ?, ?",
        ("", date_from, date_to),
        database_name=ledger_db,
    )
    for row in ic_rows or []:
        if len(row) <= _COL_ICJ_AMT:
            continue
        gl = _norm_str(row[_COL_ICJ_GL])
        pc = gl_map.get(gl)
        if not pc:
            continue
        wks = _norm_buysell_key(row[_COL_ICJ_WKS]) or _norm_str(row[_COL_ICJ_WKS]) or "â€”"
        try:
            hx = float(row[_COL_ICJ_AMT] or 0)
        except (TypeError, ValueError):
            hx = 0.0
        ic_amt = -hx
        bucket = _summary_bucket(pc)
        b = wks_buckets[wks]
        if bucket == "total_sales":
            b["total_sales"] += ic_amt
            b["ic_elim_sales"] += ic_amt
        elif bucket == "purchase":
            b["purchase"] -= ic_amt
            b["ic_elim_purchase"] += ic_amt
        elif bucket == "commission":
            b["commission"] += ic_amt
        elif bucket == "credit_insurance":
            b["credit_insurance"] += ic_amt
        elif bucket == "other":
            b["other"] += ic_amt
        elif bucket == "lc_fees":
            b["lc_fees"] += ic_amt


def _build_costing_accounting_report(rows, date_from=None, date_to=None, ledger_db=None):
    """
    Flipped amounts (âˆ’HcAmount). Summary: trade type Ã— six buckets + gross profit (sum of six).
    IC journal applied to section_tt_amounts (matches costing cache).
    """
    section_tt_amounts = defaultdict(lambda: defaultdict(float))
    wks_buckets = defaultdict(lambda: defaultdict(float))
    wks_meta = {}

    for row in _iter_income_statement_ledger(rows):
        amt = _neg_amount(row)
        pc = _norm_pc(row)
        # _norm_buysell_key drops non-positive numeric IDs (e.g. WksNo='0'
        # on a journal-only demurrage entry) by returning "". The raw string
        # fallback below restores any alphanumeric ID; we only relabel to 'â€”'
        # when the raw value itself is a numeric zero so the row is visible
        # in the trade-type summary but doesn't pose as a real worksheet.
        wks_key = _norm_buysell_key(row[_COL_WKS_NO])
        if wks_key:
            wks = wks_key
        else:
            raw_wks = _norm_str(row[_COL_WKS_NO])
            wks = "â€”" if (not raw_wks or _is_zero_numeric(raw_wks)) else raw_wks
        # TradeType arrives canonical from COPAP_TRANSACTION_LEDGER_V2
        # (CAC_TradeType_Alias JOIN on the final SELECT).
        tt = _norm_str(row[_COL_TRADE_TYPE]) or "â€”"
        company = _norm_str(row[_COL_FINAL_COMPANY_NM]) or "â€”"

        bucket = _summary_bucket(pc)
        sec = bucket

        section_tt_amounts[sec][tt] += amt
        wks_buckets[wks][sec] += amt

        if wks not in wks_meta:
            wks_meta[wks] = {"trade_type": tt, "final_company_nm": company}
        else:
            m = wks_meta[wks]
            if m["trade_type"] == "â€”" and tt != "â€”":
                m["trade_type"] = tt
            if m["final_company_nm"] == "â€”" and company != "â€”":
                m["final_company_nm"] = company

    if ledger_db and date_from and date_to:
        _apply_ic_journal_to_summary(section_tt_amounts, date_from, date_to, ledger_db)
        _apply_ic_journal_to_wks_buckets(wks_buckets, date_from, date_to, ledger_db)

    _six_metric_keys = [mk for mk, _ in _SUMMARY_TRANSPOSE_METRICS]
    metric_keys = [k for k, _ in _SUMMARY_TRANSPOSE_METRICS]
    trade_types = sorted(
        {tt for k in metric_keys for tt in section_tt_amounts[k].keys()},
        key=lambda t: (t == "â€”", t.casefold()),
    )

    summary_transpose_rows = []
    for tt in trade_types:
        row = {"trade_type": tt}
        gp = 0.0
        for mk, _lbl in _SUMMARY_TRANSPOSE_METRICS:
            v = float(section_tt_amounts[mk].get(tt, 0.0))
            row[mk] = v
            gp += v
        row["gross_profit"] = gp
        summary_transpose_rows.append(row)

    summary_transpose_totals = {"trade_type": "Total"}
    gp_tot = 0.0
    for mk, _lbl in _SUMMARY_TRANSPOSE_METRICS:
        t = float(sum(section_tt_amounts[mk].values()))
        summary_transpose_totals[mk] = t
        gp_tot += t
    summary_transpose_totals["gross_profit"] = gp_tot

    wks_rows = []
    for wks in sorted(wks_buckets.keys(), key=lambda w: (w == "â€”", w)):
        b = wks_buckets[wks]
        meta = wks_meta.get(wks, {})
        gp_six = sum(float(b.get(k, 0.0)) for k in _six_metric_keys)
        wks_rows.append(
            {
                "wks_no": wks,
                "final_company_nm": meta.get("final_company_nm") or "â€”",
                "trade_type": meta.get("trade_type") or "â€”",
                "total_sales": float(b.get("total_sales", 0.0)),
                "purchase": float(b.get("purchase", 0.0)),
                "commission": float(b.get("commission", 0.0)),
                "credit_insurance": float(b.get("credit_insurance", 0.0)),
                "other": float(b.get("other", 0.0)),
                "lc_fees": float(b.get("lc_fees", 0.0)),
                "ic_elim_sales": float(b.get("ic_elim_sales", 0.0)),
                "ic_elim_purchase": float(b.get("ic_elim_purchase", 0.0)),
                "row_total": gp_six,
            }
        )

    return {
        "trade_types": trade_types,
        "summary_transpose_rows": summary_transpose_rows,
        "summary_transpose_metrics": list(_SUMMARY_TRANSPOSE_METRICS),
        "summary_transpose_totals": summary_transpose_totals,
        "wks_rows": wks_rows,
        "wks_columns": [
            ("total_sales", "Total sales"),
            ("purchase", "Purchase"),
            ("commission", "Commission"),
            ("credit_insurance", "Credit insurance"),
            ("other", "Other"),
            ("lc_fees", "LC fees"),
        ],
    }


_CAC_PIM_BS_LOOKUP_CHUNK = 400


def _cac_pim_lookup_for_buysells(ledger_db, buysell_nos):
    """
    Customer / final vendor / RefSo for BuySell numbers not fully resolved from costing rows.

    - PIM can have multiple rows per BuySell (different refresh months); use latest InvoiceMasterID.
    - When PIM names are blank, fall back to cietrade Counterparty (same as Related Worksheet Management).
    """
    if not ledger_db or not buysell_nos:
        return {}
    keys = sorted({_norm_buysell_key(k) for k in buysell_nos if _norm_buysell_key(k)})
    if not keys:
        return {}
    out = {}
    chunk = _CAC_PIM_BS_LOOKUP_CHUNK
    for i in range(0, len(keys), chunk):
        part = keys[i : i + chunk]
        ph = ",".join("?" * len(part))
        sql = f"""
SELECT
    LTRIM(RTRIM(CAST(bs.BuySellNo AS NVARCHAR(64)))) AS BuySellNo,
    NULLIF(
        LTRIM(RTRIM(COALESCE(pim.CustomerName, cust.CompanyNm))),
        N''
    ) AS CustomerName,
    NULLIF(
        LTRIM(RTRIM(COALESCE(pim.FinalVendorName, vend.CompanyNm))),
        N''
    ) AS FinalVendorName,
    NULLIF(LTRIM(RTRIM(COALESCE(pim.RefSoNo, bs.REFSONo))), N'') AS RefSoNo
FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
LEFT JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK)
    ON cust.CPID = bs.CustID
LEFT JOIN cietrade.dbo.Counterparty AS vend WITH (NOLOCK)
    ON vend.CPID = bs.VendorID
OUTER APPLY (
    SELECT TOP (1)
        im.CustomerName,
        im.FinalVendorName,
        im.RefSoNo
    FROM dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
    WHERE im.SourceDatabase = N'Cietrade'
      AND LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(CAST(bs.BuySellNo AS NVARCHAR(64))))
    ORDER BY
        CASE
            WHEN NULLIF(LTRIM(RTRIM(im.CustomerName)), N'') IS NOT NULL
              OR NULLIF(LTRIM(RTRIM(im.FinalVendorName)), N'') IS NOT NULL
            THEN 0
            ELSE 1
        END,
        im.InvoiceMasterID DESC
) AS pim
WHERE LTRIM(RTRIM(CAST(bs.BuySellNo AS NVARCHAR(64)))) IN ({ph})
"""
        try:
            raw = db_service.execute_query(sql, tuple(part), database_name=ledger_db)
        except Exception as e:
            logger.warning("cac PIM/BuySell lookup (BuySell + Counterparty) failed: %s", e)
            raw = []
        for r in raw or []:
            if not r or len(r) < 4:
                continue
            bsn = _norm_buysell_key(r[0])
            if not bsn:
                continue
            out[bsn] = {
                "customer_nm": _norm_str(r[1]),
                "final_vendor_nm": _norm_str(r[2]),
                "ref_sono": _norm_str(r[3]),
            }
    missing = [k for k in keys if k not in out]
    for i in range(0, len(missing), chunk):
        part = missing[i : i + chunk]
        ph = ",".join("?" * len(part))
        sql = f"""
WITH ranked AS (
    SELECT
        LTRIM(RTRIM(im.BuySellNo)) AS BuySellNo,
        im.CustomerName,
        im.FinalVendorName,
        im.RefSoNo,
        ROW_NUMBER() OVER (
            PARTITION BY LTRIM(RTRIM(im.BuySellNo))
            ORDER BY
                CASE
                    WHEN NULLIF(LTRIM(RTRIM(im.CustomerName)), N'') IS NOT NULL
                      OR NULLIF(LTRIM(RTRIM(im.FinalVendorName)), N'') IS NOT NULL
                    THEN 0
                    ELSE 1
                END,
                im.InvoiceMasterID DESC
        ) AS rn
    FROM dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
    WHERE im.SourceDatabase = N'Cietrade'
      AND LTRIM(RTRIM(im.BuySellNo)) IN ({ph})
)
SELECT
    BuySellNo,
    NULLIF(LTRIM(RTRIM(CustomerName)), N'') AS CustomerName,
    NULLIF(LTRIM(RTRIM(FinalVendorName)), N'') AS FinalVendorName,
    NULLIF(LTRIM(RTRIM(RefSoNo)), N'') AS RefSoNo
FROM ranked
WHERE rn = 1
"""
        try:
            raw = db_service.execute_query(sql, tuple(part), database_name=ledger_db)
        except Exception as e:
            logger.warning("cac PIM lookup (invoice master ranked) failed: %s", e)
            continue
        for r in raw or []:
            if not r or len(r) < 4:
                continue
            bsn = _norm_buysell_key(r[0])
            if not bsn or bsn in out:
                continue
            out[bsn] = {
                "customer_nm": _norm_str(r[1]),
                "final_vendor_nm": _norm_str(r[2]),
                "ref_sono": _norm_str(r[3]),
            }

    def _merge_ranked_into_out(r):
        if not r or len(r) < 4:
            return
        bsn = _norm_buysell_key(r[0])
        if not bsn or bsn not in out:
            return
        cur = out[bsn]
        c = _norm_str(r[1])
        v = _norm_str(r[2])
        s = _norm_str(r[3])
        if c and not cur.get("customer_nm"):
            cur["customer_nm"] = c
        if v and not cur.get("final_vendor_nm"):
            cur["final_vendor_nm"] = v
        if s and not cur.get("ref_sono"):
            cur["ref_sono"] = s

    need_ranked_fill = sorted(
        {
            k
            for k in keys
            if k in out
            and (not out[k].get("customer_nm") or not out[k].get("final_vendor_nm"))
        }
    )
    for i in range(0, len(need_ranked_fill), chunk):
        part = need_ranked_fill[i : i + chunk]
        ph = ",".join("?" * len(part))
        sql = f"""
WITH ranked AS (
    SELECT
        LTRIM(RTRIM(im.BuySellNo)) AS BuySellNo,
        im.CustomerName,
        im.FinalVendorName,
        im.RefSoNo,
        ROW_NUMBER() OVER (
            PARTITION BY LTRIM(RTRIM(im.BuySellNo))
            ORDER BY
                CASE
                    WHEN NULLIF(LTRIM(RTRIM(im.CustomerName)), N'') IS NOT NULL
                      OR NULLIF(LTRIM(RTRIM(im.FinalVendorName)), N'') IS NOT NULL
                    THEN 0
                    ELSE 1
                END,
                im.InvoiceMasterID DESC
        ) AS rn
    FROM dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
    WHERE im.SourceDatabase = N'Cietrade'
      AND LTRIM(RTRIM(im.BuySellNo)) IN ({ph})
)
SELECT
    BuySellNo,
    NULLIF(LTRIM(RTRIM(CustomerName)), N'') AS CustomerName,
    NULLIF(LTRIM(RTRIM(FinalVendorName)), N'') AS FinalVendorName,
    NULLIF(LTRIM(RTRIM(RefSoNo)), N'') AS RefSoNo
FROM ranked
WHERE rn = 1
"""
        try:
            raw = db_service.execute_query(sql, tuple(part), database_name=ledger_db)
        except Exception as e:
            logger.warning("cac PIM ranked fill-in failed: %s", e)
            continue
        for r in raw or []:
            _merge_ranked_into_out(r)

    return out


def _cac_apply_pim_fallback(pim_by_bs, bsn_key, customer_nm, final_vendor_nm, ref_sono):
    """Fill â€” / empty from pim_by_bs for normalized BuySell key."""
    pix = None
    if pim_by_bs and bsn_key:
        pix = pim_by_bs.get(_norm_buysell_key(bsn_key)) or pim_by_bs.get(_norm_str(bsn_key))
    if not pix:
        return customer_nm, final_vendor_nm, ref_sono
    if customer_nm == "â€”" or not str(customer_nm).strip():
        c = _norm_str(pix.get("customer_nm"))
        if c:
            customer_nm = c
    if final_vendor_nm == "â€”" or not str(final_vendor_nm).strip():
        v = _norm_str(pix.get("final_vendor_nm"))
        if v:
            final_vendor_nm = v
    if not (ref_sono or "").strip():
        s = _norm_str(pix.get("ref_sono"))
        if s:
            ref_sono = s
    return customer_nm, final_vendor_nm, ref_sono


def _cac_merge_ledger_wks_with_metadata(ledger_wks_rows, detail_raw, members_raw, member_map, ledger_db=None, source_last_refresh=None):
    """
    Worksheet detail rows: numbers from ledger+IC wks_rows (same as trade-type summary);
    customer/vendor/ref/members from Costing_FinalWKS / member tables when keys match.
    Falls back to PIM + BuySell when the costing row is missing or has blank customer/vendor.
    Resolves Final WKS membership from all active finals + IC/Related edges (not only the
    period-scoped costing refresh), so cluster roll-up applies for every trade type.
    """
    t_setup_start = time.perf_counter()
    finals_by_bs = {}
    for r in detail_raw or []:
        if len(r) < 15:
            continue
        fb = _norm_buysell_key(r[0])
        if fb:
            finals_by_bs[fb] = r

    mem_to_final = {}
    for mr in members_raw or []:
        if len(mr) < 2:
            continue
        fin = _norm_buysell_key(mr[0])
        mw = _norm_buysell_key(mr[1])
        if fin and mw:
            mem_to_final[mw] = fin

    wks_set = {_norm_buysell_key(wr.get("wks_no")) for wr in (ledger_wks_rows or [])}
    wks_set.discard("")
    wks_set.discard("â€”")
    t_setup = time.perf_counter() - t_setup_start

    t_cluster_start = time.perf_counter()
    cluster_wks_to_final = (
        _cac_fetch_wks_to_final_cluster_map(ledger_db, wks_set, source_last_refresh=source_last_refresh)
        if ledger_db and wks_set
        else {}
    )
    t_cluster = time.perf_counter() - t_cluster_start

    def _resolve_final_key(wn_bs):
        """
        Resolve the costing-cache final BuySell for a worksheet.

        Previously, if wn_bs appeared in finals_by_bs (its own row in the period
        Costing_FinalWKS table), we returned immediately and never applied IC /
        Related / member edges. That split one commercial cluster into multiple
        UI rows (e.g. purchase on one BuySell, sales on another). Follow
        cluster_wks_to_final and mem_to_final first, chaining until stable, so a
        member always rolls up to the true final even when it also has a
        standalone final row in the refresh snapshot.
        """
        if not wn_bs or wn_bs == "â€”":
            return wn_bs
        cur = _norm_buysell_key(wn_bs) or wn_bs
        if not cur or cur == "â€”":
            return wn_bs
        seen = set()
        for _ in range(32):
            if cur in seen:
                break
            seen.add(cur)
            nxt = cluster_wks_to_final.get(cur) or mem_to_final.get(cur)
            nxt = _norm_buysell_key(nxt) if nxt else ""
            if not nxt or nxt == cur:
                break
            cur = nxt
        return cur

    t_need_start = time.perf_counter()
    need_pim = set()
    for wr in ledger_wks_rows or []:
        wn_bs = _norm_buysell_key(wr.get("wks_no"))
        if not wn_bs or wn_bs == "â€”":
            continue
        final_key = _resolve_final_key(wn_bs)
        fr = finals_by_bs.get(final_key)
        if fr is None or len(fr) < 15:
            need_pim.add(final_key)
            if wn_bs != final_key:
                need_pim.add(wn_bs)
        elif not _norm_str(fr[4]) or not _norm_str(fr[5]):
            fb0 = _norm_buysell_key(fr[0])
            if fb0:
                need_pim.add(fb0)
    t_need = time.perf_counter() - t_need_start

    t_pim_start = time.perf_counter()
    pim_by_bs = _cac_pim_lookup_for_buysells(ledger_db, need_pim) if ledger_db else {}
    t_pim = time.perf_counter() - t_pim_start

    t_loop_start = time.perf_counter()
    out = []
    for wr in ledger_wks_rows or []:
        raw_wn = wr.get("wks_no")
        wks_no = _norm_buysell_key(raw_wn) or _norm_str(raw_wn) or "â€”"
        final_key = _resolve_final_key(wks_no) if wks_no != "â€”" else "â€”"
        fr = finals_by_bs.get(final_key) if final_key != "â€”" else None

        if fr is not None and len(fr) >= 15:
            customer_nm = _norm_str(fr[4]) or "â€”"
            final_vendor_nm = _norm_str(fr[5]) or "â€”"
            ref_sono = _norm_str(fr[6]) or ""
            final_buysell_no = _norm_buysell_key(fr[0]) or wks_no
            final_company_nm = _norm_str(fr[3]) or wr.get("final_company_nm") or "â€”"
            trade_type = wr.get("trade_type") or _norm_str(fr[2]) or "â€”"
            members = member_map.get(final_key, []) or []
            mc = int(fr[1] or 0) if not members else len(members)
            customer_nm, final_vendor_nm, ref_sono = _cac_apply_pim_fallback(
                pim_by_bs, final_buysell_no, customer_nm, final_vendor_nm, ref_sono
            )
        else:
            ref_sono = ""
            final_buysell_no = (_norm_buysell_key(final_key) or wks_no) if final_key != "â€”" else wks_no
            final_company_nm = wr.get("final_company_nm") or "â€”"
            trade_type = wr.get("trade_type") or "â€”"
            members = member_map.get(final_key, []) or member_map.get(wks_no, []) or []
            mc = len(members)
            customer_nm = "â€”"
            final_vendor_nm = "â€”"
            customer_nm, final_vendor_nm, ref_sono = _cac_apply_pim_fallback(
                pim_by_bs, final_buysell_no, customer_nm, final_vendor_nm, ref_sono
            )
            customer_nm, final_vendor_nm, ref_sono = _cac_apply_pim_fallback(
                pim_by_bs, final_key, customer_nm, final_vendor_nm, ref_sono
            )
            customer_nm, final_vendor_nm, ref_sono = _cac_apply_pim_fallback(
                pim_by_bs, wks_no, customer_nm, final_vendor_nm, ref_sono
            )

        out.append(
            {
                "final_buysell_no": final_buysell_no,
                "wks_no": wks_no,
                "member_count": mc,
                "trade_type": trade_type,
                "final_company_nm": final_company_nm,
                "customer_nm": customer_nm,
                "final_vendor_nm": final_vendor_nm,
                "ref_sono": ref_sono,
                "total_sales": float(wr.get("total_sales") or 0),
                "purchase": float(wr.get("purchase") or 0),
                "commission": float(wr.get("commission") or 0),
                "credit_insurance": float(wr.get("credit_insurance") or 0),
                "other": float(wr.get("other") or 0),
                "lc_fees": float(wr.get("lc_fees") or 0),
                "row_total": float(wr.get("row_total") or 0),
                "ic_elim_sales": float(wr.get("ic_elim_sales") or 0),
                "ic_elim_purchase": float(wr.get("ic_elim_purchase") or 0),
                "members": members,
            }
        )

    out.sort(key=lambda x: ((x.get("trade_type") or ""), str(x.get("wks_no") or "")))
    t_loop = time.perf_counter() - t_loop_start
    logger.warning(
        "[CAC PERF] merge_metadata sub-times: setup=%.3fs cluster_map=%.3fs "
        "need_pim_scan=%.3fs pim_lookup=%.3fs python_loop=%.3fs "
        "(ledger_wks_rows=%d wks_set=%d need_pim=%d cluster_map_size=%d pim_size=%d)",
        t_setup, t_cluster, t_need, t_pim, t_loop,
        len(ledger_wks_rows or []), len(wks_set),
        len(need_pim), len(cluster_wks_to_final), len(pim_by_bs),
    )
    return out


# Costing_FinalWKS_Profitability_IC_Adjust_Cietrade (see sql/Costing_FinalWKS_Profitability_IC_Adjust.sql)
_CAC_FINAL_WKS_SQL = """
SELECT
    c.FinalBuySellNo,
    c.MemberWksCount,
    c.TradeType,
    c.FinalCompanyNm,
    NULLIF(LTRIM(RTRIM(im.CustomerName)), N'') AS CustomerName,
    NULLIF(LTRIM(RTRIM(im.FinalVendorName)), N'') AS FinalVendorName,
    NULLIF(LTRIM(RTRIM(COALESCE(im.RefSoNo, bs.REFSONo))), N'') AS RefSoNo,
    c.TotalSales,
    c.TotalPurchase,
    c.Commission,
    c.CreditInsurance,
    c.OtherAmount,
    c.LcFees,
    c.ICEliminationSales,
    c.ICEliminationPurchase
FROM dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade AS c
LEFT JOIN cietrade.dbo.BuySell AS bs WITH (NOLOCK)
    ON LTRIM(RTRIM(bs.BuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
    ON im.SourceDatabase = N'Cietrade'
   AND LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(c.FinalBuySellNo))
WHERE c.PeriodFrom = ? AND c.PeriodTo = ?
ORDER BY c.FinalBuySellNo
"""

_CAC_MEMBER_SQL = """
SELECT
    FinalBuySellNo,
    MemberWksNo,
    TradeType,
    CompanyNm,
    TotalSales,
    TotalPurchase,
    Commission,
    CreditInsurance,
    OtherAmount,
    LcFees,
    ICEliminationSales,
    ICEliminationPurchase
FROM dbo.Costing_FinalWKS_Member_Profitability_Cietrade
WHERE PeriodFrom = ? AND PeriodTo = ?
ORDER BY FinalBuySellNo, MemberWksNo
"""

# Six main buckets (Gross Profit = sum of these; IC elimination columns are separate).
_CAC_FINAL_WKS_COLUMNS = [
    ("total_sales", "Total sales"),
    ("purchase", "Total purchase"),
    ("commission", "Commission"),
    ("credit_insurance", "Credit insurance"),
    ("other", "Other"),
    ("lc_fees", "LC fees"),
]

# Trade types that roll up worksheet detail rows by RefSoNo (same rules for each).
_REFSO_AGGREGATE_TRADE_NORMS = frozenset(
    {
        "PAPER/PULP",
        "CONSUMABLES",
        "TRADEPETROCHEMICAL",
        "FINPAPER",
    }
)


def _norm_trade_type_compact(trade_type):
    """Uppercase, strip, remove internal spaces (Trade Petrochemical â†’ TRADEPETROCHEMICAL)."""
    if not trade_type:
        return ""
    return "".join(str(trade_type).strip().upper().split())


def _is_refso_aggregate_trade(trade_type):
    """Paper/Pulp, Consumables, Trade Petrochemical, Finpaper: merge detail rows by RefSoNo when set."""
    s = _norm_trade_type_compact(trade_type)
    return bool(s) and s in _REFSO_AGGREGATE_TRADE_NORMS


def _is_paper_pulp_trade(trade_type):
    """Backward-compatible alias: only Paper/Pulp, not other RefSo aggregate types."""
    return _norm_trade_type_compact(trade_type) == "PAPER/PULP"


def _cac_float_cell(val):
    try:
        return float(val or 0)
    except (TypeError, ValueError):
        return 0.0


def _cac_worksheet_detail_row_from_sql_row(row):
    """
    Map one dbo.COPAP_CAC_WorksheetDetail_Get row to worksheet dict (column order must match that proc).
    Final consolidation is already applied in sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh.
    """
    if not row or len(row) < 15:
        return None
    fb = _norm_buysell_key(row[0]) or _norm_str(row[0]) or "â€”"
    ts = _cac_float_cell(row[7])
    tp = _cac_float_cell(row[8])
    cm = _cac_float_cell(row[9])
    ci_amt = _cac_float_cell(row[10])
    ot = _cac_float_cell(row[11])
    lf = _cac_float_cell(row[12])
    ies = _cac_float_cell(row[13])
    iep = _cac_float_cell(row[14])
    row_total = ts + tp + cm + ci_amt + ot + lf
    cust = _norm_str(row[4])
    vend = _norm_str(row[5])
    return {
        "final_buysell_no": fb,
        "wks_no": fb,
        "member_count": int(row[1] or 0),
        "trade_type": _norm_str(row[2]) or "â€”",
        "final_company_nm": _norm_str(row[3]) or "â€”",
        "customer_nm": cust if cust else "â€”",
        "final_vendor_nm": vend if vend else "â€”",
        "ref_sono": _norm_str(row[6]) or "",
        "total_sales": ts,
        "purchase": tp,
        "commission": cm,
        "credit_insurance": ci_amt,
        "other": ot,
        "lc_fees": lf,
        "row_total": row_total,
        "ic_elim_sales": ies,
        "ic_elim_purchase": iep,
        "members": [],
    }


def _cac_member_row_dict(r):
    """Single row from Costing_FinalWKS_Member_Profitability_Cietrade."""
    if len(r) < 12:
        return None
    ts = _cac_float_cell(r[4])
    tp = _cac_float_cell(r[5])
    cm = _cac_float_cell(r[6])
    ci = _cac_float_cell(r[7])
    ot = _cac_float_cell(r[8])
    lf = _cac_float_cell(r[9])
    ies = _cac_float_cell(r[10])
    iep = _cac_float_cell(r[11])
    return {
        "member_wks": _norm_str(r[1]) or "â€”",
        "trade_type": _norm_str(r[2]) or "â€”",
        "company_nm": _norm_str(r[3]) or "â€”",
        "total_sales": ts,
        "purchase": tp,
        "commission": cm,
        "credit_insurance": ci,
        "other": ot,
        "lc_fees": lf,
        "row_total": ts + tp + cm + ci + ot + lf,
        "ic_elim_sales": ies,
        "ic_elim_purchase": iep,
    }


def _build_final_wks_costing_rows(raw_rows):
    """Map cached final-WKS cluster rows (one row per final BuySell before PAPER/PULP RefSoNo merge)."""
    out = []
    for r in raw_rows or []:
        if len(r) < 15:
            continue
        ts = _cac_float_cell(r[7])
        tp = _cac_float_cell(r[8])
        cm = _cac_float_cell(r[9])
        ci_amt = _cac_float_cell(r[10])
        ot = _cac_float_cell(r[11])
        lf = _cac_float_cell(r[12])
        ies = _cac_float_cell(r[13])
        iep = _cac_float_cell(r[14])
        row_total = ts + tp + cm + ci_amt + ot + lf
        ref_sono = _norm_str(r[6]) or ""
        out.append(
            {
                "final_buysell_no": _norm_str(r[0]) or "â€”",
                "wks_no": _norm_str(r[0]) or "â€”",
                "member_count": int(r[1] or 0),
                "trade_type": _norm_str(r[2]) or "â€”",
                "final_company_nm": _norm_str(r[3]) or "â€”",
                "customer_nm": _norm_str(r[4]) or "â€”",
                "final_vendor_nm": _norm_str(r[5]) or "â€”",
                "ref_sono": ref_sono,
                "total_sales": ts,
                "purchase": tp,
                "commission": cm,
                "credit_insurance": ci_amt,
                "other": ot,
                "lc_fees": lf,
                "row_total": row_total,
                "ic_elim_sales": ies,
                "ic_elim_purchase": iep,
                "members": [],
            }
        )
    return out


def _merge_wks_rows_by_refso(grp):
    """Sum profitability for multiple finals sharing the same RefSoNo (RefSo aggregate trade types)."""
    grp = sorted(grp, key=lambda x: x.get("final_buysell_no") or x.get("wks_no") or "")
    first = grp[0]
    keys = [k[0] for k in _CAC_FINAL_WKS_COLUMNS]
    merged = {k: 0.0 for k in keys}
    for r in grp:
        for k in keys:
            merged[k] += float(r.get(k) or 0.0)
    row_total = sum(merged[k] for k in keys)
    mc = sum(int(r.get("member_count") or 0) for r in grp)
    ies = sum(float(r.get("ic_elim_sales") or 0.0) for r in grp)
    iep = sum(float(r.get("ic_elim_purchase") or 0.0) for r in grp)
    seen_m = set()
    members = []
    for r in grp:
        for m in r.get("members") or []:
            mk = m.get("member_wks")
            if mk and mk not in seen_m:
                seen_m.add(mk)
                members.append(m)

    def _pick_first_nonempty(field):
        for r in grp:
            v = r.get(field)
            if v and str(v).strip() and str(v).strip() != "â€”":
                return v
        return first.get(field) or "â€”"

    ref = (first.get("ref_sono") or "").strip()
    return {
        "final_buysell_no": first.get("final_buysell_no"),
        "wks_no": ref or first.get("wks_no"),
        "member_count": mc,
        "trade_type": first.get("trade_type") or "â€”",
        "final_company_nm": _pick_first_nonempty("final_company_nm"),
        "customer_nm": _pick_first_nonempty("customer_nm"),
        "final_vendor_nm": _pick_first_nonempty("final_vendor_nm"),
        "ref_sono": ref,
        "refso_aggregate": True,
        **{k: merged[k] for k in keys},
        "row_total": row_total,
        "ic_elim_sales": ies,
        "ic_elim_purchase": iep,
        "members": members,
    }


def _merge_wks_rows_same_final(grp):
    """
    Sum ledger+IC buckets for worksheets that belong to the same FinalBuySellNo (one UI row per final cluster).
    """
    grp = sorted(grp, key=lambda x: str(x.get("wks_no") or ""))
    first = grp[0]
    fb = _norm_buysell_key(first.get("final_buysell_no")) or _norm_buysell_key(first.get("wks_no")) or ""
    anchor = None
    for r in grp:
        if _norm_buysell_key(r.get("wks_no")) == _norm_buysell_key(r.get("final_buysell_no")):
            anchor = r
            break
    pick_src = anchor or first
    keys = [k[0] for k in _CAC_FINAL_WKS_COLUMNS]
    merged = {k: 0.0 for k in keys}
    for r in grp:
        for k in keys:
            merged[k] += float(r.get(k) or 0.0)
    row_total = sum(merged[k] for k in keys)
    ies = sum(float(r.get("ic_elim_sales") or 0.0) for r in grp)
    iep = sum(float(r.get("ic_elim_purchase") or 0.0) for r in grp)
    seen_m = set()
    members = []
    for r in grp:
        for m in r.get("members") or []:
            mk = m.get("member_wks")
            if mk and mk not in seen_m:
                seen_m.add(mk)
                members.append(m)

    def _pick_first_nonempty(field):
        order = [anchor, first] + grp if anchor else [first] + grp
        for r in order:
            if not r:
                continue
            v = r.get(field)
            if v and str(v).strip() and str(v).strip() != "â€”":
                return v
        return pick_src.get(field) or "â€”"

    ref = ""
    for r in [anchor, first] + grp if anchor else [first] + grp:
        if not r:
            continue
        s = (r.get("ref_sono") or "").strip()
        if s:
            ref = s
            break

    mc = max((int(r.get("member_count") or 0) for r in grp), default=0)
    if not mc and members:
        mc = len(members)

    return {
        "final_buysell_no": pick_src.get("final_buysell_no"),
        "wks_no": fb or pick_src.get("wks_no"),
        "member_count": mc,
        "trade_type": pick_src.get("trade_type") or "â€”",
        "final_company_nm": _pick_first_nonempty("final_company_nm"),
        "customer_nm": _pick_first_nonempty("customer_nm"),
        "final_vendor_nm": _pick_first_nonempty("final_vendor_nm"),
        "ref_sono": ref,
        "final_wks_cluster_aggregate": True,
        **{k: merged[k] for k in keys},
        "row_total": row_total,
        "ic_elim_sales": ies,
        "ic_elim_purchase": iep,
        "members": members,
    }


def _aggregate_wks_rows_by_final_buysell(rows):
    """Collapse multiple ledger lines per final cluster into one row (before PAPER/PULP RefSo merge)."""
    if not rows:
        return []
    buckets = defaultdict(list)
    for r in rows:
        fb = _norm_buysell_key(r.get("final_buysell_no"))
        wn = _norm_buysell_key(r.get("wks_no"))
        key = fb or wn or "â€”"
        buckets[key].append(r)
    out = []
    for _key, grp in buckets.items():
        if len(grp) == 1:
            out.append(dict(grp[0]))
        else:
            out.append(_merge_wks_rows_same_final(grp))
    out.sort(key=lambda x: (x.get("trade_type") or "", str(x.get("wks_no") or "")))
    return out


def _cac_cluster_wks_csv_for_row(wr: dict) -> str:
    """Comma-separated BuySell keys for cluster journal API (matches template cluster_wks_csv)."""
    parts = []
    fb = _norm_str(wr.get("final_buysell_no"))
    if fb and fb != "â€”":
        parts.append(fb)
    for m in wr.get("members") or []:
        if not m:
            continue
        mw = _norm_str(m.get("member_wks"))
        if mw and mw != "â€”" and mw not in parts:
            parts.append(mw)
    if not parts:
        wn = _norm_str(wr.get("wks_no"))
        if wn and wn != "â€”":
            parts.append(wn)
    return ",".join(parts)


def _cac_member_dict_json_safe(m: dict) -> dict:
    if not m:
        return {}
    return {
        "member_wks": m.get("member_wks") or "â€”",
        "trade_type": m.get("trade_type") or "â€”",
        "company_nm": m.get("company_nm") or "â€”",
        "total_sales": float(m.get("total_sales") or 0),
        "purchase": float(m.get("purchase") or 0),
        "commission": float(m.get("commission") or 0),
        "credit_insurance": float(m.get("credit_insurance") or 0),
        "other": float(m.get("other") or 0),
        "lc_fees": float(m.get("lc_fees") or 0),
        "row_total": float(m.get("row_total") or 0),
        "ic_elim_sales": float(m.get("ic_elim_sales") or 0),
        "ic_elim_purchase": float(m.get("ic_elim_purchase") or 0),
    }


def _cac_row_to_client_dict(wr: dict) -> dict:
    """JSON-serializable worksheet row for client-side filter + render (expand / journals)."""
    keys = [k for k, _ in _CAC_FINAL_WKS_COLUMNS]
    members_in = wr.get("members") or []
    members_out = [_cac_member_dict_json_safe(m) for m in members_in if m]
    d = {
        "final_buysell_no": wr.get("final_buysell_no"),
        "wks_no": wr.get("wks_no") or "â€”",
        "trade_type": wr.get("trade_type") or "â€”",
        "customer_nm": wr.get("customer_nm") or "â€”",
        "final_vendor_nm": wr.get("final_vendor_nm") or "â€”",
        "ref_sono": wr.get("ref_sono") or "",
        "row_total": float(wr.get("row_total") or 0),
        "members": members_out,
        "cluster_wks_csv": _cac_cluster_wks_csv_for_row(wr),
    }
    for k in keys:
        d[k] = float(wr.get(k) or 0)
    return d


def _aggregate_wks_display_rows(rows):
    """After final-cluster rollup: RefSo aggregate trade types + RefSoNo â†’ one row per RefSoNo with summed amounts."""
    if not rows:
        return []
    refso_groups = defaultdict(list)
    rest = []
    for r in rows:
        ref = (r.get("ref_sono") or "").strip()
        tt_key = _norm_trade_type_compact(r.get("trade_type"))
        if _is_refso_aggregate_trade(r.get("trade_type")) and ref:
            refso_groups[(ref, tt_key)].append(r)
        else:
            rr = dict(r)
            if _is_refso_aggregate_trade(r.get("trade_type")) and not ref:
                rr["wks_no"] = rr.get("final_buysell_no") or rr.get("wks_no")
            rest.append(rr)
    merged_refso = [_merge_wks_rows_by_refso(g) for g in refso_groups.values()]
    combined = rest + merged_refso
    combined.sort(key=lambda x: (x.get("trade_type") or "", x.get("wks_no") or ""))
    return combined


_WKS_PAGE_SIZE_DEFAULT = 15
_WKS_PAGE_SIZE_MIN = 10
_WKS_PAGE_SIZE_MAX = 200


def _cac_filter_params():
    return {
        "trade": (request.args.get("flt_trade") or "").strip() or None,
        "customer": (request.args.get("flt_customer") or "").strip() or None,
        "vendor": (request.args.get("flt_vendor") or "").strip() or None,
        "id_q": (request.args.get("flt_id") or "").strip() or None,
    }


def _build_cac_excel_export_payload(report, wks_filtered, date_from, date_to):
    """
    JSON-serializable structure for client-side ExcelJS export (same approach as outstanding-overdue).
    """
    if not report:
        return None
    metrics = report.get("summary_transpose_metrics") or []
    summary_headers = ["Trade type"] + [lbl for _, lbl in metrics] + ["Gross profit"]
    summary_rows = []
    for r in report.get("summary_transpose_rows") or []:
        row = [r.get("trade_type") or "â€”"]
        for mk, _ in metrics:
            row.append(float(r.get(mk) or 0))
        row.append(float(r.get("gross_profit") or 0))
        summary_rows.append(row)
    tot = report.get("summary_transpose_totals") or {}
    summary_footer = [tot.get("trade_type") or "Total"]
    for mk, _ in metrics:
        summary_footer.append(float(tot.get(mk) or 0))
    summary_footer.append(float(tot.get("gross_profit") or 0))

    wcols = report.get("wks_columns") or []
    detail_headers = ["ID", "Trade type", "Customer", "Final vendor"] + [lbl for _, lbl in wcols] + ["Gross profit"]
    detail_rows = []
    for wr in wks_filtered or []:
        row = [
            wr.get("wks_no") or "â€”",
            wr.get("trade_type") or "â€”",
            wr.get("customer_nm") or "â€”",
            wr.get("final_vendor_nm") or "â€”",
        ]
        for k, _ in wcols:
            row.append(float(wr.get(k) or 0))
        row.append(float(wr.get("row_total") or 0))
        detail_rows.append(row)

    return {
        "period": {"from": date_from, "to": date_to},
        "summary": {"headers": summary_headers, "rows": summary_rows, "footer": summary_footer},
        "detail": {"headers": detail_headers, "rows": detail_rows},
    }


def _cac_row_matches_filters(wr, f):
    if not f:
        return True
    if f.get("trade"):
        if _norm_str(wr.get("trade_type")) != f["trade"]:
            return False
    if f.get("customer"):
        hay = (_norm_str(wr.get("customer_nm")) or "").lower()
        if f["customer"].lower() not in hay:
            return False
    if f.get("vendor"):
        hay = (_norm_str(wr.get("final_vendor_nm")) or "").lower()
        if f["vendor"].lower() not in hay:
            return False
    if f.get("id_q"):
        parts = [
            _norm_str(wr.get("wks_no")),
            _norm_str(wr.get("ref_sono")),
            _norm_str(wr.get("final_buysell_no")),
        ]
        blob = " ".join(parts).lower()
        if f["id_q"].lower() not in blob:
            return False
    return True


def _cac_trade_type_options(wks_all):
    opts = set()
    for w in wks_all or []:
        if not w:
            continue
        t = _norm_str(w.get("trade_type"))
        if t:
            opts.add(t)
    return sorted(opts, key=lambda x: (x == "â€”", x.casefold()))


def _cac_pagination_params():
    p = request.args.get("page", type=int)
    if p is None:
        p = request.args.get("wks_page", type=int)
    if not p:
        p = 1
    ps = request.args.get("page_size", type=int)
    if ps is None:
        ps = request.args.get("wks_page_size", type=int)
    if not ps:
        ps = _WKS_PAGE_SIZE_DEFAULT
    ps = min(_WKS_PAGE_SIZE_MAX, max(_WKS_PAGE_SIZE_MIN, ps))
    p = max(1, p)
    return p, ps


def _cac_parse_wks_csv(wks_csv):
    """Unique trimmed worksheet / BuySell keys from comma-separated query value."""
    seen = set()
    out = []
    for part in (wks_csv or "").split(","):
        w = _norm_str(part)
        if not w or w == "â€”":
            continue
        if w not in seen:
            seen.add(w)
            out.append(w)
    return out


def _cac_ledger_row_to_api_dict(row):
    """COPAP_TRANSACTION_LEDGER_V2 row â†’ JSON-safe dict (see procedure column order)."""
    if not row or len(row) < 29:
        return None

    def cell(i):
        v = row[i]
        return "" if v is None else str(v).strip()

    try:
        amt = float(row[_COL_HC_AMOUNT] or 0)
    except (TypeError, ValueError):
        amt = 0.0
    return {
        "tran_type": cell(0),
        "customer": cell(8),
        "customer_id": cell(9),
        "vendor": cell(10),
        "vendor_id": cell(11),
        "gl_acct": cell(12),
        "hc_amount": amt,
        "description": cell(_COL_DESCRIPTION),
        "statement_type": cell(_COL_STATEMENT_TYPE),
        "profitability_component": cell(_COL_PROFITABILITY_COMPONENT),
        "wks_no": cell(_COL_WKS_NO),
    }


def _cac_ic_row_to_api_dict(row):
    """COPAP_IntercompanyTransactionJournal final SELECT (see .sql lines 211â€“228)."""
    if not row or len(row) < 17:
        return None

    def c(i):
        v = row[i]
        return "" if v is None else str(v).strip()

    pd = row[2]
    if hasattr(pd, "isoformat"):
        post_date = pd.isoformat()[:10]
    elif pd is not None:
        post_date = str(pd)[:10]
    else:
        post_date = ""
    try:
        amt = float(row[16] or 0)
    except (TypeError, ValueError):
        amt = 0.0
    return {
        "inter_company": c(0),
        "journal": c(1),
        "post_date": post_date,
        "wks_no": c(3),
        "vendor": c(6),
        "customer": c(8),
        "gl_acct": c(15),
        "amount_usd": amt,
    }


def _fetch_cluster_ledger_and_ic_legacy(ledger_db, date_from, date_to, wks_list):
    """N+1 SQL round trips (fallback if dbo.COPAP_ClusterJournals_Get is not deployed)."""
    ledger_rows = []
    for wks in wks_list:
        raw = db_service.execute_query(
            "EXEC dbo.COPAP_TRANSACTION_LEDGER_V2 ?, ?, ?",
            (date_from, date_to, wks),
            database_name=ledger_db,
        )
        for row in raw or []:
            d = _cac_ledger_row_to_api_dict(row)
            if d:
                ledger_rows.append(d)
    ledger_rows.sort(key=lambda x: (x["wks_no"], x["tran_type"], x["gl_acct"]))

    wks_set = {_norm_str(w) for w in wks_list}
    ic_raw = db_service.execute_query(
        "EXEC dbo.COPAP_IntercompanyTransactionJournal ?, ?, ?",
        ("", date_from, date_to),
        database_name=ledger_db,
    )
    ic_rows = []
    for row in ic_raw or []:
        d = _cac_ic_row_to_api_dict(row)
        if not d:
            continue
        if _norm_str(d["wks_no"]) in wks_set:
            ic_rows.append(d)
    ic_rows.sort(key=lambda x: (x["wks_no"], x["post_date"], x["journal"]))
    return ledger_rows, ic_rows


def _fetch_cluster_ledger_and_ic(ledger_db, date_from, date_to, wks_list):
    """
    Prefer dbo.COPAP_ClusterJournals_Get: one round-trip, two result sets (merged ledger + filtered IC).
    Falls back to per-worksheet ledger calls if the procedure is missing or errors.
    """
    wks_csv = ",".join(wks_list)
    try:
        raw_ledger, raw_ic = db_service.execute_sproc_two_result_sets(
            "EXEC dbo.COPAP_ClusterJournals_Get ?, ?, ?",
            (date_from, date_to, wks_csv),
            database_name=ledger_db,
        )
    except Exception as e:
        logger.warning(
            "COPAP_ClusterJournals_Get failed (%s); using legacy per-worksheet fetches.",
            e,
        )
        return _fetch_cluster_ledger_and_ic_legacy(ledger_db, date_from, date_to, wks_list)

    ledger_rows = []
    for row in raw_ledger or []:
        d = _cac_ledger_row_to_api_dict(row)
        if d:
            ledger_rows.append(d)
    ledger_rows.sort(key=lambda x: (x["wks_no"], x["tran_type"], x["gl_acct"]))

    ic_rows = []
    for row in raw_ic or []:
        d = _cac_ic_row_to_api_dict(row)
        if d:
            ic_rows.append(d)
    ic_rows.sort(key=lambda x: (x["wks_no"], x["post_date"], x["journal"]))
    return ledger_rows, ic_rows


def _fetch_cac_comparison_data(cfg, date_from, date_to, force_refresh=False):
    """
    Ledger summary + final-WKS worksheet rows (aggregated). Returns
    (error_message, row_count, report, wks_all, final_wks_count).

    Summary table: ledger-based (_build_costing_accounting_report over COPAP_TRANSACTION_LEDGER_V2),
    same basis as before cache shortcuts â€” do not replace with member-cache GROUP BY TradeType.

    Worksheet detail: SQL from Costing_FinalWKS cache after sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh.
    """
    t_total = time.perf_counter()
    try:
        ledger_db = cfg.LEDGER_DATABASE

        # PIM refresh (sp_RefreshProfitabilityData_Cietrade) is NOT run here: that procedure
        # MERGEs all invoiced BuySell and re-resolves Final Vendor for the full master table,
        # which is too slow for every page view. Use ?refresh_pim=1 (see route) when needed.
        #
        cache_count = 0
        cache_last_refresh = None
        t_step = time.perf_counter()
        try:
            cache_probe = db_service.execute_query(
                """
                SELECT COUNT(1), MAX(RefreshedUtc)
                FROM dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade
                WHERE PeriodFrom = ? AND PeriodTo = ?
                """,
                (date_from, date_to),
                database_name=ledger_db,
            )
            if cache_probe and cache_probe[0]:
                cache_count = int(cache_probe[0][0] or 0)
                cache_last_refresh = cache_probe[0][1]
        except Exception as e:
            logger.warning("CAC cache probe failed (%s); forcing refresh path.", e)
            cache_count = 0
        t_cache_probe = time.perf_counter() - t_step

        source_last_refresh = None
        t_step = time.perf_counter()
        try:
            src_probe = db_service.execute_query(
                """
                SELECT MAX(src.LastRefresh) AS SourceLastRefresh
                FROM (
                    SELECT MAX(LastRefreshedUtc) AS LastRefresh FROM dbo.BuySell_FinalWKS_Cietrade WITH (NOLOCK)
                    UNION ALL
                    SELECT MAX(LastRefreshedUtc) AS LastRefresh FROM dbo.BuySell_RelatedWorksheets_Cietrade WITH (NOLOCK)
                    UNION ALL
                    SELECT MAX(CreatedAtUtc) AS LastRefresh FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade WITH (NOLOCK)
                ) AS src
                """,
                (),
                database_name=ledger_db,
            )
            if src_probe and src_probe[0]:
                source_last_refresh = src_probe[0][0]
        except Exception as e:
            logger.warning("CAC source freshness probe failed (%s).", e)
        t_source_probe = time.perf_counter() - t_step

        # In-process memo: if we already built the same payload for this
        # (date_from, date_to, ledger_db) and neither the worksheet-cache table
        # nor the BuySell source signals have moved, skip every heavy step.
        cache_key = (date_from, date_to, ledger_db)
        if not force_refresh:
            with _CAC_CACHE_LOCK:
                entry = _CAC_CACHE.get(cache_key)
                if entry is not None:
                    age = time.monotonic() - entry["cached_at"]
                    if (
                        age < _CAC_CACHE_TTL_SEC
                        and entry["cache_count"] == cache_count
                        and entry["cache_last_refresh"] == cache_last_refresh
                        and entry["source_last_refresh"] == source_last_refresh
                    ):
                        _CAC_CACHE.move_to_end(cache_key)
                        result = entry["result"]
                        logger.warning(
                            "[CAC PERF] memo HIT %s..%s db=%s age=%.1fs total=%.3fs (cache_probe=%.3fs source_probe=%.3fs)",
                            date_from, date_to, ledger_db,
                            age,
                            time.perf_counter() - t_total,
                            t_cache_probe, t_source_probe,
                        )
                        return result

        cache_is_stale = bool(
            cache_last_refresh
            and source_last_refresh
            and source_last_refresh > cache_last_refresh
        )
        should_refresh_cache = bool(force_refresh) or cache_count <= 0 or cache_is_stale

        # Consolidation (sp_Refresh_BuySell_Consolidation_Cietrade) MERGEs every
        # row in cietrade.dbo.BuySell against PIM regardless of date range and
        # measured ~90s in production. It only needs to run when its output
        # tables themselves are stale (or when an admin forces a refresh) â€” opening
        # a new date range is not a reason to re-consolidate. We rely on
        # source_last_refresh (= MAX timestamp across those output tables) as the
        # freshness signal; if it's within the TTL we skip the SP and just rebuild
        # the per-period FinalWKS cache, which is ~1s.
        consolidation_ttl_sec = _cac_consolidation_ttl_sec()
        consolidation_age_sec = None
        if source_last_refresh is not None:
            try:
                consolidation_age_sec = (
                    datetime.utcnow() - source_last_refresh
                ).total_seconds()
            except (TypeError, ValueError):
                consolidation_age_sec = None
        consolidation_is_fresh = (
            consolidation_age_sec is not None
            and consolidation_ttl_sec > 0
            and consolidation_age_sec < consolidation_ttl_sec
        )
        should_run_consolidation = bool(force_refresh) or (
            should_refresh_cache and not consolidation_is_fresh
        )
        # If we end up running consolidation, the BuySell_* timestamps will jump
        # forward and the period cache must be rebuilt to match.
        if should_run_consolidation:
            should_refresh_cache = True

        t_consolidation = 0.0
        t_finalwks_refresh = 0.0
        consolidation_skipped = should_refresh_cache and not should_run_consolidation
        if should_run_consolidation:
            # Keep Final/Related worksheet consolidation mapping current before
            # recalculating final-WKS profitability cache. Without this, stale
            # links can leave rows split under old Final IDs on the comparison page.
            t_step = time.perf_counter()
            try:
                db_service.execute_query(
                    "EXEC dbo.sp_Refresh_BuySell_Consolidation_Cietrade",
                    (),
                    database_name=ledger_db,
                )
            except Exception as e:
                logger.warning(
                    "sp_Refresh_BuySell_Consolidation_Cietrade failed (%s); continuing with existing consolidation map.",
                    e,
                )
            t_consolidation = time.perf_counter() - t_step

            # Consolidation jumped the BuySell_* timestamps forward. Re-probe so
            # the cluster-map cache (keyed on source_last_refresh) doesn't return
            # the pre-consolidation map for this request, and so the in-process
            # CAC memo we store at the end uses the correct freshness signal.
            try:
                src_probe2 = db_service.execute_query(
                    """
                    SELECT MAX(src.LastRefresh) AS SourceLastRefresh
                    FROM (
                        SELECT MAX(LastRefreshedUtc) AS LastRefresh FROM dbo.BuySell_FinalWKS_Cietrade WITH (NOLOCK)
                        UNION ALL
                        SELECT MAX(LastRefreshedUtc) AS LastRefresh FROM dbo.BuySell_RelatedWorksheets_Cietrade WITH (NOLOCK)
                        UNION ALL
                        SELECT MAX(CreatedAtUtc) AS LastRefresh FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade WITH (NOLOCK)
                    ) AS src
                    """,
                    (),
                    database_name=ledger_db,
                )
                if src_probe2 and src_probe2[0]:
                    source_last_refresh = src_probe2[0][0]
            except Exception as e:
                logger.warning("CAC source freshness re-probe after consolidation failed (%s).", e)

        if should_refresh_cache:
            t_step = time.perf_counter()
            db_service.execute_query(
                "EXEC dbo.sp_Costing_FinalWKS_Profitability_IC_Adjust_Refresh ?, ?, ?",
                (date_from, date_to, ""),
                database_name=ledger_db,
            )
            t_finalwks_refresh = time.perf_counter() - t_step

        t_step = time.perf_counter()
        raw = db_service.execute_query(
            "EXEC dbo.COPAP_TRANSACTION_LEDGER_V2 ?, ?, ?",
            (date_from, date_to, ""),
            database_name=ledger_db,
        )
        t_ledger_sp = time.perf_counter() - t_step

        row_count = len(raw) if raw else 0
        t_step = time.perf_counter()
        report = _build_costing_accounting_report(
            raw or [],
            date_from=date_from,
            date_to=date_to,
            ledger_db=ledger_db,
        )
        report["wks_columns"] = list(_CAC_FINAL_WKS_COLUMNS)
        t_build_report = time.perf_counter() - t_step

        t_step = time.perf_counter()
        members_raw = db_service.execute_query(
            _CAC_MEMBER_SQL,
            (date_from, date_to),
            database_name=ledger_db,
        )
        member_map = defaultdict(list)
        for mr in members_raw or []:
            md = _cac_member_row_dict(mr)
            if not md:
                continue
            fk = _norm_buysell_key(mr[0])
            if fk:
                member_map[fk].append(md)
        t_members = time.perf_counter() - t_step

        t_step = time.perf_counter()
        detail_raw = None
        try:
            detail_raw = db_service.execute_query(
                "EXEC dbo.COPAP_CAC_WorksheetDetail_Get ?, ?",
                (date_from, date_to),
                database_name=ledger_db,
            )
        except Exception as e:
            logger.warning(
                "COPAP_CAC_WorksheetDetail_Get failed (%s); using SQL fallback SELECT.",
                e,
            )
            detail_raw = db_service.execute_query(
                _CAC_FINAL_WKS_SQL,
                (date_from, date_to),
                database_name=ledger_db,
            )
        t_detail_sp = time.perf_counter() - t_step

        # Prior method (known-good amounts):
        # - amounts from ledger-derived report["wks_rows"] (same basis as summary)
        # - metadata/final mapping from SQL detail/member tables
        t_step = time.perf_counter()
        wks_all = _cac_merge_ledger_wks_with_metadata(
            report.get("wks_rows") or [],
            detail_raw,
            members_raw,
            member_map,
            ledger_db,
            source_last_refresh=source_last_refresh,
        )
        t_merge_metadata = time.perf_counter() - t_step
        t_step = time.perf_counter()
        wks_all = _aggregate_wks_rows_by_final_buysell(wks_all)
        wks_all = _aggregate_wks_display_rows(wks_all)
        t_merge_aggregate = time.perf_counter() - t_step
        t_merge = t_merge_metadata + t_merge_aggregate
        final_wks_count = len(wks_all)
        result = (None, row_count, report, wks_all, final_wks_count)

        with _CAC_CACHE_LOCK:
            _CAC_CACHE[cache_key] = {
                "result": result,
                "cache_count": cache_count,
                "cache_last_refresh": cache_last_refresh,
                "source_last_refresh": source_last_refresh,
                "cached_at": time.monotonic(),
            }
            _CAC_CACHE.move_to_end(cache_key)
            while len(_CAC_CACHE) > _CAC_CACHE_MAX_ENTRIES:
                _CAC_CACHE.popitem(last=False)

        logger.warning(
            "[CAC PERF] memo MISS %s..%s db=%s total=%.3fs "
            "(cache_probe=%.3fs source_probe=%.3fs consolidation=%.3fs "
            "finalwks_refresh=%.3fs ledger_sp=%.3fs build_report=%.3fs "
            "members=%.3fs detail_sp=%.3fs merge=%.3fs "
            "[merge_metadata=%.3fs merge_aggregate=%.3fs] ledger_rows=%d "
            "wks_rows=%d refresh_cache=%s ran_consolidation=%s "
            "consolidation_skipped=%s consolidation_age_sec=%s "
            "consolidation_ttl_sec=%d)",
            date_from, date_to, ledger_db,
            time.perf_counter() - t_total,
            t_cache_probe, t_source_probe, t_consolidation,
            t_finalwks_refresh, t_ledger_sp, t_build_report,
            t_members, t_detail_sp, t_merge,
            t_merge_metadata, t_merge_aggregate,
            row_count, final_wks_count, should_refresh_cache,
            should_run_consolidation, consolidation_skipped,
            ("%.1f" % consolidation_age_sec) if consolidation_age_sec is not None else "None",
            consolidation_ttl_sec,
        )
        return result
    except Exception as e:
        logger.exception("costing_accounting_comparison data load failed")
        return str(e), 0, None, [], 0


bp = Blueprint('main', __name__)


@bp.route('/')
def index():
    """Costing Gap: ledger comparison summary by TradeType with worksheet detail."""
    t_req_start = time.perf_counter()
    cfg = Config()
    today = date.today()
    default_from = today.replace(day=1).isoformat()
    default_to = today.isoformat()
    date_from = request.args.get("date_from", default_from).strip()
    date_to = request.args.get("date_to", default_to).strip()
    page, page_size = _cac_pagination_params()

    # Optional: heavy dbo.sp_RefreshProfitabilityData_Cietrade (full-table MERGE + Final Vendor passes).
    if request.args.get("refresh_pim", "").lower() in ("1", "true", "yes", "on"):
        try:
            db_service.execute_query(
                "EXEC dbo.sp_RefreshProfitabilityData_Cietrade @RefreshType = N'Manual', @TriggeredBy = N'costing-gap'",
                (),
                database_name=cfg.LEDGER_DATABASE,
            )
        except Exception:
            logger.exception("Manual sp_RefreshProfitabilityData_Cietrade failed")
            pairs = [
                (k, v)
                for k, v in request.args.items(multi=True)
                if k not in ("refresh_pim", "pim_refresh_failed")
            ]
            pairs.append(("pim_refresh_failed", "1"))
            tail = url_encode(pairs)
            return redirect(request.path + ("?" + tail if tail else "?pim_refresh_failed=1"))
        # PIM refresh updates upstream cietrade.BuySell / Profitability_Invoice_Master_Cietrade
        # but does NOT update the BuySell_FinalWKS / Related / IC_Link consolidation tables
        # nor the period-scoped Costing_FinalWKS_Profitability_IC_Adjust_Cietrade cache.
        # The user pressed PIM refresh expecting to see the new numbers, so force a full
        # consolidation + period refresh on the next render (refresh_cache=1). This is the
        # documented escape hatch in _fetch_cac_comparison_data for force_refresh.
        pairs = [
            (k, v)
            for k, v in request.args.items(multi=True)
            if k not in ("refresh_pim", "refresh_cache")
        ]
        pairs.append(("refresh_cache", "1"))
        tail = url_encode(pairs)
        return redirect(request.path + ("?" + tail if tail else "?refresh_cache=1"))

    report = None
    error_message = None
    row_count = 0
    final_wks_count = 0
    trade_type_options = []
    cac_export_payload = None
    cac_client_detail_json = None

    force_refresh_cache = request.args.get("refresh_cache", "").lower() in ("1", "true", "yes", "on")
    t_fetch_start = time.perf_counter()
    err, row_count, report, wks_all, final_wks_count = _fetch_cac_comparison_data(
        cfg, date_from, date_to, force_refresh=force_refresh_cache
    )
    t_fetch = time.perf_counter() - t_fetch_start

    t_build_start = time.perf_counter()
    if err:
        error_message = err
        report = None
    elif report is not None:
        trade_type_options = _cac_trade_type_options(wks_all)
        cac_export_payload = _build_cac_excel_export_payload(
            report, wks_all or [], date_from, date_to
        )
        client_rows = [_cac_row_to_client_dict(w) for w in (wks_all or [])]
        cac_initial_locked = {
            "trade_types": [x.strip() for x in request.args.getlist("flt_trade") if x and str(x).strip()],
            "customers": [x.strip() for x in request.args.getlist("flt_customer") if x and str(x).strip()],
            "vendors": [x.strip() for x in request.args.getlist("flt_vendor") if x and str(x).strip()],
            "ids": [x.strip() for x in request.args.getlist("flt_id") if x and str(x).strip()],
        }
        flt_logic_raw = (request.args.get("flt_logic") or "AND").strip().upper()
        cac_flt_logic = flt_logic_raw if flt_logic_raw in ("AND", "OR") else "AND"
        cac_client_detail_json = {
            "rows": client_rows,
            "wks_columns": list(_CAC_FINAL_WKS_COLUMNS),
            "trade_type_options": trade_type_options,
            "page": page,
            "page_size": page_size,
            "initial_locked": cac_initial_locked,
            "flt_logic": cac_flt_logic,
        }
    t_build = time.perf_counter() - t_build_start

    flt_trade = request.args.get("flt_trade", "")
    flt_customer = request.args.get("flt_customer", "")
    flt_vendor = request.args.get("flt_vendor", "")
    flt_id = request.args.get("flt_id", "")
    pim_refresh_failed = request.args.get("pim_refresh_failed", "").lower() in ("1", "true", "yes")

    t_render_start = time.perf_counter()
    rendered = render_template(
        "costing_gap.html",
        date_from=date_from,
        date_to=date_to,
        report=report,
        error_message=error_message,
        row_count=row_count,
        final_wks_count=final_wks_count,
        page_size_current=page_size,
        trade_type_options=trade_type_options,
        flt_trade=flt_trade,
        flt_customer=flt_customer,
        flt_vendor=flt_vendor,
        flt_id=flt_id,
        cac_export_payload=cac_export_payload,
        cac_client_detail_json=cac_client_detail_json,
        pim_refresh_failed=pim_refresh_failed,
    )
    t_render = time.perf_counter() - t_render_start
    logger.warning(
        "[CAC PERF] route %s..%s page=%s page_size=%s total=%.3fs (fetch=%.3fs build=%.3fs render=%.3fs) "
        "rows=%d wks=%d payload_chars=%d",
        date_from, date_to, page, page_size,
        time.perf_counter() - t_req_start,
        t_fetch, t_build, t_render,
        row_count, final_wks_count, len(rendered) if rendered else 0,
    )
    return rendered


@bp.route("/api/cac/cluster-journals", methods=["GET"])
def api_cac_cluster_journals():
    """
    JSON: transaction ledger lines + intercompany journal lines for a comma-separated
    list of BuySell / worksheet numbers (cluster expand on costing comparison).
    """
    cfg = Config()
    today = date.today()
    default_from = today.replace(day=1).isoformat()
    default_to = today.isoformat()
    date_from = (request.args.get("date_from") or default_from).strip()
    date_to = (request.args.get("date_to") or default_to).strip()
    wks_csv = (request.args.get("wks") or "").strip()
    wks_list = _cac_parse_wks_csv(wks_csv)
    if not wks_list:
        return jsonify({"error": "wks query param required (comma-separated BuySell numbers)"}), 400
    if len(wks_list) > 80:
        return jsonify({"error": "Too many worksheets in one request"}), 400
    try:
        ledger, ic = _fetch_cluster_ledger_and_ic(
            cfg.LEDGER_DATABASE, date_from, date_to, wks_list
        )
    except Exception as e:
        logger.exception("api_cac_cluster_journals failed")
        return jsonify({"error": str(e)}), 500
    return jsonify({"ledger": ledger, "ic_journal": ic})


@bp.route("/costing-accounting-comparison", methods=["GET"])
def costing_accounting_comparison_redirect():
    """Legacy URL from Accountability Tool — redirect to Costing Gap home."""
    pairs = list(request.args.items(multi=True))
    tail = url_encode(pairs)
    return redirect("/" + ("?" + tail if tail else ""))
