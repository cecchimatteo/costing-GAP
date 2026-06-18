"""
Import Credit Limit / insurance Excel extracts keyed by
(Copap entity × insurer × extract date).

All persistence targets the COPAP ledger database (Config.INSURANCE_REQUESTS_DATABASE),
e.g. Risk_Management_Copap — not legacy AIG_Insurance_Extract / Atradius_Insurance_Extract.

Each successful import replaces all prior batches for the same (CopapEntityCode × InsurerCode),
so rolling SUMs in limit monitoring do not double-count across re-uploads or different ExtractDate
values. Detail rows cascade-delete with their batch row.

Per-insurer detail tables (see sql/CreditInsurance_Extract_Tables.sql):
  dbo.CreditInsurance_Extract_Batch (header)
  dbo.CreditInsurance_AIG_Extract
  dbo.CreditInsurance_Atradius_BNC_Extract / dbo.CreditInsurance_Atradius_CIBC_Extract
  dbo.CreditInsurance_Allianz_Extract (typed CLM columns + RowJson)
  dbo.CreditInsurance_Coface_Europe_Extract / dbo.CreditInsurance_Coface_International_Extract
    (same 57-column Coface layout: no RowJson; Decision_1–3 as NVARCHAR; Easy_No NVARCHAR(120))
  dbo.CreditInsurance_EDC_Extract (EDC .xls portfolio layout, no RowJson)
  dbo.Insurance_Import_History

Coface: COFACE_EUROPE → CreditInsurance_Coface_Europe_Extract; COFACE_INTERNATIONAL → CreditInsurance_Coface_International_Extract
  (separate tables for comparisons with Cietrade data).
"""
from __future__ import annotations

import json
import logging
import numbers
import os
import re
import unicodedata
from datetime import date, datetime
from decimal import Decimal
from typing import Any, Dict, List, Optional, Tuple

import pandas as pd

logger = logging.getLogger(__name__)

INSURER_CODES = (
    "AIG",
    "ALLIANZ",
    "ATRADIUS_BNC",
    "ATRADIUS_CIBC",
    "COFACE_EUROPE",  # Coface extract — Copap Europe
    "COFACE_INTERNATIONAL",  # Coface extract — Copap International
    "EDC",
)

# (code, display label) for UI / GET /insurance/api/extracts/insurer-codes
INSURER_OPTIONS: Tuple[Tuple[str, str], ...] = (
    ("AIG", "AIG"),
    ("ALLIANZ", "Allianz"),
    ("ATRADIUS_BNC", "Atradius BNC"),
    ("ATRADIUS_CIBC", "Atradius CIBC"),
    ("COFACE_EUROPE", "Coface — Copap Europe"),
    ("COFACE_INTERNATIONAL", "Coface — Copap International"),
    ("EDC", "EDC"),
)

INSURER_EXTRACT_TABLE: Dict[str, str] = {
    "AIG": "CreditInsurance_AIG_Extract",
    "ALLIANZ": "CreditInsurance_Allianz_Extract",
    "ATRADIUS_BNC": "CreditInsurance_Atradius_BNC_Extract",
    "ATRADIUS_CIBC": "CreditInsurance_Atradius_CIBC_Extract",
    "COFACE_EUROPE": "CreditInsurance_Coface_Europe_Extract",
    "COFACE_INTERNATIONAL": "CreditInsurance_Coface_International_Extract",
    "EDC": "CreditInsurance_EDC_Extract",
}

HEADER_ROW_BY_INSURER: Dict[str, int] = {
    "AIG": 3,
    "ALLIANZ": 0,
    "ATRADIUS_BNC": 0,
    "ATRADIUS_CIBC": 0,
    "COFACE_EUROPE": 0,
    "COFACE_INTERNATIONAL": 0,
    "EDC": 3,
}

# Atradius export: same column order for EN (legacy) and ES (e.g. BNC) layouts — see _atradius_header_keys().
# Tuple = (tuple of equivalent Excel header strings, SQL column name).


def _atradius_header_norm(name: str) -> str:
    """Match headers across EN/ES, NBSP, and minor spacing/unicode differences."""
    t = unicodedata.normalize("NFKC", str(name).replace("\xa0", " "))
    t = re.sub(r"\s+", " ", t.strip().lower())
    return t


def _atradius_header_keys() -> Tuple[Tuple[Tuple[str, ...], str], ...]:
    """Build ( (english, spanish, ...aliases), sql_col ) aligned by Atradius export column index."""
    en = (
        "Customer Id",
        "Legacy policy Id",
        "Customer name",
        "Customer reference",
        "Buyer Id",
        "Buyer name",
        "Buyer address",
        "Buyer city",
        "Buyer postcode",
        "Buyer area",
        "Buyer country name",
        "Buyer country code",
        "National reg number",
        "Buyer VAT number",
        "Dun & Bradstreet",
        "Credit reform",
        "Teikoku",
        "Fiscal code",
        "Trade sector",
        "Trade sector description",
        "Current buyer rating",
        "Current buyer rating class",
        "Current buyer rating date",
        "Previous buyer rating",
        "Previous buyer class",
        "Buyer rating change",
        "Credit limit Id",
        "Policy currency name",
        "Policy currency code",
        "Credit limit application amount (policy currency)",
        "Total credit limit decision amount (policy currency)",
        "Credit limit decision amount 1 (policy currency) ",
        "Credit limit decision amount 2 (policy currency)",
        "User currency name",
        "User currency code",
        "Credit limit application amount (user currency)",
        "Total credit limit decision amount (user currency)",
        "Credit limit decision amount 1 (user currency) ",
        "Credit limit decision amount 2 (user currency)",
        "Submitted by",
        "Application date",
        "Decision date",
        "Expiry date amount 1",
        "Expiry date amount 2",
        "Effect from date",
        "Withdrawal date",
        "Cancellation date",
        "End date",
        "Decision type",
        "Cover status",
        "Credit limit condition amount 1",
        "Credit limit condition amount 2",
        "Credit limit condition total amount",
        "Future events flag",
        "Non payments indicator",
        "Legal type",
        "Legal type description",
    )
    es = (
        "Nº de Asegurado",
        "Nº póliza legada",
        "Nombre del asegurado",
        "Referencia del asegurado",
        "Nº de Cliente",
        "Nombre del comprador",
        "Dirección del comprador",
        "Ciudad del comprador",
        "Código Postal del comprador",
        "Área del comprador",
        "País del comprador",
        "Código de país del comprador",
        "# de registro de comprador (RFC)",
        "Número VAT",
        "Dun & Bradstreet",
        "Credit reform",
        "Teikoku",
        "Código fiscal",
        "Sector comercial",
        "Descripción del sector comercial",
        "Rating actual del comprador",
        "Clase del rating del comprador",
        "Fecha del rating del comprador",
        "Rating anterior del comprador",
        "Clase anterior del comprador",
        "Cambio de rating del comprador",
        "Id de límite de crédito",
        "Moneda de la póliza",
        "Código de la moneda de la póliza",
        "Monto de la solicitud del límite (Moneda de la póliza)",
        "Monto total de decisiones (Moneda de la póliza)",
        "Monto de la decisión 1 (Moneda de la póliza)",
        "Monto de la decisión 2 (Moneda de la póliza)",
        "Moneda del usuario",
        "Código de la moneda del usuario",
        "Monto de la solicitud del límite (Moneda seleccionada por el usuario)",
        "Monto total de la decisión (Moneda seleccionada por el usuario)",
        "Monto de la decisión 1 (Moneda seleccionada por el usuario)",
        "Monto de la decisión 2 (Moneda seleccionada por el usuario)",
        "Presentado por",
        "Fecha de la solicitud",
        "Fecha de la decisión",
        "Fecha de expiración Monto 1",
        "Fecha de expiración Monto 2",
        "Decisión efectiva a partir de",
        "Fecha de expiración",
        "Fecha de cancelación",
        "Efectivo hasta",
        "Tipo de decisión de límite de crédito",
        "Estado de la cobertura",
        "Condición del Monto 1 ",
        "Condición del Monto 2  ",
        "Condición del Monto total ",
        "Alerta de eventos futuros",
        "Indicador del crédito vencido",
        "Tipo de sociedad",
        "Descripción de la forma legal",
    )
    sql_cols = (
        "Customer_Id",
        "Legacy_policy_Id",
        "Customer_name",
        "Customer_reference",
        "Buyer_Id",
        "Buyer_name",
        "Buyer_address",
        "Buyer_city",
        "Buyer_postcode",
        "Buyer_area",
        "Buyer_country_name",
        "Buyer_country_code",
        "National_reg_number",
        "Buyer_VAT_number",
        "Dun_and_Bradstreet",
        "Credit_reform",
        "Teikoku",
        "Fiscal_code",
        "Trade_sector",
        "Trade_sector_description",
        "Current_buyer_rating",
        "Current_buyer_rating_class",
        "Current_buyer_rating_date",
        "Previous_buyer_rating",
        "Previous_buyer_class",
        "Buyer_rating_change",
        "Credit_limit_Id",
        "Policy_currency_name",
        "Policy_currency_code",
        "Credit_limit_application_amount_policy_currency",
        "Total_credit_limit_decision_amount_policy_currency",
        "Credit_limit_decision_amount_1_policy_currency",
        "Credit_limit_decision_amount_2_policy_currency",
        "User_currency_name",
        "User_currency_code",
        "Credit_limit_application_amount_user_currency",
        "Total_credit_limit_decision_amount_user_currency",
        "Credit_limit_decision_amount_1_user_currency",
        "Credit_limit_decision_amount_2_user_currency",
        "Submitted_by",
        "Application_date",
        "Decision_date",
        "Expiry_date_amount_1",
        "Expiry_date_amount_2",
        "Effect_from_date",
        "Withdrawal_date",
        "Cancellation_date",
        "End_date",
        "Decision_type",
        "Cover_status",
        "Credit_limit_condition_amount_1",
        "Credit_limit_condition_amount_2",
        "Credit_limit_condition_total_amount",
        "Future_events_flag",
        "Non_payments_indicator",
        "Legal_type",
        "Legal_type_description",
    )
    assert len(en) == len(es) == len(sql_cols) == 57, (len(en), len(es), len(sql_cols))
    out: List[Tuple[Tuple[str, ...], str]] = []
    for e, s, sql in zip(en, es, sql_cols):
        if e == "Customer Id":
            keys = ("Customer Id", "Customer ID", s)
        else:
            keys = (e, s)
        out.append((keys, sql))
    return tuple(out)


