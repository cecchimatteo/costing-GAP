"""
Import dbo.Customer_identification rows from the COPAP batch CSV.

Expected layout matches:
  S:\\Documentation\\MCE\\Copap Trading\\Credit Insurance\\Customer Identification Batch Upload.csv

- Skips blank header columns in the workbook export.
- Maps Postal_Code -> PostalCode, Agent -> Batch_Agent, Final -> Batch_Final.

Uses Config.INSURANCE_REQUESTS_DATABASE (same as ledger / Risk_Management_Copap).

Examples:
  python scripts/import_copap_customer_identification_csv.py --dry-run
  python scripts/import_copap_customer_identification_csv.py
  python scripts/import_copap_customer_identification_csv.py --csv "S:\\path\\file.csv"
"""
from __future__ import annotations

import argparse
import csv
import os
import sys
from typing import Any, Optional

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from app.config import Config  # noqa: E402

# dbo.Customer_identification column order (must match staging MERGE)
SQL_COLS = [
    "CustID",
    "Company_Name",
    "Atradius_ID",
    "AIG_ID",
    "Allianz_ID",
    "Coface_ID",
    "TCU_ID",
    "EDC_ID",
    "DUNS_ID",
    "National_ID1",
    "National_ID2",
    "CapitalIQ_ID",
    "Address",
    "City",
    "PostalCode",
    "Province",
    "Country",
    "Agent_1",
    "Agent_2",
    "Agent_3",
    "Industry",
    "Founding_Year",
    "Ticker",
    "Exchange",
    "Multiple_listings",
    "Business_Description",
    "Website",
    "Batch_Agent",
    "Batch_Final",
]

SQL_COL_SET = set(SQL_COLS)

# CSV header (Excel) -> SQL column name
HEADER_MAP = {
    "Postal_Code": "PostalCode",
    "Agent": "Batch_Agent",
    "Final": "Batch_Final",
}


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


def _parse_cust_id(v: Any) -> Optional[int]:
    if _blank(v):
        return None
    try:
        return int(float(str(v).strip()))
    except ValueError:
        return None


def _build_column_pairs(header_row: list[str]) -> list[tuple[int, str]]:
    """(csv_column_index, sql_column_name) for each mapped, non-blank header."""
    pairs: list[tuple[int, str]] = []
    for i, raw in enumerate(header_row):
        h = (raw or "").strip()
        if not h:
            continue
        sql = HEADER_MAP.get(h, h)
        if sql not in SQL_COL_SET:
            print(f"Warning: skipping unknown CSV column {h!r}", file=sys.stderr)
            continue
        pairs.append((i, sql))
    return pairs


def read_customer_rows(path: str, limit: Optional[int]) -> tuple[list[tuple[int, str]], list[dict]]:
    with open(path, newline="", encoding="utf-8-sig") as f:
        reader = csv.reader(f)
        header_row = next(reader)
        pairs = _build_column_pairs(header_row)
        if not pairs:
            raise ValueError("No recognized columns in CSV header")

        rows: list[dict] = []
        for raw in reader:
            if limit is not None and len(rows) >= limit:
                break
            if not raw or all(not (c or "").strip() for c in raw):
                continue
            row_dict: dict[str, Any] = {c: None for c in SQL_COLS}
            for idx, sql in pairs:
                cell = raw[idx] if idx < len(raw) else ""
                if sql == "CustID":
                    row_dict[sql] = _parse_cust_id(cell)
                else:
                    t = (cell or "").strip()
                    row_dict[sql] = t if t else None
            rows.append(row_dict)
        return pairs, rows


