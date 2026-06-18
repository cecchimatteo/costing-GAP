"""
Limit monitoring per customer × COPAP credit program (COID 00–05).

Primary path: dbo.sp_LimitMonitoring_ByCopapEntity (sql/sp_LimitMonitoring_ByCopapEntity.sql).

Optional fast reads: dbo.CL_LimitMonitoring_Snapshot filled by dbo.sp_LimitMonitoring_RefreshSnapshot
(sql/CL_LimitMonitoring_Snapshot.sql, sql/sp_LimitMonitoring_RefreshSnapshot.sql). Controlled by
LIMIT_MONITORING_READ_SOURCE (auto | snapshot | live).
"""
from __future__ import annotations

import logging
import os
import re
from decimal import Decimal
from typing import Any, List, Optional, Tuple

logger = logging.getLogger(__name__)

_SQL_DB_NAME = re.compile(r"^[A-Za-z][A-Za-z0-9_]{0,127}$")

# COID → Copap-facing entity · carriers (aligns with PolicyEntityMap catalog; no TCU COID).
_COID_PROGRAM_SCOPE: dict[str, tuple[str, str]] = {
    "00": ("Copap Inc.", "EDC"),
    "01": ("Copap Trading Inc.", "AIG & Allianz"),
    "02": ("Copap Europe S.A.S.", "Coface — Europe"),
    "03": ("Sigma Trade Finance Inc.", "Atradius"),
    "04": ("Copap International Inc.", "Coface — International"),
}


def program_scope_display(program_coid: str | None) -> str:
    """UI copy: Copap entity · insurers/lines (no leading COID)."""
    pc = (program_coid or "").strip()
    if len(pc) != 2 or not pc.isdigit():
        return ""
    key = pc.zfill(2)
    pair = _COID_PROGRAM_SCOPE.get(key)
    if not pair:
        return ""
    ent, insurers = pair
    return f"{ent} · {insurers}"


def _validated_db_catalog(name: str, label: str) -> str:
    s = (name or "").strip()
    if not s or not _SQL_DB_NAME.match(s):
        raise ValueError(f"Invalid {label} database name ({name!r}); use letters, digits, underscore only.")
    return s


def _sql_nv_literal(value: Optional[str]) -> str:
    """Quoted N'...' for embedding in T-SQL batches (escapes '')."""
    if value is None:
        return "NULL"
    escaped = value.replace("'", "''")
    return f"N'{escaped}'"


def build_limit_monitoring_exec_sql(
    *,
    master_db: str,
    copap_db: str,
    cietrade_db: str,
    include_tcu_extract: bool,
    customer_name_like: Optional[str],
    program_coid: Optional[str],
    only_mismatch: bool,
    difference_sign: Optional[str],
    insurer_filter: Optional[str],
    exclude_pending: bool,
    offset_rows: int,
    fetch_rows: int,
) -> str:
    """
    ODBC/pyodbc can mis-bind EXEC ? parameters across drivers; embed validated identifiers
    and safely quoted literals directly.
    """
    m = _validated_db_catalog(master_db, "master")
    p = _validated_db_catalog(copap_db, "COPAP")
    c = _validated_db_catalog(cietrade_db, "Cietrade")

    inc = "1" if include_tcu_extract else "0"

    cust = _sql_nv_literal(customer_name_like) if customer_name_like else "NULL"

    if program_coid is None:
        pco = "NULL"
    else:
        if len(program_coid) != 2 or not program_coid.isdigit():
            raise ValueError(f"Invalid program COID ({program_coid!r}).")
        if program_coid not in frozenset(f"{i:02d}" for i in range(5)):
            raise ValueError(f"Program COID must be 00–04 ({program_coid!r}).")
        pco = _sql_nv_literal(program_coid)

    om = "1" if only_mismatch else "0"

    if difference_sign is None:
        dfs = "NULL"
    elif difference_sign == "positive":
        dfs = _sql_nv_literal("positive")
    elif difference_sign == "negative":
        dfs = _sql_nv_literal("negative")
    else:
        raise ValueError(f"Invalid difference filter ({difference_sign!r}).")

    if insurer_filter is None:
        ins = "NULL"
    else:
        vf = insurer_filter.strip()
        if vf not in {"EDC", "AIG", "Allianz", "Coface", "Atradius"}:
            raise ValueError(f"Invalid insurer filter ({insurer_filter!r}).")
        ins = _sql_nv_literal(vf)

    ex_p = "1" if exclude_pending else "0"
    o = max(0, int(offset_rows))
    f = max(1, int(fetch_rows))

    return (
        "EXEC dbo.sp_LimitMonitoring_ByCopapEntity "
        f"@MasterDb={_sql_nv_literal(m)}, @CopapDb={_sql_nv_literal(p)}, @CietradeDb={_sql_nv_literal(c)}, "
        f"@IncludeTcuExtract={inc}, @CustomerNameLike={cust}, @ProgramCoidFilter={pco}, "
        f"@OnlyMismatch={om}, @DifferenceSign={dfs}, @InsurerFilter={ins}, @ExcludePending={ex_p}, "
        f"@OffsetRows={o}, @FetchRows={f}, @SnapshotPersist=0"
    )


