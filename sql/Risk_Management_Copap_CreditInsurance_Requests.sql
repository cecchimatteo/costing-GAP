/*
  COPAP credit insurance — core tables in Risk_Management_Copap.

  - dbo.CreditInsurance_PolicyType: allowed policy types (editable MERGE / SSMS).
  - dbo.CreditInsurance_CopapEntity: allowed Copap legal entities (editable).
  - dbo.CreditInsurance_PolicyEntityMap: which entities are valid for which policy type
    (many-to-one and one-to-many, e.g. two Coface rows → two entities). Editable.
  - dbo.Requests: one row per (RequestID, InsuranceCompany); Policy_type + Copap_Entity hold display text.

  dbo.Customer_identification is deployed separately: Risk_Management_Copap_Customer_identification.sql

  Deploy on the server where [Risk_Management_Copap] already exists (same DB as LEDGER_DATABASE / Copap maps).
*/

USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---- Policy type reference (COPAP-specific) ---- */
IF OBJECT_ID(N'dbo.CreditInsurance_PolicyType', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_PolicyType (
        PolicyTypeCode      VARCHAR(32)   NOT NULL,
        DisplayName         NVARCHAR(120) NOT NULL,
        SortOrder           INT           NOT NULL CONSTRAINT DF_CreditInsurance_PolicyType_Sort DEFAULT (0),
        IsSyndicatedFacility BIT         NOT NULL CONSTRAINT DF_CreditInsurance_PolicyType_Synd DEFAULT (0),
        /* When 1, app logic may create two insurer rows (e.g. AIG + Allianz) under one facility, like OCI AIG+Atradius */
        Notes               NVARCHAR(500) NULL,
        CONSTRAINT PK_CreditInsurance_PolicyType PRIMARY KEY CLUSTERED (PolicyTypeCode)
    );
END
GO

IF COL_LENGTH(N'dbo.CreditInsurance_PolicyType', N'IsActive') IS NULL
BEGIN
    ALTER TABLE dbo.CreditInsurance_PolicyType
        ADD IsActive BIT NOT NULL CONSTRAINT DF_CreditInsurance_PolicyType_IsActive DEFAULT (1);
END
GO

/* ---- Current COPAP policy-type catalog (maintain via MERGE / direct UPDATE in SSMS) ---- */
MERGE dbo.CreditInsurance_PolicyType AS t
USING (VALUES
    (N'TCU',              N'TCU',                10, 0, NULL, 1),
    (N'ATRADIUS_BNP',     N'Atradius BNP',       20, 0, NULL, 1),
    (N'ATRADIUS_BNC',     N'Atradius BNC',       25, 0, N'CLM extract / BNC program (distinct from BNP catalog).', 1),
    (N'ATRADIUS_CIBC',    N'Atradius CIBC',      30, 0, NULL, 1),
    (N'AIG',              N'AIG',                40, 0, NULL, 1),
    (N'ALLIANZ',          N'Allianz',            50, 0, NULL, 1),
    (N'AIG_ALLIANZ',      N'AIG - Allianz',      55, 1, N'Dual carrier rows in Requests (AIG + Allianz).', 1),
    (N'COFACE',           N'Coface',             60, 0, N'Europe + International via Copap_Entity map.', 1),
    (N'EDC',              N'EDC',                70, 0, NULL, 1)
) AS s (PolicyTypeCode, DisplayName, SortOrder, IsSyndicatedFacility, Notes, IsActive)
ON t.PolicyTypeCode = s.PolicyTypeCode
WHEN MATCHED THEN UPDATE SET
    DisplayName = s.DisplayName,
    SortOrder = s.SortOrder,
    IsSyndicatedFacility = s.IsSyndicatedFacility,
    Notes = s.Notes,
    IsActive = s.IsActive
WHEN NOT MATCHED THEN INSERT (PolicyTypeCode, DisplayName, SortOrder, IsSyndicatedFacility, Notes, IsActive)
VALUES (s.PolicyTypeCode, s.DisplayName, s.SortOrder, s.IsSyndicatedFacility, s.Notes, s.IsActive);
GO

/* Soft-retire legacy reference codes replaced by this catalog (optional; adjust as needed) */
UPDATE dbo.CreditInsurance_PolicyType
SET IsActive = 0
WHERE PolicyTypeCode IN (N'AIG_ALLIANZ_SYND', N'ATRADIUS');
GO

/* ---- Copap entities (editable list) ---- */
IF OBJECT_ID(N'dbo.CreditInsurance_CopapEntity', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_CopapEntity (
        CopapEntityCode VARCHAR(32)    NOT NULL,
        DisplayName     NVARCHAR(200)  NOT NULL,
        SortOrder       INT            NOT NULL CONSTRAINT DF_CreditInsurance_CopapEntity_Sort DEFAULT (0),
        IsActive        BIT            NOT NULL CONSTRAINT DF_CreditInsurance_CopapEntity_Active DEFAULT (1),
        Notes           NVARCHAR(500)  NULL,
        CONSTRAINT PK_CreditInsurance_CopapEntity PRIMARY KEY CLUSTERED (CopapEntityCode)
    );
END
GO

MERGE dbo.CreditInsurance_CopapEntity AS t
USING (VALUES
    (N'SIGMA_TFI',      N'Sigma Trade Finance Inc.',  10, 1, NULL),
    (N'COPAP_USA',      N'Copap USA Inc.',            20, 1, NULL),
    (N'COPAP_TRADING',  N'Copap Trading Inc.',        30, 1, NULL),
    (N'COPAP_INTL',     N'Copap International Inc.',40, 1, NULL),
    (N'COPAP_INC',      N'Copap Inc.',                50, 1, NULL),
    (N'COPAP_EUROPE',   N'Copap Europe S.A.S.',       60, 1, NULL)
) AS s (CopapEntityCode, DisplayName, SortOrder, IsActive, Notes)
ON t.CopapEntityCode = s.CopapEntityCode
WHEN MATCHED THEN UPDATE SET
    DisplayName = s.DisplayName,
    SortOrder = s.SortOrder,
    IsActive = s.IsActive,
    Notes = s.Notes
WHEN NOT MATCHED THEN INSERT (CopapEntityCode, DisplayName, SortOrder, IsActive, Notes)
VALUES (s.CopapEntityCode, s.DisplayName, s.SortOrder, s.IsActive, s.Notes);
GO

/* ---- Policy type ↔ Copap entity (many rows per policy type allowed, e.g. Coface) ---- */
IF OBJECT_ID(N'dbo.CreditInsurance_PolicyEntityMap', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_PolicyEntityMap (
        PolicyTypeCode  VARCHAR(32)   NOT NULL,
        CopapEntityCode VARCHAR(32)   NOT NULL,
        SortOrder       INT           NOT NULL CONSTRAINT DF_CreditInsurance_PolicyEntityMap_Sort DEFAULT (0),
        Notes           NVARCHAR(500) NULL,
        CONSTRAINT PK_CreditInsurance_PolicyEntityMap PRIMARY KEY CLUSTERED (PolicyTypeCode, CopapEntityCode),
        CONSTRAINT FK_CreditInsurance_PolicyEntityMap_Policy
            FOREIGN KEY (PolicyTypeCode) REFERENCES dbo.CreditInsurance_PolicyType (PolicyTypeCode),
        CONSTRAINT FK_CreditInsurance_PolicyEntityMap_Entity
            FOREIGN KEY (CopapEntityCode) REFERENCES dbo.CreditInsurance_CopapEntity (CopapEntityCode)
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_PolicyEntityMap_Entity
        ON dbo.CreditInsurance_PolicyEntityMap (CopapEntityCode);
END
GO

MERGE dbo.CreditInsurance_PolicyEntityMap AS t
USING (VALUES
    (N'TCU',           N'COPAP_USA',      10, NULL),
    (N'ATRADIUS_BNP',  N'SIGMA_TFI',     10, NULL),
    (N'ATRADIUS_BNC',  N'SIGMA_TFI',     10, NULL),
    (N'ATRADIUS_CIBC', N'SIGMA_TFI',     10, NULL),
    (N'AIG_ALLIANZ',   N'COPAP_TRADING', 10, NULL),
    (N'COFACE',        N'COPAP_EUROPE',  10, NULL),
    (N'COFACE',        N'COPAP_INTL',    20, NULL),
    (N'EDC',           N'COPAP_INC',     10, NULL)
) AS s (PolicyTypeCode, CopapEntityCode, SortOrder, Notes)
ON t.PolicyTypeCode = s.PolicyTypeCode AND t.CopapEntityCode = s.CopapEntityCode
WHEN MATCHED THEN UPDATE SET
    SortOrder = s.SortOrder,
    Notes = s.Notes
WHEN NOT MATCHED THEN INSERT (PolicyTypeCode, CopapEntityCode, SortOrder, Notes)
VALUES (s.PolicyTypeCode, s.CopapEntityCode, s.SortOrder, s.Notes);
GO

/* ---- Requests (aligned with app/routes/insurance.py get_requests / updates) ---- */
IF OBJECT_ID(N'dbo.Requests', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Requests (
        RequestID            NVARCHAR(40)   NOT NULL,
        CompanyName          NVARCHAR(500)  NOT NULL,
        DateRequested        DATE           NOT NULL,
        RequestedAmount      DECIMAL(19, 4) NOT NULL,
        ApprovedAmount       DECIMAL(19, 4) NULL,
        Finalized            NVARCHAR(10)   NOT NULL CONSTRAINT DF_Requests_Finalized DEFAULT (N'NO'),
        ClosedStatus         NVARCHAR(80)   NULL,
        DateAnswered         DATETIME2(0)   NULL,
        FinalAmount          DECIMAL(19, 4) NULL,
        TotalCoverage        DECIMAL(19, 4) NULL,
        CustID               INT            NULL,
        File_Path            NVARCHAR(MAX)  NULL,
        Comment              NVARCHAR(MAX)  NULL,
        InsuranceCompany     NVARCHAR(120)  NOT NULL,
        RequestStatus        NVARCHAR(120)  NULL,
        FinalStatus          NVARCHAR(120)  NULL,
        SelfCancellation     INT            NULL CONSTRAINT DF_Requests_SelfCancellation DEFAULT (0),
        Cancelled            BIT            NOT NULL CONSTRAINT DF_Requests_Cancelled DEFAULT (0),
        CancellationDate     DATE           NULL,
        CancellationReason   NVARCHAR(500)  NULL,
        Policy_type          NVARCHAR(120)  NULL,
        /* COPAP legal entity / company behind the request (CSV column "Copap Entity"); not a policy-type code */
        Copap_Entity         NVARCHAR(300)  NULL,
        Requester            NVARCHAR(200)  NULL,
        CONSTRAINT PK_Requests PRIMARY KEY CLUSTERED (RequestID, InsuranceCompany)
    );

    CREATE NONCLUSTERED INDEX IX_Requests_CustID
        ON dbo.Requests (CustID)
        WHERE CustID IS NOT NULL;

    CREATE NONCLUSTERED INDEX IX_Requests_DateRequested
        ON dbo.Requests (DateRequested DESC);

    CREATE NONCLUSTERED INDEX IX_Requests_CompanyName
        ON dbo.Requests (CompanyName);
END
GO

/*
  Migrate existing dbo.Requests: drop PolicyTypeCode + FK; use Copap_Entity for COPAP entity text.
  CreditInsurance_PolicyType remains as optional reference data (no FK from Requests).
*/
IF OBJECT_ID(N'dbo.Requests', N'U') IS NOT NULL
BEGIN
    IF EXISTS (
        SELECT 1
        FROM sys.foreign_keys fk
        WHERE fk.parent_object_id = OBJECT_ID(N'dbo.Requests')
          AND fk.name = N'FK_Requests_PolicyType'
    )
        ALTER TABLE dbo.Requests DROP CONSTRAINT FK_Requests_PolicyType;

    IF COL_LENGTH(N'dbo.Requests', N'PolicyTypeCode') IS NOT NULL
    BEGIN
        IF COL_LENGTH(N'dbo.Requests', N'Copap_Entity') IS NULL
            ALTER TABLE dbo.Requests ADD Copap_Entity NVARCHAR(300) NULL;
        ALTER TABLE dbo.Requests DROP COLUMN PolicyTypeCode;
    END
    ELSE IF COL_LENGTH(N'dbo.Requests', N'Copap_Entity') IS NULL
        ALTER TABLE dbo.Requests ADD Copap_Entity NVARCHAR(300) NULL;

    IF COL_LENGTH(N'dbo.Requests', N'Requester') IS NULL
        ALTER TABLE dbo.Requests ADD Requester NVARCHAR(200) NULL;
END
GO

/*
  Suggested InsuranceCompany values for COPAP (varchar column; enforce in app or add CHECK later):
    Coface, Atradius, EDC, TCU, AIG, Allianz
  For AIG-Allianz (Syndicated), mirror OCI: two rows per RequestID (InsuranceCompany = N'AIG' and N'Allianz')
  or a single row if you later change the UI — keep consistent with application INSERT logic.
*/