ATRADIUS_COLUMN_MAPPING = _atradius_header_keys()

ATRADIUS_AMOUNT_SQL_COLS = frozenset(
    {
        "Credit_limit_application_amount_policy_currency",
        "Total_credit_limit_decision_amount_policy_currency",
        "Credit_limit_decision_amount_1_policy_currency",
        "Credit_limit_decision_amount_2_policy_currency",
        "Credit_limit_application_amount_user_currency",
        "Total_credit_limit_decision_amount_user_currency",
        "Credit_limit_decision_amount_1_user_currency",
        "Credit_limit_decision_amount_2_user_currency",
        "Credit_limit_condition_amount_1",
        "Credit_limit_condition_amount_2",
        "Credit_limit_condition_total_amount",
    }
)

ATRADIUS_DATE_SQL_COLS = frozenset(
    {
        "Current_buyer_rating_date",
        "Application_date",
        "Decision_date",
        "Expiry_date_amount_1",
        "Expiry_date_amount_2",
        "Effect_from_date",
        "Withdrawal_date",
        "Cancellation_date",
        "End_date",
    }
)

ATRADIUS_BUYER_ID_MAX_LEN = 100


def _atradius_buyer_id_text(raw: Any) -> Optional[str]:
    """Buyer_Id must bind as text (Excel often loads numeric ids as float)."""
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    try:
        if pd.isna(raw):
            return None
    except (TypeError, ValueError):
        pass
    if isinstance(raw, str):
        s = raw.strip()
        if not s:
            return None
        return s[:ATRADIUS_BUYER_ID_MAX_LEN]
    if isinstance(raw, bool):
        return "Yes" if raw else "No"
    if isinstance(raw, numbers.Integral) and not isinstance(raw, bool):
        s = str(int(raw))
        return s[:ATRADIUS_BUYER_ID_MAX_LEN]
    if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
        v = float(raw)
        if abs(v - round(v)) < 1e-9 and abs(v) < 1e15:
            s = str(int(round(v)))
        else:
            s = format(v, "f")
            if "." in s:
                s = s.rstrip("0").rstrip(".")
        return (s or None)[:ATRADIUS_BUYER_ID_MAX_LEN] if s else None
    s = _safe_str_cell(raw, None)
    if s is None:
        return None
    return s[:ATRADIUS_BUYER_ID_MAX_LEN]


def _ledger_database_name() -> str:
    from app.config import Config

    return Config.INSURANCE_REQUESTS_DATABASE


def _json_default(o: Any) -> Any:
    if isinstance(o, (datetime, date)):
        return o.isoformat()
    if isinstance(o, Decimal):
        return float(o)
    if pd.isna(o):
        return None
    return str(o)


def _row_dict_to_jsonable(row: pd.Series) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    for k, v in row.items():
        col = str(k).strip().replace("\xa0", " ")
        if pd.isna(v):
            out[col] = None
            continue
        if isinstance(v, (pd.Timestamp, datetime)):
            out[col] = v.isoformat() if hasattr(v, "isoformat") else str(v)
        elif isinstance(v, (int, float)) and not isinstance(v, bool):
            out[col] = float(v) if isinstance(v, float) or (isinstance(v, int) and not isinstance(v, bool)) else v
        else:
            out[col] = str(v).strip() if v is not None else None
    return out


def _generic_header_norm(name: str) -> str:
    """Normalize Excel column titles for generic (Coface / Allianz / EDC) header matching."""
    t = unicodedata.normalize("NFKC", str(name).replace("\xa0", " "))
    t = re.sub(r"[\u200b-\u200d\ufeff]", "", t)
    return re.sub(r"\s+", " ", t.strip().lower())


def _generic_series_lookup_dict(row: pd.Series) -> Dict[str, Any]:
    """First occurrence wins when two columns normalize to the same header."""
    d: Dict[str, Any] = {}
    for c in row.index:
        nk = _generic_header_norm(str(c))
        if nk not in d:
            d[nk] = row[c]
    return d


def _generic_raw_from_lookup(lookup: Dict[str, Any], header_keys: Tuple[str, ...]) -> Any:
    for k in header_keys:
        nk = _generic_header_norm(k)
        if nk in lookup:
            raw = lookup[nk]
            if raw is None or (isinstance(raw, float) and pd.isna(raw)):
                continue
            try:
                if pd.isna(raw):
                    continue
            except (TypeError, ValueError):
                pass
            return raw
    return None


def _find_col(d: Dict[str, Any], *candidates: str) -> Optional[Any]:
    norm_to_orig_key: Dict[str, Any] = {}
    for k in d:
        nk = _generic_header_norm(str(k))
        if nk not in norm_to_orig_key:
            norm_to_orig_key[nk] = k
    for c in candidates:
        ck = _generic_header_norm(c)
        if ck in norm_to_orig_key:
            return d[norm_to_orig_key[ck]]
    return None


