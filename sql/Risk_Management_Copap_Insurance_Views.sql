/*
  Limit monitoring + unmatched customers — views on Risk_Management_Copap (INSURANCE_REQUESTS_DATABASE).

  Uses COPAP extract tables:
    dbo.CreditInsurance_AIG_Extract
    dbo.CreditInsurance_Atradius_BNC_Extract, dbo.CreditInsurance_Atradius_CIBC_Extract
  Joins dbo.Customer_identification on Copap and Customer_Master on the customer master DB
  (default name [Risk_management] — replace if your Customer_Master / Internal_Limit lives elsewhere).

  Deploy after CreditInsurance_Extract_Tables.sql and Customer_identification.

  App: GET /insurance/api/unmatched-customers-data queries dbo.vw_Unmatched_Customers.
  Limit monitoring uses dbo.sp_LimitMonitoring_ByCopapEntity (see sql/sp_LimitMonitoring_ByCopapEntity.sql).
  dbo.vw_Insurance_Comparison is legacy/grain-different from the proc; do not rely on it for Limit Monitoring UI.
*/

USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* Replace [Risk_management] below if Customer_Master lives on another database. */
DROP VIEW IF EXISTS dbo.vw_Unmatched_Customers;
GO
DROP VIEW IF EXISTS dbo.vw_Insurance_Comparison;
GO

CREATE VIEW dbo.vw_Insurance_Comparison
AS
    SELECT
        ci.CustID AS CustomerID,
        ci.Company_Name AS CustomerName,
        cm.COID AS COID,
        CAST(ISNULL(cm.Internal_Limit, 0) AS DECIMAL(19, 4)) AS Internal_Limit,
        ci.AIG_ID AS AIG_ID,
        ci.Atradius_ID AS Atradius_ID,
        CAST(ISNULL(aig.SumLimit, 0) AS DECIMAL(19, 4)) AS AIG_Limit,
        CAST(ISNULL(atr.SumLimit, 0) AS DECIMAL(19, 4)) AS Atradius_Limit,
        CAST(ISNULL(aig.SumLimit, 0) + ISNULL(atr.SumLimit, 0) AS DECIMAL(19, 4)) AS Total_Insurance_Coverage,
        CAST(
            (ISNULL(aig.SumLimit, 0) + ISNULL(atr.SumLimit, 0)) - ISNULL(cm.Internal_Limit, 0)
            AS DECIMAL(19, 4)
        ) AS Total_Difference,
        CAST(
            CASE
                WHEN EXISTS (
                    SELECT 1
                    FROM dbo.Requests r
                    WHERE r.CustID = ci.CustID
                      AND ISNULL(r.Finalized, N'NO') = N'NO'
                      AND ISNULL(r.Cancelled, 0) = 0
                ) THEN 1
                ELSE 0
            END AS BIT
        ) AS Has_Pending_Request,
        CAST(CASE WHEN ISNULL(aig.SumLimit, 0) > 0 THEN 1 ELSE 0 END AS BIT) AS Has_AIG_Match,
        CAST(CASE WHEN ISNULL(atr.SumLimit, 0) > 0 THEN 1 ELSE 0 END AS BIT) AS Has_Atradius_Match,
        CAST(
            CASE
                WHEN ISNULL(aig.SumLimit, 0) > 0 OR ISNULL(atr.SumLimit, 0) > 0 THEN 1
                ELSE 0
            END AS BIT
        ) AS Has_Any_Insurance_Match
    FROM dbo.Customer_identification ci
    INNER JOIN [Risk_management].dbo.Customer_Master cm
        ON cm.CustomerID = ci.CustID
    OUTER APPLY (
        SELECT SUM(e.Total_limit) AS SumLimit
        FROM dbo.CreditInsurance_AIG_Extract e
        WHERE e.Total_limit IS NOT NULL
          AND e.Total_limit > 0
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
        SELECT SUM(x.Total_credit_limit_decision_amount_policy_currency) AS SumLimit
        FROM (
            SELECT Buyer_Id, Total_credit_limit_decision_amount_policy_currency
            FROM dbo.CreditInsurance_Atradius_BNC_Extract
            WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
              AND Total_credit_limit_decision_amount_policy_currency > 0
            UNION ALL
            SELECT Buyer_Id, Total_credit_limit_decision_amount_policy_currency
            FROM dbo.CreditInsurance_Atradius_CIBC_Extract
            WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
              AND Total_credit_limit_decision_amount_policy_currency > 0
        ) x
        WHERE (
            NULLIF(LTRIM(RTRIM(ci.Atradius_ID)), N'') IS NOT NULL
            AND LTRIM(RTRIM(CAST(ci.Atradius_ID AS NVARCHAR(120)))) = LTRIM(RTRIM(CAST(x.Buyer_Id AS NVARCHAR(120))))
        )
    ) atr
    WHERE ci.AIG_ID IS NOT NULL
       OR ci.Atradius_ID IS NOT NULL
       OR ISNULL(aig.SumLimit, 0) > 0
       OR ISNULL(atr.SumLimit, 0) > 0;