def build_limit_monitoring_refresh_exec_sql(
    *,
    master_db: str,
    copap_db: str,
    cietrade_db: str,
    include_tcu_extract: bool,
    requested_by: str | None,
) -> str:
    """EXEC dbo.sp_LimitMonitoring_RefreshSnapshot with embedded validated names."""
    m = _validated_db_catalog(master_db, "master")
    p = _validated_db_catalog(copap_db, "COPAP")
    c = _validated_db_catalog(cietrade_db, "Cietrade")
    inc = "1" if include_tcu_extract else "0"
    rb = _sql_nv_literal((requested_by or "").strip() or None) if (requested_by or "").strip() else "NULL"
    return (
        "EXEC dbo.sp_LimitMonitoring_RefreshSnapshot "
        f"@MasterDb={_sql_nv_literal(m)}, @CopapDb={_sql_nv_literal(p)}, @CietradeDb={_sql_nv_literal(c)}, "
        f"@IncludeTcuExtract={inc}, @RequestedBy={rb}"
    )


def limit_monitoring_read_source() -> str:
    """auto: use snapshot when it has rows; snapshot: snapshot only; live: always stored proc."""
    v = (os.environ.get("LIMIT_MONITORING_READ_SOURCE") or "auto").strip().lower()
    if v in ("auto", "snapshot", "live"):
        return v
    return "auto"


def snapshot_table_row_count(db_service: Any, copap_db: str) -> int:
    q = "SELECT CAST(COUNT_BIG(*) AS INT) AS c FROM dbo.CL_LimitMonitoring_Snapshot"
    rows = db_service.execute_query(q, database_name=copap_db) or []
    if not rows or rows[0][0] is None:
        return 0
    return int(rows[0][0])


def snapshot_last_success_meta(db_service: Any, copap_db: str) -> dict[str, Any]:
    q = """
        SELECT TOP (1)
            HistoryId,
            StartedAtUtc,
            CompletedAtUtc,
            SnapshotRowCount,
            DurationMs,
            RequestedBy,
            IncludeTcuExtract
        FROM dbo.CL_LimitMonitoring_Snapshot_History
        WHERE Success = 1
        ORDER BY CompletedAtUtc DESC, HistoryId DESC
    """
    try:
        rows = db_service.execute_query(q, database_name=copap_db) or []
    except Exception:
        return {}
    if not rows:
        return {}
    r = rows[0]
    return {
        "history_id": int(r[0]) if r[0] is not None else None,
        "started_at_utc": r[1].isoformat() if r[1] is not None else None,
        "completed_at_utc": r[2].isoformat() if r[2] is not None else None,
        "row_count": int(r[3]) if r[3] is not None else None,
        "duration_ms": int(r[4]) if r[4] is not None else None,
        "requested_by": "" if r[5] is None else str(r[5]),
        "include_tcu_extract": bool(r[6]) if len(r) > 6 and r[6] is not None else False,
    }