def _find_col_header_substring(d: Dict[str, Any], fragment: str) -> Optional[Any]:
    """First column (sheet order) whose normalized header contains ``fragment``."""
    frag = _generic_header_norm(fragment)
    if not frag:
        return None
    for k, v in d.items():
        if frag in _generic_header_norm(str(k)):
            return v
    return None


def _find_first_numeric_by_header_substrings(d: Dict[str, Any], *fragments: str) -> Optional[float]:
    """
    For each fragment (longest first), return the first parseable float in column order
    whose header contains that fragment. Skips obvious date columns.
    """
    frags = sorted({_generic_header_norm(f) for f in fragments if f and _generic_header_norm(f)}, key=len, reverse=True)
    for frag in frags:
        for k, v in d.items():
            hk = _generic_header_norm(str(k))
            if frag not in hk:
                continue
            if "date" in hk and "amount" not in hk and "limit" not in hk:
                continue
            num = _to_float(v)
            if num is not None:
                return num
    return None


def _to_float(val: Any) -> Optional[float]:
    if val is None or (isinstance(val, float) and pd.isna(val)):
        return None
    try:
        if isinstance(val, str):
            s = val.replace(",", "").strip()
            if s == "" or s == "—":
                return None
        return float(val)
    except (TypeError, ValueError):
        return None


def _guess_normalized(d: Dict[str, Any]) -> Tuple[Optional[str], Optional[str], Optional[str], Optional[float], Optional[str], Optional[str]]:
    """
    Map variable insurer Excel layouts onto generic columns (Coface / Allianz / EDC).
    RowJson always holds the full row; these fields power filters and joins.
    """
    buyer = _find_col(
        d,
        "Buyer Name",
        "Buyer name",
        "Customer Name",
        "Customer name",
        "Company name",
        "Company Name",
        "Debtor name",
        "Debtor Name",
        "Insured name",
        "Insured Name",
        "Client name",
        "Partner name",
        "Buyer",
        "Customer",
        "Company",
        "Name",
    )
    if buyer is None:
        for frag in (
            "company name",
            "international business name",
            "debtor name",
            "insured party",
            "buyer company",
        ):
            buyer = _find_col_header_substring(d, frag)
            if buyer is not None and str(buyer).strip():
                break
        else:
            buyer = None
    if buyer is not None:
        buyer = str(buyer).strip() or None

    policy = _find_col(
        d,
        "Policy",
        "Policy number",
        "Policy Number",
        "Policy ref",
        "Policy Ref",
        "Policy reference",
        "Contract number",
        "Contract Number",
        "EASY No.",
        "EASY No",
        "Easynumber",
        "Legacy policy Id",
        "Legacy Policy Id",
        "Legacy policy ID",
    )
    if policy is None:
        policy = _find_col_header_substring(d, "easy no") or _find_col_header_substring(d, "policy ref")
    if policy is not None:
        if isinstance(policy, float) and not isinstance(policy, bool) and policy == int(policy):
            policy = str(int(policy))
        else:
            policy = str(policy).strip()
            if policy.endswith(".0") and policy[:-2].isdigit():
                policy = policy[:-2]
        policy = policy or None

    national = _find_col(
        d,
        "National ID",
        "National Id",
        "NationalId",
        "National registration",
        "National Registration Number",
        "VAT number",
        "VAT Number",
        "Tax identification",
        "Registration number",
        "Identification number",
        "D-U-N-S number",
        "DUNS",
        "D-U-N-S Number",
        "SIREN",
        "SIRET",
    )
    if national is None:
        for frag in ("registration number", "vat number", "tax id", "national id", "identification number"):
            national = _find_col_header_substring(d, frag)
            if national is not None and str(national).strip():
                break
        else:
            national = None
    if national is not None:
        national = str(national).strip() or None

    limit = _to_float(
        _find_col(
            d,
            "Total limit",
            "Total Limit",
            "Maximum credit limit",
            "Credit limit",
            "Cover amount",
            "Limit",
            "Credit limit decision amount 1 (policy currency) ",
            "Credit limit decision amount 1 (policy currency)",
            "Credit Limit Decision Amount 1 (Policy Currency)",
        )
    )
    if limit is None:
        limit = _find_first_numeric_by_header_substrings(
            d,
            "maximum credit limit",
            "total credit limit",
            "credit limit amount",
            "amount of the cover",
            "maximum amount of cover",
            "cover amount",
            "guarantee amount",
            "decision amount",
            "outstanding amount",
            "insured amount",
            "limit amount",
            "total limit",
            "credit limit",
        )

    cur = _find_col(
        d,
        "Currency",
        "Currency code",
        "Currency Code",
        "Cover currency",
        "Policy currency",
        "Policy currency code",
        "Request currency",
        "User currency",
        "CCY",
    )
    if cur is None:
        cur = _find_col_header_substring(d, "currency code") or _find_col_header_substring(d, "cover currency")
    if cur is not None:
        cur = str(cur).strip() or None
        if len(cur) > 10:
            cur = cur[:10]

    country = _find_col(
        d,
        "Country",
        "Country name",
        "Buyer country",
        "Country of buyer",
        "Country code",
    )
    if country is None:
        for frag in ("country of buyer", "buyer country", "country name", "country / region"):
            country = _find_col_header_substring(d, frag)
            if country is not None and str(country).strip():
                break
        else:
            country = None
    if country is not None:
        country = str(country).strip() or None

    return buyer, policy, national, limit, cur, country


def _coface_excel_easy_no_converter(value: Any) -> Any:
    """Keep EASY No. as string when Excel sends text (leading zeros). Numeric cells still lose padding."""
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return None
    if isinstance(value, str):
        s = value.strip()
        return s if s else None
    return str(value).strip() or None


def read_excel_dataframe(filepath: str, insurer_code: str) -> pd.DataFrame:
    ext = os.path.splitext(filepath)[1].lower()
    if ext == ".xls":
        engine = "xlrd"
    elif ext in (".xlsx", ".xlsm"):
        engine = "openpyxl"
    else:
        raise ValueError(f"Unsupported extension: {ext}")

    header = HEADER_ROW_BY_INSURER.get(insurer_code.upper(), 0)
    ic = insurer_code.strip().upper()
    if ic in ("COFACE_EUROPE", "COFACE_INTERNATIONAL"):
        return pd.read_excel(
            filepath,
            engine=engine,
            header=header,
            converters={"EASY No.": _coface_excel_easy_no_converter},
        )
    return pd.read_excel(filepath, engine=engine, header=header)


def _series_get(row: pd.Series, excel_key: str) -> Any:
    if excel_key in row.index:
        return row[excel_key]
    ek = excel_key.strip()
    for c in row.index:
        if str(c).strip() == ek:
            return row[c]
    return None


def _safe_str_cell(value: Any, default: Optional[str] = None) -> Optional[str]:
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return default
    s = str(value).strip()
    return s if s else default


def _safe_float_cell(value: Any, default: Optional[float] = None) -> Optional[float]:
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return default
    try:
        if isinstance(value, str):
            s = value.replace(",", "").replace("%", "").strip()
            if s == "" or s == "—":
                return default
        return float(value)
    except (TypeError, ValueError):
        return default


def _safe_int_cell(value: Any, default: Optional[int] = None) -> Optional[int]:
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return default
    try:
        if isinstance(value, str):
            s = value.strip()
            if s == "":
                return default
        return int(float(value))
    except (TypeError, ValueError):
        return default


def _safe_date_cell(value: Any) -> Optional[date]:
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return None
    try:
        if isinstance(value, str) and value.strip() == "":
            return None
        ts = pd.to_datetime(value, errors="coerce")
        if pd.isna(ts):
            return None
        return ts.date()
    except (TypeError, ValueError, OverflowError):
        return None