GO

CREATE VIEW dbo.vw_Unmatched_Customers
AS
    /* AIG extract rows with no COPAP identification match (by CID or company name) */
    SELECT
        N'AIG_No_Cietrade' AS Direction,
        N'AIG' AS Source,
        CAST(NULL AS INT) AS CustomerID,
        a.Buyer_Name AS CustomerName,
        CAST(a.Total_limit AS DECIMAL(19, 4)) AS InsuranceLimit,
        a.Currency AS Currency,
        CAST(a.Effective_date AS DATE) AS EffectiveDate,
        CAST(a.Limit_expiry_date AS DATE) AS ExpiryDate,
        a.Policy_number AS PolicyNumber,
        a.Country AS Country,
        a.City AS City,
        a.State_Province AS StateProvince,
        CAST(0 AS DECIMAL(19, 4)) AS InternalLimit,
        N'No COPAP Customer_identification match for this AIG extract row' AS Reason
    FROM dbo.CreditInsurance_AIG_Extract a
    WHERE NOT EXISTS (
        SELECT 1
        FROM dbo.Customer_identification ci
        WHERE (
            NULLIF(LTRIM(RTRIM(ci.AIG_ID)), N'') IS NOT NULL
            AND NULLIF(LTRIM(RTRIM(CAST(a.CID AS NVARCHAR(200)))), N'') IS NOT NULL
            AND LTRIM(RTRIM(ci.AIG_ID)) = LTRIM(RTRIM(CAST(a.CID AS NVARCHAR(200))))
        )
        OR (
            NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
            AND NULLIF(LTRIM(RTRIM(a.Buyer_Name)), N'') IS NOT NULL
            AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(a.Buyer_Name))
        )
    )

    UNION ALL

    /* Atradius BNC + CIBC extract rows with no identification match */
    SELECT
        N'Atradius_No_Cietrade' AS Direction,
        N'Atradius' AS Source,
        CAST(NULL AS INT) AS CustomerID,
        ISNULL(u.Customer_name, u.Buyer_name) AS CustomerName,
        CAST(u.Total_credit_limit_decision_amount_policy_currency AS DECIMAL(19, 4)) AS InsuranceLimit,
        u.Policy_currency_code AS Currency,
        CAST(u.Effect_from_date AS DATE) AS EffectiveDate,
        CAST(u.Expiry_date_amount_1 AS DATE) AS ExpiryDate,
        CAST(u.Credit_limit_Id AS NVARCHAR(120)) AS PolicyNumber,
        u.Buyer_country_name AS Country,
        u.Buyer_city AS City,
        u.Buyer_area AS StateProvince,
        CAST(0 AS DECIMAL(19, 4)) AS InternalLimit,
        N'No COPAP Customer_identification match for this Atradius extract row' AS Reason
    FROM (
        SELECT Customer_name, Buyer_name, Total_credit_limit_decision_amount_policy_currency,
               Policy_currency_code, Effect_from_date, Expiry_date_amount_1, Credit_limit_Id,
               Buyer_country_name, Buyer_city, Buyer_area, Buyer_Id
        FROM dbo.CreditInsurance_Atradius_BNC_Extract
        WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
          AND Total_credit_limit_decision_amount_policy_currency > 0
        UNION ALL
        SELECT Customer_name, Buyer_name, Total_credit_limit_decision_amount_policy_currency,
               Policy_currency_code, Effect_from_date, Expiry_date_amount_1, Credit_limit_Id,
               Buyer_country_name, Buyer_city, Buyer_area, Buyer_Id
        FROM dbo.CreditInsurance_Atradius_CIBC_Extract
        WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
          AND Total_credit_limit_decision_amount_policy_currency > 0
    ) u
    WHERE NOT EXISTS (
        SELECT 1
        FROM dbo.Customer_identification ci
        WHERE NULLIF(LTRIM(RTRIM(ci.Atradius_ID)), N'') IS NOT NULL
          AND LTRIM(RTRIM(CAST(ci.Atradius_ID AS NVARCHAR(120)))) = LTRIM(RTRIM(CAST(u.Buyer_Id AS NVARCHAR(120))))
    )
      AND NOT EXISTS (
        SELECT 1
        FROM dbo.Customer_identification ci
        WHERE NULLIF(LTRIM(RTRIM(ci.Company_Name)), N'') IS NOT NULL
          AND NULLIF(LTRIM(RTRIM(u.Customer_name)), N'') IS NOT NULL
          AND LTRIM(RTRIM(ci.Company_Name)) = LTRIM(RTRIM(u.Customer_name))
      )

    UNION ALL

    /* Cietrade customers (via Customer_Master) with internal limit but no extract match */
    SELECT
        N'Cietrade_No_Insurance' AS Direction,
        N'Cietrade' AS Source,
        ci.CustID AS CustomerID,
        ci.Company_Name AS CustomerName,
        CAST(0 AS DECIMAL(19, 4)) AS InsuranceLimit,
        CAST(NULL AS NVARCHAR(10)) AS Currency,
        CAST(NULL AS DATE) AS EffectiveDate,
        CAST(NULL AS DATE) AS ExpiryDate,
        CAST(NULL AS NVARCHAR(120)) AS PolicyNumber,
        ci.Country AS Country,
        ci.City AS City,
        ci.Province AS StateProvince,
        CAST(ISNULL(cm.Internal_Limit, 0) AS DECIMAL(19, 4)) AS InternalLimit,
        N'Internal limit > 0 but no COPAP AIG/Atradius extract match for this customer' AS Reason
    FROM dbo.Customer_identification ci
    INNER JOIN [Risk_management].dbo.Customer_Master cm ON cm.CustomerID = ci.CustID
    WHERE ISNULL(cm.Internal_Limit, 0) > 0
      AND NOT EXISTS (
        SELECT 1
        FROM dbo.CreditInsurance_AIG_Extract e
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
      )
      AND NOT EXISTS (
        SELECT 1
        FROM (
            SELECT Buyer_Id
            FROM dbo.CreditInsurance_Atradius_BNC_Extract
            WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
              AND Total_credit_limit_decision_amount_policy_currency > 0
            UNION ALL
            SELECT Buyer_Id
            FROM dbo.CreditInsurance_Atradius_CIBC_Extract
            WHERE Total_credit_limit_decision_amount_policy_currency IS NOT NULL
              AND Total_credit_limit_decision_amount_policy_currency > 0
        ) x
        WHERE NULLIF(LTRIM(RTRIM(ci.Atradius_ID)), N'') IS NOT NULL
          AND LTRIM(RTRIM(CAST(ci.Atradius_ID AS NVARCHAR(120)))) = LTRIM(RTRIM(CAST(x.Buyer_Id AS NVARCHAR(120))))
      );
GO