def snapshot_history_page(
    db_service: Any,
    copap_db: str,
    *,
    page: int = 1,
    per_page: int = 20,
) -> tuple[int, list[dict[str, Any]]]:
    page = max(1, int(page))
    per_page = max(1, min(100, int(per_page)))
    offset = (page - 1) * per_page
    try:
        cnt_rows = db_service.execute_query(
            "SELECT CAST(COUNT_BIG(*) AS INT) FROM dbo.CL_LimitMonitoring_Snapshot_History",
            database_name=copap_db,
        )
        total = int(cnt_rows[0][0]) if cnt_rows and cnt_rows[0][0] is not None else 0
        data_rows = db_service.execute_query(
            """
            SELECT HistoryId, StartedAtUtc, CompletedAtUtc, Success, SnapshotRowCount, DurationMs,
                   ErrorMessage, RequestedBy, IncludeTcuExtract
            FROM dbo.CL_LimitMonitoring_Snapshot_History
            ORDER BY HistoryId DESC
            OFFSET ? ROWS FETCH NEXT ? ROWS ONLY
            """,
            [offset, per_page],
            database_name=copap_db,
        )
    except Exception:
        logger.exception("snapshot history query failed")
        return 0, []
    out: list[dict[str, Any]] = []
    for r in data_rows or []:
        out.append(
            {
                "history_id": int(r[0]) if r[0] is not None else None,
                "started_at_utc": r[1].isoformat() if r[1] is not None else None,
                "completed_at_utc": r[2].isoformat() if r[2] is not None else None,
                "success": bool(r[3]) if r[3] is not None else False,
                "row_count": int(r[4]) if r[4] is not None else None,
                "duration_ms": int(r[5]) if r[5] is not None else None,
                "error_message": "" if r[6] is None else str(r[6]),
                "requested_by": "" if r[7] is None else str(r[7]),
                "include_tcu_extract": bool(r[8]) if len(r) > 8 and r[8] is not None else False,
            }
        )
    return total, out


def run_limit_monitoring_snapshot_refresh(
    db_service: Any,
    *,
    master_db: str,
    copap_db: str,
    cietrade_db: str,
    include_tcu_extract: bool,
    requested_by: str | None = None,
) -> tuple[int, int]:
    """
    Runs dbo.sp_LimitMonitoring_RefreshSnapshot. Returns (history_id, row_count).
    """
    sql = build_limit_monitoring_refresh_exec_sql(
        master_db=master_db,
        copap_db=copap_db,
        cietrade_db=cietrade_db,
        include_tcu_extract=include_tcu_extract,
        requested_by=requested_by,
    )
    rows = db_service.execute_query(sql, database_name=copap_db) or []
    if not rows:
        return 0, 0
    hid = int(rows[0][0]) if rows[0][0] is not None else 0
    rc = int(rows[0][1]) if len(rows[0]) > 1 and rows[0][1] is not None else 0
    return hid, rc


def _format_limit_monitoring_row(r: tuple[Any, ...]) -> dict[str, Any]:
    if len(r) < 10:
        return {}
    cid = r[0]
    try:
        cust_id_s = str(int(cid)) if cid is not None else ""
    except (TypeError, ValueError):
        cust_id_s = "" if cid is None else str(cid).strip()
    pc_raw = "" if r[2] is None else str(r[2]).strip()
    pcode = pc_raw.zfill(2) if pc_raw.isdigit() and len(pc_raw) <= 2 else pc_raw
    return {
        "customer_id": cust_id_s,
        "customer_name": "" if r[1] is None else str(r[1]),
        "program_coid": pcode,
        "program_label": "" if r[3] is None else str(r[3]),
        "program_scope_display": program_scope_display(pcode),
        "cietrade_limit": _money(r[4]),
        "insurance_extract_sum": _money(r[5]),
        "total_difference": _money(r[6]),
        "has_pending_request": bool(r[7]),
        "has_cietrade_limit": bool(r[8]),
        "has_insurance_extract": bool(r[9]),
    }