def _safe_datetime_cell(value: Any) -> Optional[datetime]:
    """Parse Excel / xlrd datetime or string into Python datetime for SQL DATETIME2."""
    if value is None or (isinstance(value, float) and pd.isna(value)):
        return None
    try:
        if pd.isna(value):
            return None
    except (TypeError, ValueError):
        pass
    try:
        if isinstance(value, str) and value.strip() == "":
            return None
        if isinstance(value, datetime):
            # pandas.NaT subclasses datetime; pd.isna(value) is handled above — keep dt path for real datetimes.
            dt = value
        elif isinstance(value, pd.Timestamp):
            if pd.isna(value):
                return None
            dt = value.to_pydatetime()
        else:
            ts = pd.to_datetime(value, errors="coerce")
            if pd.isna(ts):
                return None
            if isinstance(ts, pd.Timestamp):
                dt = ts.to_pydatetime()
            else:
                return None
        try:
            if pd.isna(dt):
                return None
        except (TypeError, ValueError):
            pass
        # Empty cells sometimes become year 1 (SQL min) or Excel epoch garbage — store NULL
        if dt <= datetime(1900, 1, 1):
            return None
        return dt
    except (TypeError, ValueError, OverflowError):
        return None


# Coface export — one SQL column per Excel column (sample: Coface 2026-04-23.xlsx, 57 columns).
_COFACE_EXCEL_HEADERS: Tuple[str, ...] = (
    "Company name",
    "International business name",
    "EASY No.",
    "Address",
    "Town",
    "Local town",
    "Postcode",
    "State/County",
    "Country name",
    "Country code",
    "Phone",
    "Buyer No.",
    "Legal identifier type 1",
    "Legal identifier value 1",
    "Legal identifier type 2",
    "Legal identifier value 2",
    "Legal identifier type 3",
    "Legal identifier value 3",
    "Product",
    "User ID",
    "Contract number",
    "Contract type",
    "Policyholder",
    "@rating notation",
    "Request date",
    "Customer's debtor reference",
    "Amount asked",
    "Currency amount asked",
    "Minimum shipment amount",
    "Minimum shipment currency",
    "Mode of payment",
    "Decision date",
    "Decision status",
    "Decision type",
    "Decision 1",
    "Decision 2",
    "Decision 3",
    "Effect date",
    "End date",
    "Amount agreed",
    "Currency amount agreed",
    "Guarantors required 1",
    "Guarantors required 2",
    "Guarantors required 3",
    "Guarantors provided 1",
    "Guarantors provided 2",
    "Guarantors provided 3",
    "Decision comment",
    "Insured percentage",
    "DRA",
    "N/A",
    "Operation label",
    "Operation number",
    "Favorite company",
    "Customer reference",
    "Outstanding amount",
    "Internal credit limit",
)

_COFACE_SQL_COLS: Tuple[str, ...] = (
    "Company_name",
    "International_business_name",
    "Easy_No",
    "Address",
    "Town",
    "Local_town",
    "Postcode",
    "State_County",
    "Country_name",
    "Country_code",
    "Phone",
    "Buyer_No",
    "Legal_identifier_type_1",
    "Legal_identifier_value_1",
    "Legal_identifier_type_2",
    "Legal_identifier_value_2",
    "Legal_identifier_type_3",
    "Legal_identifier_value_3",
    "Product",
    "User_ID",
    "Contract_number",
    "Contract_type",
    "Policyholder",
    "Rating_notation",
    "Request_date",
    "Customers_debtor_reference",
    "Amount_asked",
    "Currency_amount_asked",
    "Minimum_shipment_amount",
    "Minimum_shipment_currency",
    "Mode_of_payment",
    "Decision_date",
    "Decision_status",
    "Decision_type",
    "Decision_1",
    "Decision_2",
    "Decision_3",
    "Effect_date",
    "End_date",
    "Amount_agreed",
    "Currency_amount_agreed",
    "Guarantors_required_1",
    "Guarantors_required_2",
    "Guarantors_required_3",
    "Guarantors_provided_1",
    "Guarantors_provided_2",
    "Guarantors_provided_3",
    "Decision_comment",
    "Insured_percentage",
    "DRA",
    "Coface_NA_column",
    "Operation_label",
    "Operation_number",
    "Favorite_company",
    "Customer_reference",
    "Outstanding_amount",
    "Internal_credit_limit",
)

assert len(_COFACE_EXCEL_HEADERS) == len(_COFACE_SQL_COLS) == 57, (
    len(_COFACE_EXCEL_HEADERS),
    len(_COFACE_SQL_COLS),
)

COFACE_BODY_SPECS: Tuple[Tuple[str, Tuple[str, ...]], ...] = tuple(
    zip(_COFACE_SQL_COLS, ((h,) for h in _COFACE_EXCEL_HEADERS))
)

COFACE_DECIMAL_SQL_COLS = frozenset(
    {
        "Amount_asked",
        "Minimum_shipment_amount",
        "Amount_agreed",
        "Guarantors_required_1",
        "Guarantors_required_2",
        "Guarantors_required_3",
        "Guarantors_provided_1",
        "Guarantors_provided_2",
        "Guarantors_provided_3",
        "Insured_percentage",
        "Coface_NA_column",
        "Outstanding_amount",
        "Internal_credit_limit",
    }
)
COFACE_DECIMAL_DECISION_SQL_COLS = frozenset({"Decision_1", "Decision_2", "Decision_3"})
COFACE_DATE_SQL_COLS = frozenset(
    {
        "Request_date",
        "Decision_date",
        "Effect_date",
        "End_date",
    }
)
COFACE_LONG_TEXT_SQL_COLS = frozenset({"Decision_comment"})


def _coface_easy_no_cell(raw: Any) -> Optional[str]:
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    if isinstance(raw, str):
        s = raw.strip()
        return s if s else None
    if isinstance(raw, bool):
        return "Yes" if raw else "No"
    if isinstance(raw, numbers.Integral) and not isinstance(raw, bool):
        return str(int(raw))
    if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
        v = float(raw)
        if abs(v - round(v)) < 1e-9 and abs(v) < 1e15:
            return str(int(round(v)))
        s = format(v, "f")
        if "." in s:
            s = s.rstrip("0").rstrip(".")
        return s or None
    return _safe_str_cell(raw, None)


def _coface_decision_text_cell(raw: Any) -> Optional[str]:
    """Decision 1–3 are NVARCHAR in SQL (limits, codes, or mixed text from Coface)."""
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    if isinstance(raw, bool):
        return "Yes" if raw else "No"
    if isinstance(raw, (pd.Timestamp, datetime)):
        d = _safe_date_cell(raw)
        return _safe_str_cell(d, None)
    if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
        v = float(raw)
        if abs(v - round(v)) < 1e-9 and abs(v) < 1e15:
            s = str(int(round(v)))
        else:
            s = format(v, "g")
        return s[:500] if len(s) > 500 else s
    s = _safe_str_cell(raw, None)
    if s is None:
        return None
    return s[:500] if len(s) > 500 else s


def _coface_cell_value(raw: Any, sql_col: str) -> Any:
    if sql_col == "Easy_No":
        return _coface_easy_no_cell(raw)
    if sql_col in COFACE_DECIMAL_DECISION_SQL_COLS:
        return _coface_decision_text_cell(raw)
    if sql_col in COFACE_DECIMAL_SQL_COLS:
        return _safe_float_cell(raw, None)
    if sql_col in COFACE_DATE_SQL_COLS:
        return _safe_date_cell(raw)
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    if isinstance(raw, (pd.Timestamp, datetime)):
        return _safe_date_cell(raw)
    if isinstance(raw, bool):
        return "Yes" if raw else "No"
    if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
        v = float(raw)
        s2 = str(int(v)) if v == int(v) and abs(v) < 1e15 else str(v)
        if sql_col in ("Contract_number", "Operation_number") and s2.endswith(".0"):
            core = s2[:-2]
            if core.replace("-", "").isdigit():
                s2 = core
        if len(s2) > 200 and sql_col not in COFACE_LONG_TEXT_SQL_COLS:
            return s2[:200]
        return s2
    s = _safe_str_cell(raw, None)
    if s is None:
        return None
    if sql_col in ("Contract_number", "Operation_number") and s.endswith(".0") and s[:-2].replace("-", "").isdigit():
        s = s[:-2]
    max_len = 500_000 if sql_col in COFACE_LONG_TEXT_SQL_COLS else 4000
    if len(s) > max_len:
        return s[:max_len]
    return s


