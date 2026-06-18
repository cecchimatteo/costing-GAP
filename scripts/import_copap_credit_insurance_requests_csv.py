"""
Import COPAP credit insurance request rows from CSV into Risk_Management_Copap.dbo.Requests.

Uses the same connection settings as the Flask app (app.config.Config).

Examples:
  python scripts/import_copap_credit_insurance_requests_csv.py --dry-run
  python scripts/import_copap_credit_insurance_requests_csv.py --replace
  python scripts/import_copap_credit_insurance_requests_csv.py --csv "S:\\path\\file.csv"

Without --replace, rows are upserted by (RequestID, InsuranceCompany) in one MERGE (fast).
With --replace, dbo.Requests is cleared first, then bulk INSERT from the file (fastest full reload).
"""
from __future__ import annotations

import argparse
import csv
import os
import sys
from datetime import date, datetime
from decimal import Decimal, InvalidOperation
from typing import Any, Optional

# Project root (parent of scripts/)
ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from app.config import Config  # noqa: E402


def _resolve_odbc_driver() -> str:
    import pyodbc

    for drv in (
        "ODBC Driver 18 for SQL Server",
        "ODBC Driver 17 for SQL Server",
        "ODBC Driver 13 for SQL Server",
        "SQL Server",
    ):
        if drv in pyodbc.drivers():
            return drv
    raise RuntimeError(f"No SQL Server ODBC driver found. Available: {sorted(pyodbc.drivers())}")


def _connect(cfg: Config, database: str):
    import pyodbc

    driver = _resolve_odbc_driver()
    conn_str = (
        f"DRIVER={{{driver}}};"
        f"SERVER={cfg.DB_SERVER};"
        f"DATABASE={database};"
        f"UID={cfg.DB_USERNAME};"
        f"PWD={cfg.DB_PASSWORD};"
        "Trusted_Connection=no;"
    )
    if "ODBC Driver 18" in driver:
        conn_str += "Encrypt=yes;TrustServerCertificate=yes;"
    return pyodbc.connect(conn_str, timeout=60)


def _blank(v: Any) -> bool:
    if v is None:
        return True
    if isinstance(v, str) and not v.strip():
        return True
    return False


def _parse_date(s: Any) -> Optional[date]:
    if _blank(s):
        return None
    t = str(s).strip()
    # ISO
    for fmt in ("%Y-%m-%d", "%Y/%m/%d"):
        try:
            return datetime.strptime(t[:10], fmt).date()
        except ValueError:
            pass
    # Excel / regional exports (e.g. 2/10/2022)
    for fmt in ("%m/%d/%Y", "%d/%m/%Y", "%m/%d/%y", "%d/%m/%y"):
        try:
            return datetime.strptime(t.split()[0], fmt).date()
        except ValueError:
            pass
    return None


def _parse_datetime(s: Any) -> Optional[datetime]:
    if _blank(s):
        return None
    t = str(s).strip().replace("Z", "")
    if len(t) <= 10:
        d = _parse_date(t)
        return datetime(d.year, d.month, d.day) if d else None
    if " " in t and "T" not in t:
        t = t.replace(" ", "T", 1)
    try:
        return datetime.fromisoformat(t[:26])
    except ValueError:
        d = _parse_date(t[:10])
        return datetime(d.year, d.month, d.day) if d else None


def _parse_decimal(s: Any) -> Optional[Decimal]:
    if _blank(s):
        return None
    try:
        return Decimal(str(s).strip().replace(",", ""))
    except (InvalidOperation, ValueError):
        return None


def _parse_int(s: Any) -> Optional[int]:
    if _blank(s):
        return None
    try:
        return int(float(str(s).strip()))
    except ValueError:
        return None


def _parse_bit(s: Any) -> bool:
    if _blank(s):
        return False
    t = str(s).strip().lower()
    if t in ("1", "true", "yes", "y"):
        return True
    return False


def _normalize_row(raw: dict) -> dict:
    """Map CSV dict keys (including 'Copap Entity') to DB parameter names."""
    def g(*keys: str) -> Any:
        for k in keys:
            if k in raw:
                return raw[k]
        return ""

    copap = g("Copap Entity", "Copap_Entity", "CopapEntity")
    return {
        "RequestID": str(g("RequestID")).strip(),
        "CompanyName": str(g("CompanyName")).strip(),
        "DateRequested": _parse_date(g("DateRequested")),
        "RequestedAmount": _parse_decimal(g("RequestedAmount")) or Decimal("0"),
        "ApprovedAmount": _parse_decimal(g("ApprovedAmount")),
        "Finalized": str(g("Finalized")).strip() or "NO",
        "ClosedStatus": None if _blank(g("ClosedStatus")) else str(g("ClosedStatus")).strip(),
        "DateAnswered": _parse_datetime(g("DateAnswered")),
        "FinalAmount": _parse_decimal(g("FinalAmount")),
        "TotalCoverage": _parse_decimal(g("TotalCoverage")),
        "CustID": _parse_int(g("CustID")),
        "File_Path": None if _blank(g("File_Path")) else str(g("File_Path")).strip(),
        "Comment": None if _blank(g("Comment")) else str(g("Comment")).strip(),
        "InsuranceCompany": str(g("InsuranceCompany")).strip(),
        "RequestStatus": None if _blank(g("RequestStatus")) else str(g("RequestStatus")).strip(),
        "FinalStatus": None if _blank(g("FinalStatus")) else str(g("FinalStatus")).strip(),
        "SelfCancellation": _parse_int(g("SelfCancellation")),
        "Cancelled": _parse_bit(g("Cancelled")),
        "CancellationDate": _parse_date(g("CancellationDate")),
        "CancellationReason": None if _blank(g("CancellationReason")) else str(g("CancellationReason")).strip(),
        "Policy_type": None if _blank(g("Policy_type")) else str(g("Policy_type")).strip(),
        "Copap_Entity": None if _blank(copap) else str(copap).strip(),
        "Requester": None if _blank(g("Requester")) else str(g("Requester")).strip(),
    }