def fetch_limit_monitoring_rows_from_snapshot(
    db_service: Any,
    *,
    copap_db: str,
    page: int = 1,
    per_page: int = 50,
    customer_fragment: str | None = None,
    program_coid: str | None = None,
    difference_sign: str | None = None,
    only_mismatch: bool = True,
    insurer_filter: str | None = None,
    exclude_pending: bool = False,
) -> tuple[int, List[dict[str, Any]]]:
    page = max(1, int(page))
    per_page = max(1, min(5000, int(per_page)))
    offset = (page - 1) * per_page

    coid = None
    if program_coid and program_coid.strip():
        cc = "".join(ch for ch in program_coid.strip() if ch.isdigit())[:2].zfill(2)
        if len(cc) == 2 and cc in frozenset(f"{i:02d}" for i in range(5)):
            coid = cc

    diff = None
    if difference_sign and difference_sign.strip().lower() in ("positive", "negative"):
        diff = difference_sign.strip().lower()
    insurer = None
    if insurer_filter and insurer_filter.strip() in {"EDC", "AIG", "Allianz", "Coface", "Atradius"}:
        insurer = insurer_filter.strip()

    where_parts: list[str] = ["1=1"]
    params: list[Any] = []

    if customer_fragment and customer_fragment.strip():
        where_parts.append("CustomerName LIKE ?")
        params.append(f"%{customer_fragment.strip()}%")

    if coid is not None:
        where_parts.append("LTRIM(RTRIM(CAST(COID AS NVARCHAR(2)))) = ?")
        params.append(coid)

    if only_mismatch:
        where_parts.append(
            "(ISNULL(TotalDifference, 0) > 0.0001 OR ISNULL(TotalDifference, 0) < -0.0001)"
        )

    if diff == "positive":
        where_parts.append("ISNULL(TotalDifference, 0) > 0.0001")
    elif diff == "negative":
        where_parts.append("ISNULL(TotalDifference, 0) < -0.0001")

    if exclude_pending:
        where_parts.append("ISNULL(Has_Pending_Request, 0) = 0")

    if insurer is not None:
        insu = insurer.upper()
        if insu == "EDC":
            where_parts.append("COID = N'00'")
        elif insu == "AIG":
            where_parts.append("COID = N'01'")
        elif insu == "ALLIANZ":
            where_parts.append("COID = N'01'")
        elif insu == "COFACE":
            where_parts.append("COID IN (N'02', N'04')")
        elif insu == "ATRADIUS":
            where_parts.append("COID = N'03'")

    where_sql = " AND ".join(where_parts)

    order_sql = (
        "ORDER BY "
        "CASE WHEN TotalDifference < 0 THEN -TotalDifference WHEN TotalDifference IS NULL THEN 0 "
        "ELSE TotalDifference END DESC, CustomerName, COID"
    )

    base_from = f"""
        FROM dbo.CL_LimitMonitoring_Snapshot
        WHERE {where_sql}
    """

    count_q = f"SELECT CAST(COUNT_BIG(*) AS INT) AS TotalRows {base_from}"
    try:
        cnt_rows = db_service.execute_query(count_q, params or None, database_name=copap_db) or []
    except Exception:
        logger.exception("limit monitoring snapshot count failed")
        raise

    total = 0
    if cnt_rows and cnt_rows[0] and cnt_rows[0][0] is not None:
        try:
            total = int(cnt_rows[0][0])
        except (TypeError, ValueError):
            total = 0

    page_q = f"""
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
        {base_from}
        {order_sql}
        OFFSET ? ROWS FETCH NEXT ? ROWS ONLY
    """
    page_params = list(params) + [offset, per_page]
    data_rows = db_service.execute_query(page_q, page_params, database_name=copap_db) or []

    rows: List[dict[str, Any]] = []
    for r in data_rows:
        row = _format_limit_monitoring_row(r)
        if row:
            rows.append(row)

    def _fmt_money(x: float) -> str:
        return f"{x:,.2f}"

    for row in rows:
        row["cietrade_limit_display"] = _fmt_money(row["cietrade_limit"])
        row["insurance_extract_sum_display"] = _fmt_money(row["insurance_extract_sum"])
        row["total_difference_display"] = _fmt_money(row["total_difference"])

    return total, rows

def _money(v: Any) -> float:
    if v is None:
        return 0.0
    if isinstance(v, Decimal):
        return float(v)
    try:
        return float(v)
    except (TypeError, ValueError):
        return 0.0