def _build_coface_insert_params(
    batch_id: int,
    entity: str,
    extract_d: date,
    source_row: int,
    filepath: str,
    import_dt: datetime,
    row: pd.Series,
) -> Tuple[Any, ...]:
    lookup = _generic_series_lookup_dict(row)
    body: List[Any] = []
    for sql_col, header_keys in COFACE_BODY_SPECS:
        raw = _generic_raw_from_lookup(lookup, header_keys)
        body.append(_coface_cell_value(raw, sql_col))
    return (
        batch_id,
        entity,
        extract_d,
        source_row,
        filepath,
        import_dt,
        *body,
    )


def _coface_insert_sql(table_name: str) -> str:
    # Bracket every column: names like User_ID / DRA can interact badly with T-SQL parsing.
    detail = [f"[{sql_col}]" for sql_col, _ in COFACE_BODY_SPECS]
    cols = [
        "[BatchId]",
        "[CopapEntityCode]",
        "[ExtractDate]",
        "[SourceRow]",
        "[File_Path]",
        "[Import_Date]",
        *detail,
    ]
    ph = ", ".join(["?"] * len(cols))
    return f"INSERT INTO dbo.[{table_name}] ({', '.join(cols)}) VALUES ({ph})"


# EDC portfolio extract (.xls) — header row after title block (sample: EDC 2026-04-23.xls).
_EDC_EXCEL_HEADERS: Tuple[str, ...] = (
    "Policy",
    "Your Reference",
    "Buyer",
    "CID",
    "Ctry",
    "Approved Amount",
    "Cur.",
    "Expiry Date",
    "Other Conditions",
    "Effective date",
    "Payment terms",
    "Broker",
)

_EDC_SQL_COLS: Tuple[str, ...] = (
    "Policy",
    "Your_Reference",
    "Buyer",
    "CID",
    "Ctry",
    "Approved_Amount",
    "Currency_code",
    "Expiry_Date",
    "Other_Conditions",
    "Effective_date",
    "Payment_terms",
    "Broker",
)

assert len(_EDC_EXCEL_HEADERS) == len(_EDC_SQL_COLS) == 12, (len(_EDC_EXCEL_HEADERS), len(_EDC_SQL_COLS))

EDC_BODY_SPECS: Tuple[Tuple[str, Tuple[str, ...]], ...] = tuple(zip(_EDC_SQL_COLS, ((h,) for h in _EDC_EXCEL_HEADERS)))

EDC_DECIMAL_SQL_COLS = frozenset({"Approved_Amount"})
EDC_DATETIME_SQL_COLS = frozenset({"Expiry_Date", "Effective_date"})


def _edc_cell_value(raw: Any, sql_col: str) -> Any:
    if sql_col in EDC_DECIMAL_SQL_COLS:
        return _safe_float_cell(raw, None)
    if sql_col in EDC_DATETIME_SQL_COLS:
        return _safe_datetime_cell(raw)
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    if isinstance(raw, bool):
        return "Yes" if raw else "No"
    if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
        v = float(raw)
        s2 = str(int(v)) if v == int(v) and abs(v) < 1e15 else str(v)
        if sql_col == "CID" and s2.endswith(".0") and s2[:-2].replace("-", "").isdigit():
            s2 = s2[:-2]
        return s2[:500] if len(s2) > 500 else s2
    s = _safe_str_cell(raw, None)
    if s is None:
        return None
    if sql_col == "CID" and s.endswith(".0") and s[:-2].replace("-", "").isdigit():
        s = s[:-2]
    if len(s) > 4000:
        return s[:4000]
    return s


def _build_edc_insert_params(
    batch_id: int,
    entity: str,
    extract_d: date,
    source_row: int,
    filepath: str,
    import_dt: datetime,
    row: pd.Series,
) -> Tuple[Any, ...]:
    lookup = _generic_series_lookup_dict(row)
    body: List[Any] = []
    for sql_col, header_keys in EDC_BODY_SPECS:
        raw = _generic_raw_from_lookup(lookup, header_keys)
        body.append(_edc_cell_value(raw, sql_col))
    return (
        batch_id,
        entity,
        extract_d,
        source_row,
        filepath,
        import_dt,
        *body,
    )


def _edc_insert_sql(table_name: str) -> str:
    detail = [f"[{sql_col}]" for sql_col, _ in EDC_BODY_SPECS]
    cols = [
        "[BatchId]",
        "[CopapEntityCode]",
        "[ExtractDate]",
        "[SourceRow]",
        "[File_Path]",
        "[Import_Date]",
        *detail,
    ]
    ph = ", ".join(["?"] * len(cols))
    return f"INSERT INTO dbo.[{table_name}] ({', '.join(cols)}) VALUES ({ph})"


# Allianz CLM export (English headers) — aligned with sample layout 2026-04-23 (62 data columns).
_ALLIANZ_EXCEL_HEADERS: Tuple[str, ...] = (
    "Num",
    "coverId",
    "Primary policy number",
    "Primary policy extension number",
    "Credit limit type",
    "Policy name",
    "EH ID",
    "Company name",
    "Customer reference",
    "Grade",
    "Grade last review Date",
    "Credit limit status",
    "Decision date",
    "Start date",
    "Credit limit amount",
    "Credit limit currency",
    "Decision",
    "Reason for decision",
    "External narratives",
    "Underwriter comment",
    "Specific Insured percentage",
    "Specific payment terms (days)",
    "Delayed effect date",
    "Credit limit expiry date",
    "Temporary increase amount",
    "Temporary increase currency",
    "Temporary increase expiry date",
    "Temporary increase insured percentage",
    "Temporary increase parment terms (days)",
    "Request date",
    "Requested amount",
    "Requested currency",
    "Requested payment terms",
    "Requested expiry date",
    "Temporary increase amount requested",
    "Temporary increase expiry date requested",
    "Request ID",
    "Limit endorsement number",
    "Request Time",
    "Response time",
    "Made by",
    "Temporary increase start date",
    "Identifier type",
    "Identifier",
    "Status of the company",
    "Street name",
    "Postcode",
    "City",
    "State/Region/Country",
    "Country",
    "Special conditions",
    "Permanent Other Terms 1",
    "Permanent Other Terms 2",
    "Permanent Other Terms 3",
    "Permanent Other Terms 4",
    "Temp Other Terms",
    "Extraction date",
    "Proactive alert",
    "Proactive alert date",
    "Cover group role",
    "Cover group ID",
    "Grade cover",
)