def main() -> int:
    default_csv = os.path.join(
        "S:",
        "Documentation",
        "MCE",
        "Copap Trading",
        "Credit Insurance",
        "Customer Identification Batch Upload.csv",
    )
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--csv", default=default_csv, help="Path to customer identification CSV")
    p.add_argument("--database", default=None, help="Target database (default: INSURANCE_REQUESTS_DATABASE)")
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--limit", type=int, default=None)
    args = p.parse_args()

    if not os.path.isfile(args.csv):
        print(f"File not found: {args.csv}", file=sys.stderr)
        return 2

    cfg = Config()
    database = args.database or cfg.INSURANCE_REQUESTS_DATABASE

    pairs, rows = read_customer_rows(args.csv, args.limit)
    print(f"Mapped {len(pairs)} CSV column(s); parsed {len(rows)} data row(s)")

    if args.dry_run:
        if rows:
            cid = rows[0].get("CustID")
            print("Sample CustID:", cid, "Company_Name:", rows[0].get("Company_Name"))
        return 0

    import pyodbc

    cols_sql = ", ".join(SQL_COLS)
    placeholders = ", ".join(["?"] * len(SQL_COLS))

    create_staging = f"""
        CREATE TABLE #st (
            CustID                 INT            NOT NULL,
            Company_Name           NVARCHAR(500)  NULL,
            Atradius_ID            NVARCHAR(120)  NULL,
            AIG_ID                 NVARCHAR(120)  NULL,
            Allianz_ID             NVARCHAR(120)  NULL,
            Coface_ID              NVARCHAR(120)  NULL,
            TCU_ID                 NVARCHAR(120)  NULL,
            EDC_ID                 NVARCHAR(120)  NULL,
            DUNS_ID                NVARCHAR(100)  NULL,
            National_ID1           NVARCHAR(120)  NULL,
            National_ID2           NVARCHAR(120)  NULL,
            CapitalIQ_ID           NVARCHAR(120)  NULL,
            Address                NVARCHAR(500)  NULL,
            City                   NVARCHAR(200)  NULL,
            PostalCode             NVARCHAR(40)   NULL,
            Province               NVARCHAR(200)  NULL,
            Country                NVARCHAR(200)  NULL,
            Agent_1                NVARCHAR(200)  NULL,
            Agent_2                NVARCHAR(200)  NULL,
            Agent_3                NVARCHAR(200)  NULL,
            Industry               NVARCHAR(500)  NULL,
            Founding_Year          NVARCHAR(20)   NULL,
            Ticker                 NVARCHAR(32)   NULL,
            Exchange               NVARCHAR(120)  NULL,
            Multiple_listings      NVARCHAR(200)  NULL,
            Business_Description   NVARCHAR(MAX)  NULL,
            Website                NVARCHAR(500)  NULL,
            Batch_Agent            NVARCHAR(200)  NULL,
            Batch_Final            NVARCHAR(200)  NULL
        );
    """

    insert_staging = f"INSERT INTO #st ({cols_sql}) VALUES ({placeholders})"

    set_parts = [f"{c} = S.{c}" for c in SQL_COLS if c != "CustID"]
    merge_bulk = f"""
        MERGE dbo.Customer_identification AS T
        USING #st AS S
        ON T.CustID = S.CustID
        WHEN MATCHED THEN UPDATE SET
            {", ".join(set_parts)}
        WHEN NOT MATCHED BY TARGET THEN INSERT ({cols_sql})
        VALUES ({", ".join("S." + c for c in SQL_COLS)});
    """

    params_list = []
    for r in rows:
        if r.get("CustID") is None:
            print(f"Skip row without CustID: {r}", file=sys.stderr)
            continue
        params_list.append([r[c] for c in SQL_COLS])

    if not params_list:
        print("No rows to import.", file=sys.stderr)
        return 1

    conn = _connect(cfg, database)
    conn.autocommit = False
    try:
        cur = conn.cursor()
        print(f"Staging {len(params_list)} row(s)...")
        cur.execute(create_staging)
        cur.fast_executemany = False
        cur.executemany(insert_staging, params_list)
        print("MERGE staging -> dbo.Customer_identification...")
        cur.execute(merge_bulk)
        conn.commit()
        print(f"Upserted {len(params_list)} row(s) in [{database}].dbo.Customer_identification")
        return 0
    except pyodbc.Error as e:
        conn.rollback()
        print(f"Database error: {e}", file=sys.stderr)
        return 1
    finally:
        conn.close()


if __name__ == "__main__":
    raise SystemExit(main())