def read_csv_rows(path: str, limit: Optional[int]) -> list[dict]:
    rows: list[dict] = []
    with open(path, newline="", encoding="utf-8-sig") as f:
        reader = csv.DictReader(f)
        for raw in reader:
            rows.append(_normalize_row(raw))
            if limit is not None and len(rows) >= limit:
                break
    return rows


def main() -> int:
    default_csv = os.path.join(
        "S:",
        "Documentation",
        "MCE",
        "Copap Trading",
        "Credit Insurance",
        "Final COPAP credit limit request batch (2026-04-22).csv",
    )
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--csv", default=default_csv, help="Path to CSV export")
    p.add_argument(
        "--database",
        default=None,
        help="Target database (default: Config.INSURANCE_REQUESTS_DATABASE)",
    )
    p.add_argument("--dry-run", action="store_true", help="Parse CSV only; do not write to SQL")
    p.add_argument(
        "--replace",
        action="store_true",
        help="DELETE all rows from dbo.Requests before import (full reload)",
    )
    p.add_argument("--limit", type=int, default=None, help="Import at most N rows (testing)")
    args = p.parse_args()

    if not os.path.isfile(args.csv):
        print(f"File not found: {args.csv}", file=sys.stderr)
        return 2

    cfg = Config()
    database = args.database or cfg.INSURANCE_REQUESTS_DATABASE
    rows = read_csv_rows(args.csv, args.limit)
    print(f"Parsed {len(rows)} data row(s) from {args.csv}")
    if args.dry_run:
        print("Dry run: no database changes.")
        if rows:
            print("Sample:", {k: rows[0][k] for k in list(rows[0].keys())[:8]})
        return 0

    import pyodbc

    create_staging = """
        CREATE TABLE #st (
            RequestID            NVARCHAR(40)   NOT NULL,
            CompanyName          NVARCHAR(500)  NOT NULL,
            DateRequested          DATE           NOT NULL,
            RequestedAmount        DECIMAL(19, 4) NOT NULL,
            ApprovedAmount         DECIMAL(19, 4) NULL,
            Finalized              NVARCHAR(10)   NOT NULL,
            ClosedStatus           NVARCHAR(80)   NULL,
            DateAnswered           DATETIME2(0)   NULL,
            FinalAmount            DECIMAL(19, 4) NULL,
            TotalCoverage          DECIMAL(19, 4) NULL,
            CustID                 INT            NULL,
            File_Path              NVARCHAR(MAX)  NULL,
            Comment                NVARCHAR(MAX)  NULL,
            InsuranceCompany       NVARCHAR(120)  NOT NULL,
            RequestStatus          NVARCHAR(120)  NULL,
            FinalStatus            NVARCHAR(120)  NULL,
            SelfCancellation       INT            NULL,
            Cancelled              BIT            NOT NULL,
            CancellationDate       DATE           NULL,
            CancellationReason     NVARCHAR(500)  NULL,
            Policy_type            NVARCHAR(120)  NULL,
            Copap_Entity           NVARCHAR(300)  NULL,
            Requester              NVARCHAR(200)  NULL
        );
    """

    insert_staging = """
        INSERT INTO #st (
            RequestID, CompanyName, DateRequested, RequestedAmount, ApprovedAmount,
            Finalized, ClosedStatus, DateAnswered, FinalAmount, TotalCoverage, CustID,
            File_Path, Comment, InsuranceCompany, RequestStatus, FinalStatus,
            SelfCancellation, Cancelled, CancellationDate, CancellationReason,
            Policy_type, Copap_Entity, Requester
        ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
    """

    merge_bulk = """
        MERGE dbo.Requests AS T
        USING #st AS S
        ON T.RequestID = S.RequestID AND T.InsuranceCompany = S.InsuranceCompany
        WHEN MATCHED THEN UPDATE SET
            CompanyName = S.CompanyName,
            DateRequested = S.DateRequested,
            RequestedAmount = S.RequestedAmount,
            ApprovedAmount = S.ApprovedAmount,
            Finalized = S.Finalized,
            ClosedStatus = S.ClosedStatus,
            DateAnswered = S.DateAnswered,
            FinalAmount = S.FinalAmount,
            TotalCoverage = S.TotalCoverage,
            CustID = S.CustID,
            File_Path = S.File_Path,
            Comment = S.Comment,
            RequestStatus = S.RequestStatus,
            FinalStatus = S.FinalStatus,
            SelfCancellation = S.SelfCancellation,
            Cancelled = S.Cancelled,
            CancellationDate = S.CancellationDate,
            CancellationReason = S.CancellationReason,
            Policy_type = S.Policy_type,
            Copap_Entity = S.Copap_Entity,
            Requester = S.Requester
        WHEN NOT MATCHED BY TARGET THEN INSERT (
            RequestID, CompanyName, DateRequested, RequestedAmount, ApprovedAmount,
            Finalized, ClosedStatus, DateAnswered, FinalAmount, TotalCoverage, CustID,
            File_Path, Comment, InsuranceCompany, RequestStatus, FinalStatus,
            SelfCancellation, Cancelled, CancellationDate, CancellationReason,
            Policy_type, Copap_Entity, Requester
        ) VALUES (
            S.RequestID, S.CompanyName, S.DateRequested, S.RequestedAmount, S.ApprovedAmount,
            S.Finalized, S.ClosedStatus, S.DateAnswered, S.FinalAmount, S.TotalCoverage, S.CustID,
            S.File_Path, S.Comment, S.InsuranceCompany, S.RequestStatus, S.FinalStatus,
            S.SelfCancellation, S.Cancelled, S.CancellationDate, S.CancellationReason,
            S.Policy_type, S.Copap_Entity, S.Requester
        );
    """

    insert_requests_from_staging = """
        INSERT INTO dbo.Requests (
            RequestID, CompanyName, DateRequested, RequestedAmount, ApprovedAmount,
            Finalized, ClosedStatus, DateAnswered, FinalAmount, TotalCoverage, CustID,
            File_Path, Comment, InsuranceCompany, RequestStatus, FinalStatus,
            SelfCancellation, Cancelled, CancellationDate, CancellationReason,
            Policy_type, Copap_Entity, Requester
        )
        SELECT
            RequestID, CompanyName, DateRequested, RequestedAmount, ApprovedAmount,
            Finalized, ClosedStatus, DateAnswered, FinalAmount, TotalCoverage, CustID,
            File_Path, Comment, InsuranceCompany, RequestStatus, FinalStatus,
            SelfCancellation, Cancelled, CancellationDate, CancellationReason,
            Policy_type, Copap_Entity, Requester
        FROM #st;
    """

    conn = _connect(cfg, database)
    conn.autocommit = False
    try:
        cur = conn.cursor()
        params_list = []
        for r in rows:
            if not r["RequestID"] or not r["CompanyName"] or not r["InsuranceCompany"]:
                print(f"Skip row missing key fields: {r}", file=sys.stderr)
                continue
            if r["DateRequested"] is None:
                print(f"Skip row missing DateRequested: RequestID={r['RequestID']}", file=sys.stderr)
                continue
            params_list.append(
                [
                    r["RequestID"],
                    r["CompanyName"],
                    r["DateRequested"],
                    r["RequestedAmount"],
                    r["ApprovedAmount"],
                    r["Finalized"],
                    r["ClosedStatus"],
                    r["DateAnswered"],
                    r["FinalAmount"],
                    r["TotalCoverage"],
                    r["CustID"],
                    r["File_Path"],
                    r["Comment"],
                    r["InsuranceCompany"],
                    r["RequestStatus"],
                    r["FinalStatus"],
                    r["SelfCancellation"] if r["SelfCancellation"] is not None else 0,
                    1 if r["Cancelled"] else 0,
                    r["CancellationDate"],
                    r["CancellationReason"],
                    r["Policy_type"],
                    r["Copap_Entity"],
                    r["Requester"],
                ]
            )

        if not params_list:
            print("No rows to import.", file=sys.stderr)
            return 1

        print(f"Staging {len(params_list)} row(s)...")
        cur.execute(create_staging)
        # fast_executemany can fail (HY090) with mixed NULL / MAX columns on some drivers
        cur.fast_executemany = False
        cur.executemany(insert_staging, params_list)

        if args.replace:
            print("DELETE dbo.Requests (full replace)...")
            cur.execute("DELETE FROM dbo.Requests")
            print("INSERT from staging...")
            cur.execute(insert_requests_from_staging)
        else:
            print("MERGE staging -> dbo.Requests...")
            cur.execute(merge_bulk)

        conn.commit()
        print(f"Loaded {len(params_list)} row(s) into [{database}].dbo.Requests")
        return 0
    except pyodbc.Error as e:
        conn.rollback()
        print(f"Database error: {e}", file=sys.stderr)
        return 1
    finally:
        conn.close()


if __name__ == "__main__":
    raise SystemExit(main())