_ALLIANZ_SQL_TYPED: Tuple[str, ...] = (
    "Num",
    "Cover_id",
    "Primary_policy_number",
    "Primary_policy_extension_number",
    "Credit_limit_type",
    "Policy_name",
    "EH_ID",
    "Company_name",
    "Customer_reference",
    "Grade",
    "Grade_last_review_date",
    "Credit_limit_status",
    "Decision_date",
    "Start_date",
    "Credit_limit_amount",
    "Credit_limit_currency",
    "Decision",
    "Reason_for_decision",
    "External_narratives",
    "Underwriter_comment",
    "Specific_insured_percentage",
    "Specific_payment_terms_days",
    "Delayed_effect_date",
    "Credit_limit_expiry_date",
    "Temporary_increase_amount",
    "Temporary_increase_currency",
    "Temporary_increase_expiry_date",
    "Temporary_increase_insured_percentage",
    "Temporary_increase_payment_terms_days",
    "Request_date",
    "Requested_amount",
    "Requested_currency",
    "Requested_payment_terms",
    "Requested_expiry_date",
    "Temporary_increase_amount_requested",
    "Temporary_increase_expiry_date_requested",
    "Request_ID",
    "Limit_endorsement_number",
    "Request_time",
    "Response_time",
    "Made_by",
    "Temporary_increase_start_date",
    "Identifier_type",
    "Identifier",
    "Status_of_the_company",
    "Street_name",
    "Postcode",
    "City",
    "State_region_country",
    "Buyer_country",
    "Special_conditions",
    "Permanent_other_terms_1",
    "Permanent_other_terms_2",
    "Permanent_other_terms_3",
    "Permanent_other_terms_4",
    "Temp_other_terms",
    "Extraction_date",
    "Proactive_alert",
    "Proactive_alert_date",
    "Cover_group_role",
    "Cover_group_ID",
    "Grade_cover",
)

assert len(_ALLIANZ_EXCEL_HEADERS) == len(_ALLIANZ_SQL_TYPED) == 62, (
    len(_ALLIANZ_EXCEL_HEADERS),
    len(_ALLIANZ_SQL_TYPED),
)

ALLIANZ_BODY_SPECS: Tuple[Tuple[str, Tuple[str, ...]], ...] = (
    ("BuyerName", ("Company name",)),
    ("PolicyRef", ("Primary policy number",)),
    ("NationalId", ("Identifier",)),
    ("LimitAmount", ("Credit limit amount",)),
    ("CurrencyCode", ("Credit limit currency",)),
    ("Country", ("Country",)),
) + tuple(zip(_ALLIANZ_SQL_TYPED, ((h,) for h in _ALLIANZ_EXCEL_HEADERS)))

ALLIANZ_DECIMAL_SQL_COLS = frozenset(
    {
        "LimitAmount",
        "Credit_limit_amount",
        "Temporary_increase_amount",
        "Requested_amount",
        "Temporary_increase_amount_requested",
        "Specific_insured_percentage",
        "Temporary_increase_insured_percentage",
    }
)
ALLIANZ_DATE_SQL_COLS = frozenset(
    {
        "Grade_last_review_date",
        "Decision_date",
        "Start_date",
        "Delayed_effect_date",
        "Credit_limit_expiry_date",
        "Temporary_increase_expiry_date",
        "Request_date",
        "Requested_expiry_date",
        "Temporary_increase_expiry_date_requested",
        "Temporary_increase_start_date",
        "Extraction_date",
        "Proactive_alert_date",
    }
)
ALLIANZ_INT_SQL_COLS = frozenset(
    {
        "Grade",
        "Specific_payment_terms_days",
        "Temporary_increase_payment_terms_days",
    }
)
ALLIANZ_BIGINT_SQL_COLS = frozenset({"Num", "EH_ID", "Limit_endorsement_number"})
ALLIANZ_LONG_TEXT_SQL_COLS = frozenset(
    {
        "Reason_for_decision",
        "External_narratives",
        "Underwriter_comment",
        "Special_conditions",
        "Permanent_other_terms_1",
        "Permanent_other_terms_2",
        "Permanent_other_terms_3",
        "Permanent_other_terms_4",
        "Temp_other_terms",
    }
)


def _allianz_cell_value(raw: Any, sql_col: str) -> Any:
    if sql_col in ALLIANZ_DECIMAL_SQL_COLS:
        return _safe_float_cell(raw, None)
    if sql_col in ALLIANZ_DATE_SQL_COLS:
        return _safe_date_cell(raw)
    if sql_col in ALLIANZ_INT_SQL_COLS:
        return _safe_int_cell(raw, None)
    if sql_col in ALLIANZ_BIGINT_SQL_COLS:
        if raw is None or (isinstance(raw, float) and pd.isna(raw)):
            return None
        try:
            if isinstance(raw, str):
                s = raw.strip().replace(",", "")
                if s == "":
                    return None
                return int(float(s))
            if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
                if abs(float(raw)) > 9e18:
                    return None
                return int(float(raw))
        except (TypeError, ValueError, OverflowError):
            return None
        return None
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    if isinstance(raw, (pd.Timestamp, datetime)):
        if sql_col in ("Request_time", "Response_time"):
            return raw.isoformat(sep=" ", timespec="seconds")[:200]
        return _safe_date_cell(raw)
    if isinstance(raw, bool):
        return "Yes" if raw else "No"
    if isinstance(raw, numbers.Real) and not isinstance(raw, bool):
        v = float(raw)
        s2 = str(int(v)) if v == int(v) and abs(v) < 1e15 else str(v)
        if sql_col in ("PolicyRef", "Cover_id", "Request_ID") and s2.endswith(".0") and s2[:-2].replace("-", "").isdigit():
            s2 = s2[:-2]
        if len(s2) > 200 and sql_col not in ALLIANZ_LONG_TEXT_SQL_COLS:
            return s2[:200]
        return s2
    s = _safe_str_cell(raw, None)
    if s is None:
        return None
    if sql_col in ("PolicyRef", "Cover_id", "Request_ID") and s.endswith(".0") and s[:-2].replace("-", "").isdigit():
        s = s[:-2]
    max_len = 500_000 if sql_col in ALLIANZ_LONG_TEXT_SQL_COLS else 4000
    if len(s) > max_len:
        return s[:max_len]
    return s


def _build_allianz_insert_params(
    batch_id: int,
    entity: str,
    extract_d: date,
    source_row: int,
    filepath: str,
    import_dt: datetime,
    row: pd.Series,
    row_json: str,
) -> Tuple[Any, ...]:
    lookup = _generic_series_lookup_dict(row)
    body: List[Any] = []
    for sql_col, header_keys in ALLIANZ_BODY_SPECS:
        raw = _generic_raw_from_lookup(lookup, header_keys)
        body.append(_allianz_cell_value(raw, sql_col))
    return (
        batch_id,
        entity,
        extract_d,
        source_row,
        filepath,
        import_dt,
        *body,
        row_json,
    )


def _allianz_insert_sql(table_name: str) -> str:
    detail = [sql_col for sql_col, _ in ALLIANZ_BODY_SPECS]
    cols = ["BatchId", "CopapEntityCode", "ExtractDate", "SourceRow", "File_Path", "Import_Date"] + detail + ["RowJson"]
    ph = ", ".join(["?"] * len(cols))
    return f"INSERT INTO dbo.[{table_name}] ({', '.join(cols)}) VALUES ({ph})"


def _parse_extract_date(extract_date: str) -> date:
    s = (extract_date or "").strip()[:10]
    return datetime.strptime(s, "%Y-%m-%d").date()