def _fetch_limit_monitoring_rows_via_proc(
    db_service: Any,
    *,
    master_db: str,
    copap_db: str,
    cietrade_db: str,
    page: int = 1,
    per_page: int = 50,
    customer_fragment: str | None = None,
    program_coid: str | None = None,
    difference_sign: str | None = None,
    only_mismatch: bool = True,
    insurer_filter: str | None = None,
    exclude_pending: bool = False,
    include_tcu_extract: bool = False,
) -> Tuple[int, List[dict[str, Any]]]:
    page = max(1, int(page))
    per_page = max(1, min(5000, int(per_page)))
    offset = (page - 1) * per_page

    cust_like = None
    if customer_fragment and customer_fragment.strip():
        cust_like = f"%{customer_fragment.strip()}%"

    coid = None
    if program_coid and program_coid.strip():
        cc = "".join(ch for ch in program_coid.strip() if ch.isdigit())[:2].zfill(2)
        if len(cc) == 2 and cc in frozenset(f"{i:02d}" for i in range(5)):
            coid = cc

    diff = None
    if difference_sign and difference_sign.strip().lower() in ("positive", "negative"):
        diff = difference_sign.strip().lower()
    insurer = None
    if insurer_filter and insurer_filter.strip() in {"EDC", "AIG", "Allianz", "Coface", "Atradius"}:
        insurer = insurer_filter.strip()

    try:
        sql_batch = build_limit_monitoring_exec_sql(
            master_db=master_db,
            copap_db=copap_db,
            cietrade_db=cietrade_db,
            include_tcu_extract=include_tcu_extract,
            customer_name_like=cust_like,
            program_coid=coid,
            only_mismatch=only_mismatch,
            difference_sign=diff,
            insurer_filter=insurer,
            exclude_pending=exclude_pending,
            offset_rows=offset,
            fetch_rows=per_page,
        )
        count_rows, data_rows = db_service.execute_sproc_two_result_sets(
            sql_batch, params=None, database_name=copap_db
        )
    except Exception:
        logger.exception("limit monitoring stored proc failed")
        raise

    total = 0
    if count_rows and count_rows[0] and count_rows[0][0] is not None:
        try:
            total = int(count_rows[0][0])
        except (TypeError, ValueError):
            total = 0

    rows: List[dict[str, Any]] = []
    for r in data_rows or []:
        row = _format_limit_monitoring_row(r)
        if row:
            rows.append(row)

    def _fmt_money(x: float) -> str:
        return f"{x:,.2f}"

    for row in rows:
        row["cietrade_limit_display"] = _fmt_money(row["cietrade_limit"])
        row["insurance_extract_sum_display"] = _fmt_money(row["insurance_extract_sum"])
        row["total_difference_display"] = _fmt_money(row["total_difference"])

    return total, rows


def fetch_limit_monitoring_rows(
    db_service: Any,
    *,
    master_db: str,
    copap_db: str,
    cietrade_db: str,
    page: int = 1,
    per_page: int = 50,
    customer_fragment: str | None = None,
    program_coid: str | None = None,
    difference_sign: str | None = None,
    only_mismatch: bool = True,
    insurer_filter: str | None = None,
    exclude_pending: bool = False,
    include_tcu_extract: bool = False,
) -> Tuple[int, List[dict[str, Any]], str]:
    """
    Returns (total_row_count_after_filters, page_rows formatted for UI, data_source: "snapshot" | "live").

    Reads from dbo.CL_LimitMonitoring_Snapshot when LIMIT_MONITORING_READ_SOURCE allows it
    and the snapshot table exists with data; otherwise uses dbo.sp_LimitMonitoring_ByCopapEntity.
    """
    src = limit_monitoring_read_source()
    snap_ok = False
    if src == "snapshot":
        snap_ok = True
    elif src == "live":
        snap_ok = False
    else:
        try:
            snap_ok = snapshot_table_row_count(db_service, copap_db) > 0
        except Exception:
            snap_ok = False

    if snap_ok:
        try:
            total, rows = fetch_limit_monitoring_rows_from_snapshot(
                db_service,
                copap_db=copap_db,
                page=page,
                per_page=per_page,
                customer_fragment=customer_fragment,
                program_coid=program_coid,
                difference_sign=difference_sign,
                only_mismatch=only_mismatch,
                insurer_filter=insurer_filter,
                exclude_pending=exclude_pending,
            )
            return total, rows, "snapshot"
        except Exception:
            if src == "snapshot":
                logger.exception("limit monitoring snapshot read failed (snapshot-only mode)")
                raise
            logger.warning("limit monitoring snapshot read failed; using live proc", exc_info=True)

    total, rows = _fetch_limit_monitoring_rows_via_proc(
        db_service,
        master_db=master_db,
        copap_db=copap_db,
        cietrade_db=cietrade_db,
        page=page,
        per_page=per_page,
        customer_fragment=customer_fragment,
        program_coid=program_coid,
        difference_sign=difference_sign,
        only_mismatch=only_mismatch,
        insurer_filter=insurer_filter,
        exclude_pending=exclude_pending,
        include_tcu_extract=include_tcu_extract,
    )
    return total, rows, "live"


def default_include_tcu_from_env() -> bool:
    """Off by default (e.g. Copap USA without TCU). Set LIMIT_MONITORING_INCLUDE_TCU=1 to include."""
    v = os.environ.get("LIMIT_MONITORING_INCLUDE_TCU", "0").strip().lower()
    return v in ("1", "true", "yes")
