import json

sp = json.load(
    open(r"c:\Users\mcecchi\sql-web-browser\Accounting\tmp_atradius_cols.json", encoding="utf-8")
)
en_sql = [
    ("Customer Id", "Customer_Id"),
    ("Legacy policy Id", "Legacy_policy_Id"),
    ("Customer name", "Customer_name"),
    ("Customer reference", "Customer_reference"),
    ("Buyer Id", "Buyer_Id"),
    ("Buyer name", "Buyer_name"),
    ("Buyer address", "Buyer_address"),
    ("Buyer city", "Buyer_city"),
    ("Buyer postcode", "Buyer_postcode"),
    ("Buyer area", "Buyer_area"),
    ("Buyer country name", "Buyer_country_name"),
    ("Buyer country code", "Buyer_country_code"),
    ("National reg number", "National_reg_number"),
    ("Buyer VAT number", "Buyer_VAT_number"),
    ("Dun & Bradstreet", "Dun_and_Bradstreet"),
    ("Credit reform", "Credit_reform"),
    ("Teikoku", "Teikoku"),
    ("Fiscal code", "Fiscal_code"),
    ("Trade sector", "Trade_sector"),
    ("Trade sector description", "Trade_sector_description"),
    ("Current buyer rating", "Current_buyer_rating"),
    ("Current buyer rating class", "Current_buyer_rating_class"),
    ("Current buyer rating date", "Current_buyer_rating_date"),
    ("Previous buyer rating", "Previous_buyer_rating"),
    ("Previous buyer class", "Previous_buyer_class"),
    ("Buyer rating change", "Buyer_rating_change"),
    ("Credit limit Id", "Credit_limit_Id"),
    ("Policy currency name", "Policy_currency_name"),
    ("Policy currency code", "Policy_currency_code"),
    ("Credit limit application amount (policy currency)", "Credit_limit_application_amount_policy_currency"),
    ("Total credit limit decision amount (policy currency)", "Total_credit_limit_decision_amount_policy_currency"),
    ("Credit limit decision amount 1 (policy currency) ", "Credit_limit_decision_amount_1_policy_currency"),
    ("Credit limit decision amount 2 (policy currency)", "Credit_limit_decision_amount_2_policy_currency"),
    ("User currency name", "User_currency_name"),
    ("User currency code", "User_currency_code"),
    ("Credit limit application amount (user currency)", "Credit_limit_application_amount_user_currency"),
    ("Total credit limit decision amount (user currency)", "Total_credit_limit_decision_amount_user_currency"),
    ("Credit limit decision amount 1 (user currency) ", "Credit_limit_decision_amount_1_user_currency"),
    ("Credit limit decision amount 2 (user currency)", "Credit_limit_decision_amount_2_user_currency"),
    ("Submitted by", "Submitted_by"),
    ("Application date", "Application_date"),
    ("Decision date", "Decision_date"),
    ("Expiry date amount 1", "Expiry_date_amount_1"),
    ("Expiry date amount 2", "Expiry_date_amount_2"),
    ("Effect from date", "Effect_from_date"),
    ("Withdrawal date", "Withdrawal_date"),
    ("Cancellation date", "Cancellation_date"),
    ("End date", "End_date"),
    ("Decision type", "Decision_type"),
    ("Cover status", "Cover_status"),
    ("Credit limit condition amount 1", "Credit_limit_condition_amount_1"),
    ("Credit limit condition amount 2", "Credit_limit_condition_amount_2"),
    ("Credit limit condition total amount", "Credit_limit_condition_total_amount"),
    ("Future events flag", "Future_events_flag"),
    ("Non payments indicator", "Non_payments_indicator"),
    ("Legal type", "Legal_type"),
    ("Legal type description", "Legal_type_description"),
]
assert len(en_sql) == len(sp) == 57
lines = ["ATRADIUS_COLUMN_MAPPING: Tuple[Tuple[Tuple[str, ...], str], ...] = ("]
for (en, sql), s in zip(en_sql, sp):
    keys = (en, s)
    if en == "Customer Id":
        keys = ("Customer Id", "Customer ID", s)
    lines.append(f'    ({repr(keys)}, "{sql}"),')
lines.append(")")
print("\n".join(lines))