def _build_aig_insert_params(
    batch_id: int,
    entity: str,
    extract_d: date,
    source_row: int,
    filepath: str,
    row: pd.Series,
    created_by: str,
) -> Tuple[Any, ...]:
    buyer_name = _safe_str_cell(_series_get(row, "Buyer Name"), "") or ""
    policy_number = _safe_str_cell(_series_get(row, "Policy"), "") or ""
    national_id = _safe_str_cell(_series_get(row, "National ID"), "") or ""
    duns_number = _safe_str_cell(_series_get(row, "D-U-N-S number"), "") or ""
    buyer_ref = _safe_str_cell(_series_get(row, "Buyer ref."), "") or ""
    cid = _safe_str_cell(_series_get(row, "CID"), "") or ""
    zip_code = _safe_str_cell(_series_get(row, "Zip code"), "") or ""
    city = _safe_str_cell(_series_get(row, "City"), "") or ""
    state_province = _safe_str_cell(_series_get(row, "State/ Province"), "") or ""
    country = _safe_str_cell(_series_get(row, "Country"), "") or ""
    currency = _safe_str_cell(_series_get(row, "Currency"), "USD") or "USD"
    additional_cover = _safe_str_cell(_series_get(row, "Additional cover"), "") or ""
    special_conditions = _safe_str_cell(_series_get(row, "Special conditions"), "") or ""
    reason = _safe_str_cell(_series_get(row, "Reason"), "") or ""
    comment = _safe_str_cell(_series_get(row, "Comment"), "") or ""
    broker = _safe_str_cell(_series_get(row, "Broker"), "") or ""
    insured = _safe_str_cell(_series_get(row, "Insured"), "") or ""
    request_currency = _safe_str_cell(_series_get(row, "Request currency"), "USD") or "USD"

    total_limit = _safe_float_cell(_series_get(row, "Total limit"), 0.0) or 0.0
    limit_v = _safe_float_cell(_series_get(row, "Limit"), 0.0) or 0.0

    insured_percent_raw = _series_get(row, "Insured Percentage")
    if isinstance(insured_percent_raw, str):
        insured_percent_raw = insured_percent_raw.replace("%", "").strip()
    insured_percent = _safe_float_cell(insured_percent_raw, 0.0) or 0.0

    buyer_deductible = _safe_float_cell(_series_get(row, "Buyer deductible"), 0.0) or 0.0
    payment_terms_days = _safe_int_cell(_series_get(row, "Payment terms (days)"), 0) or 0
    primary_limit = _safe_float_cell(_series_get(row, "Primary Limit"), 0.0) or 0.0
    request_amount = _safe_float_cell(_series_get(row, "Request amount"), 0.0) or 0.0

    effective_date = _safe_date_cell(_series_get(row, "Effective date"))
    limit_expiry_date = _safe_date_cell(_series_get(row, "Limit expiry date"))
    add_cov_expiry_date = _safe_date_cell(_series_get(row, "Add. cov. expiry date"))
    request_date = _safe_date_cell(_series_get(row, "Request date"))

    return (
        batch_id,
        entity,
        extract_d,
        source_row,
        filepath,
        buyer_name or None,
        policy_number or None,
        total_limit,
        currency,
        effective_date,
        limit_expiry_date,
        add_cov_expiry_date,
        national_id or None,
        duns_number or None,
        buyer_ref or None,
        cid or None,
        zip_code or None,
        city or None,
        state_province or None,
        country or None,
        limit_v,
        additional_cover or None,
        insured_percent,
        buyer_deductible,
        payment_terms_days,
        special_conditions or None,
        reason or None,
        comment or None,
        primary_limit,
        broker or None,
        insured or None,
        request_date,
        request_amount,
        request_currency,
        created_by or "System",
    )


def _atradius_lookup_dict(row: pd.Series) -> Dict[str, Any]:
    """Map normalized header -> first cell value (handles duplicate normalized names)."""
    d: Dict[str, Any] = {}
    for c in row.index:
        nk = _atradius_header_norm(str(c))
        if nk not in d:
            d[nk] = row[c]
    return d


def _atradius_raw_from_lookup(lookup: Dict[str, Any], header_keys: Tuple[str, ...]) -> Any:
    for k in header_keys:
        nk = _atradius_header_norm(k)
        if nk in lookup:
            raw = lookup[nk]
            if raw is None or (isinstance(raw, float) and pd.isna(raw)):
                continue
            return raw
    return None


def _atradius_cell_value(raw: Any, sql_col: str) -> Any:
    if sql_col in ATRADIUS_AMOUNT_SQL_COLS:
        v = _safe_float_cell(raw, None)
        return v
    if sql_col in ATRADIUS_DATE_SQL_COLS:
        return _safe_date_cell(raw)
    if sql_col == "Buyer_Id":
        return _atradius_buyer_id_text(raw)
    if raw is None or (isinstance(raw, float) and pd.isna(raw)):
        return None
    if isinstance(raw, (pd.Timestamp, datetime)):
        d = _safe_date_cell(raw)
        return d
    if isinstance(raw, bool):
        pass
    elif isinstance(raw, numbers.Real):
        return float(raw)
    s = _safe_str_cell(raw, None)
    if s is None:
        return None
    if len(s) > 4000:
        return s[:4000]
    return s


def _build_atradius_insert_params(
    batch_id: int,
    entity: str,
    extract_d: date,
    source_row: int,
    filepath: str,
    import_dt: datetime,
    row: pd.Series,
) -> Tuple[Any, ...]:
    head: List[Any] = [batch_id, entity, extract_d, source_row, filepath, import_dt]
    body: List[Any] = []
    lookup = _atradius_lookup_dict(row)
    for header_keys, sql_col in ATRADIUS_COLUMN_MAPPING:
        raw = _atradius_raw_from_lookup(lookup, header_keys)
        body.append(_atradius_cell_value(raw, sql_col))
    return tuple(head + body)


def _atradius_insert_sql(table_name: str) -> str:
    body_cols = [sql for _, sql in ATRADIUS_COLUMN_MAPPING]
    cols = ["BatchId", "CopapEntityCode", "ExtractDate", "SourceRow", "File_Path", "Import_Date"] + body_cols
    ph = ", ".join(["?"] * len(cols))
    return f"INSERT INTO dbo.[{table_name}] ({', '.join(cols)}) VALUES ({ph})"


def _generic_insert_sql(table_name: str) -> str:
    return (
        f"INSERT INTO dbo.[{table_name}] ("
        "BatchId, CopapEntityCode, ExtractDate, SourceRow, "
        "BuyerName, PolicyRef, NationalId, LimitAmount, CurrencyCode, Country, RowJson"
        ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    )


_AIG_INSERT_SQL = """
INSERT INTO dbo.CreditInsurance_AIG_Extract (
    BatchId, CopapEntityCode, ExtractDate, SourceRow,
    File_Path, Buyer_Name, Policy_number, Total_limit, Currency,
    Effective_date, Limit_expiry_date, Add_cov_expiry_date,
    National_ID, DUNS_number, Buyer_ref, CID, Zip_code, City, State_Province, Country,
    Limit, Additional_cover, Insured_Percent, Buyer_deductible, Payment_terms_days,
    Special_conditions, Reason, Comment, Primary_Limit, Broker, Insured,
    Request_date, Request_amount, Request_currency, Created_By
) VALUES (
    ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?
)
"""


def import_credit_insurance_extract(
    filepath: str,
    copap_entity_code: str,
    insurer_code: str,
    extract_date: str,
    db_service: Any,
    imported_by: Optional[str] = "System",
) -> List[Dict[str, Any]]:
    """
    Load Excel into CreditInsurance_Extract_Batch and the insurer-specific extract table.

    Deletes all prior batches (and detail rows, via ON DELETE CASCADE) for the same
    (CopapEntityCode, InsurerCode), then inserts one new batch. ExtractDate is metadata
    for the new snapshot only — older dates for that entity×insurer are not retained.

    `extract_date`: 'YYYY-MM-DD'
    """
    insurer = insurer_code.strip().upper()
    if insurer not in INSURER_CODES:
        raise ValueError(f"Insurer must be one of: {', '.join(INSURER_CODES)}")

    entity = (copap_entity_code or "").strip()
    if not entity:
        raise ValueError("CopapEntityCode is required")

    if not os.path.isfile(filepath):
        return [{"status": "Error", "details": f"File not found: {filepath}", "records": 0, "imported": 0, "errors": 1}]

    orig_name = os.path.basename(filepath)
    ext = os.path.splitext(filepath)[1].lower() or None

    try:
        extract_d = _parse_extract_date(extract_date)
    except ValueError:
        return [{"status": "Error", "details": "extractDate must be YYYY-MM-DD", "records": 0, "imported": 0, "errors": 1}]

    try:
        df = read_excel_dataframe(filepath, insurer)
    except Exception as e:
        logger.exception("Excel read failed")
        return [{"status": "Error", "details": str(e), "records": 0, "imported": 0, "errors": 1}]

    df.columns = [str(c).replace("\xa0", " ") for c in df.columns]

    source_rows = int(len(df))
    if source_rows == 0:
        return [{"status": "Error", "details": "Excel has no data rows", "records": 0, "imported": 0, "errors": 0}]

    database_name = _ledger_database_name()
    conn = None
    err_count = 0
    loaded = 0

    try:
        conn = db_service.get_connection(database_name)
        conn.autocommit = False
        cur = conn.cursor()

        cur.execute(
            """
            DELETE FROM dbo.CreditInsurance_Extract_Batch
            WHERE CopapEntityCode = ? AND InsurerCode = ?
            """,
            (entity, insurer),
        )
        deleted_batches = cur.rowcount if cur.rowcount is not None and cur.rowcount >= 0 else 0
        if deleted_batches:
            logger.info(
                "Deleted prior extract batch(es): entity=%s insurer=%s (%s batch row(s)); new extract_date=%s",
                entity,
                insurer,
                deleted_batches,
                extract_date,
            )

        cur.execute(
            """
            INSERT INTO dbo.CreditInsurance_Extract_Batch (
                CopapEntityCode, InsurerCode, ExtractDate, OriginalFileName, FilePath, FileExtension,
                ImportedBy, SourceRowCount, RowsLoaded, Status, ErrorMessage
            )
            OUTPUT INSERTED.BatchId
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, N'OK', NULL)
            """,
            (
                entity,
                insurer,
                extract_date,
                orig_name,
                filepath,
                ext,
                imported_by or "System",
                source_rows,
                0,
            ),
        )
        out_b = cur.fetchone()
        if not out_b:
            raise RuntimeError("INSERT batch did not return BatchId")
        batch_id = int(out_b[0])

        who = (imported_by or "System").strip() or "System"
        import_dt = datetime.utcnow()

        if insurer == "AIG":
            for n, (_, row) in enumerate(df.iterrows()):
                try:
                    params = _build_aig_insert_params(batch_id, entity, extract_d, n + 1, filepath, row, who)
                    cur.execute(_AIG_INSERT_SQL, params)
                    loaded += 1
                except Exception as ex:
                    logger.warning("AIG row %s skipped: %s", n + 1, ex)
                    err_count += 1

        elif insurer in ("ATRADIUS_BNC", "ATRADIUS_CIBC"):
            table = INSURER_EXTRACT_TABLE[insurer]
            ins_sql = _atradius_insert_sql(table)
            for n, (_, row) in enumerate(df.iterrows()):
                try:
                    params = _build_atradius_insert_params(
                        batch_id, entity, extract_d, n + 1, filepath, import_dt, row
                    )
                    cur.execute(ins_sql, params)
                    loaded += 1
                except Exception as ex:
                    logger.warning("Atradius row %s skipped: %s", n + 1, ex)
                    err_count += 1

        elif insurer == "ALLIANZ":
            table = INSURER_EXTRACT_TABLE[insurer]
            ins_sql = _allianz_insert_sql(table)
            for n, (_, row) in enumerate(df.iterrows()):
                try:
                    d = _row_dict_to_jsonable(row)
                    jtxt = json.dumps(d, default=_json_default, ensure_ascii=False)
                    if len(jtxt) > 1_500_000:
                        jtxt = jtxt[:1_500_000] + '"…[truncated]"'
                    params = _build_allianz_insert_params(
                        batch_id, entity, extract_d, n + 1, filepath, import_dt, row, jtxt
                    )
                    cur.execute(ins_sql, params)
                    loaded += 1
                except Exception as ex:
                    logger.warning("Allianz row %s skipped: %s", n + 1, ex)
                    err_count += 1

        elif insurer in ("COFACE_EUROPE", "COFACE_INTERNATIONAL"):
            table = INSURER_EXTRACT_TABLE[insurer]
            ins_sql = _coface_insert_sql(table)
            for n, (_, row) in enumerate(df.iterrows()):
                try:
                    params = _build_coface_insert_params(
                        batch_id,
                        entity,
                        extract_d,
                        n + 1,
                        filepath,
                        import_dt,
                        row,
                    )
                    cur.execute(ins_sql, params)
                    loaded += 1
                except Exception as ex:
                    logger.warning("Coface row %s skipped: %s", n + 1, ex)
                    err_count += 1

        elif insurer == "EDC":
            table = INSURER_EXTRACT_TABLE[insurer]
            ins_sql = _edc_insert_sql(table)
            for n, (_, row) in enumerate(df.iterrows()):
                try:
                    params = _build_edc_insert_params(
                        batch_id, entity, extract_d, n + 1, filepath, import_dt, row
                    )
                    cur.execute(ins_sql, params)
                    loaded += 1
                except Exception as ex:
                    logger.warning("EDC row %s skipped: %s", n + 1, ex)
                    err_count += 1

        else:
            table = INSURER_EXTRACT_TABLE[insurer]
            ins_sql = _generic_insert_sql(table)
            for n, (_, row) in enumerate(df.iterrows()):
                try:
                    d = _row_dict_to_jsonable(row)
                    jtxt = json.dumps(d, default=_json_default, ensure_ascii=False)
                    if len(jtxt) > 1_500_000:
                        jtxt = jtxt[:1_500_000] + '"…[truncated]"'
                    buyer, policy, national, limit_v, cur_v, country = _guess_normalized(d)
                    cur.execute(
                        ins_sql,
                        (
                            batch_id,
                            entity,
                            extract_d,
                            n + 1,
                            buyer,
                            policy,
                            national,
                            limit_v,
                            cur_v,
                            country,
                            jtxt,
                        ),
                    )
                    loaded += 1
                except Exception as ex:
                    logger.warning("Row %s skipped: %s", n + 1, ex)
                    err_count += 1

        if loaded == 0:
            conn.rollback()
            return [
                {
                    "status": "Error",
                    "details": "No rows could be inserted (check file layout vs insurer)",
                    "records": source_rows,
                    "imported": 0,
                    "errors": max(1, err_count),
                }
            ]

        cur.execute(
            """
            UPDATE dbo.CreditInsurance_Extract_Batch
            SET RowsLoaded = ?, SourceRowCount = ?
            WHERE BatchId = ?
            """,
            (loaded, source_rows, batch_id),
        )

        hist_status = "Success" if err_count == 0 else "Partial"
        cur.execute(
            """
            INSERT INTO dbo.Insurance_Import_History (
                Insurance_Provider, Status, Records_Processed, Records_Imported,
                Extract_Date, File_Path, Copap_Entity, Insurer_Code, ExtractBatchId
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                f"CLM:{insurer}",
                hist_status,
                source_rows,
                loaded,
                extract_date,
                filepath,
                entity,
                insurer,
                batch_id,
            ),
        )

        conn.commit()
        return [
            {
                "status": "Success",
                "details": f"Loaded {loaded} row(s) for {entity} / {insurer} as of {extract_date}",
                "records": source_rows,
                "imported": loaded,
                "errors": err_count,
                "batchId": batch_id,
                "database": database_name,
            }
        ]
    except Exception as e:
        if conn:
            try:
                conn.rollback()
            except Exception:
                pass
        logger.exception("import_credit_insurance_extract failed")
        return [{"status": "Error", "details": str(e), "records": source_rows, "imported": 0, "errors": 1}]
    finally:
        if conn:
            try:
                conn.close()
            except Exception:
                pass
