/*
  Credit Limit Management — insurance Excel extracts (COPAP ledger DB only).

  One live snapshot per (CopapEntityCode × InsurerCode). Each import deletes all prior
  batches for that pair (FK CASCADE removes detail rows) then inserts the new ExtractDate
  batch. Re-import with a different date no longer leaves old rows (which made SUM limits additive).
  Coface: two detail tables — Copap Europe vs Copap International (same 57-column layout as the extract; InsurerCode COFACE_EUROPE / COFACE_INTERNATIONAL).

  Run this script against the COPAP database (Config.INSURANCE_REQUESTS_DATABASE /
  e.g. Risk_Management_Copap). Do not run on the legacy customer / AIG extract DB.

  After this, deploy sql/Risk_Management_Copap_Insurance_Views.sql for Limit Monitoring /
  Unmatched Customers (vw_Insurance_Comparison, vw_Unmatched_Customers).

  Objects:
    dbo.CreditInsurance_Extract_Batch
    dbo.Insurance_Import_History
    dbo.CreditInsurance_AIG_Extract
    dbo.CreditInsurance_Allianz_Extract (typed CLM layout)
    dbo.CreditInsurance_Atradius_BNC_Extract
    dbo.CreditInsurance_Atradius_CIBC_Extract
    dbo.CreditInsurance_Coface_Europe_Extract
    dbo.CreditInsurance_Coface_International_Extract
    dbo.CreditInsurance_EDC_Extract (12 typed columns, .xls header row 4; no RowJson)
  dbo.CreditInsurance_TCU_Extract (typed layout; match Customer_identification.TCU_ID / Company_Name)
*/

/* Remove legacy generic row table if present (replaced by per-insurer tables). */
IF OBJECT_ID(N'dbo.CreditInsurance_Extract_Row', N'U') IS NOT NULL
    DROP TABLE dbo.CreditInsurance_Extract_Row;
GO

IF OBJECT_ID(N'dbo.CreditInsurance_Extract_Batch', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_Extract_Batch (
        BatchId            INT            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        CopapEntityCode    NVARCHAR(200)  NOT NULL,
        InsurerCode        NVARCHAR(40)   NOT NULL,
        ExtractDate        DATE           NOT NULL,
        OriginalFileName   NVARCHAR(500)  NULL,
        FilePath           NVARCHAR(2000) NULL,
        FileExtension      NVARCHAR(12)   NULL,
        ImportedAt         DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        ImportedBy         NVARCHAR(200)  NULL,
        SourceRowCount     INT            NULL,
        RowsLoaded         INT            NULL,
        Status             NVARCHAR(40)   NOT NULL DEFAULT N'OK',
        ErrorMessage       NVARCHAR(2000) NULL
    );
END
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'IX_CreditInsurance_Extract_Batch_Lookup' AND object_id = OBJECT_ID(N'dbo.CreditInsurance_Extract_Batch'))
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_Extract_Batch_Lookup
        ON dbo.CreditInsurance_Extract_Batch (CopapEntityCode, InsurerCode, ExtractDate, ImportedAt DESC);
GO

IF NOT EXISTS (SELECT 1 FROM sys.indexes WHERE name = N'UQ_CreditInsurance_Extract_Batch_Current' AND object_id = OBJECT_ID(N'dbo.CreditInsurance_Extract_Batch'))
    CREATE UNIQUE NONCLUSTERED INDEX UQ_CreditInsurance_Extract_Batch_Current
        ON dbo.CreditInsurance_Extract_Batch (CopapEntityCode, InsurerCode, ExtractDate);
GO

/* Import audit log (COPAP only — not Risk_management) */
IF OBJECT_ID(N'dbo.Insurance_Import_History', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Insurance_Import_History (
        HistoryId            INT            NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        Import_Date          DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        Insurance_Provider   NVARCHAR(200)  NOT NULL,
        Status               NVARCHAR(40)   NOT NULL,
        Records_Processed    INT            NULL,
        Records_Imported     INT            NULL,
        Extract_Date         DATE           NULL,
        File_Path            NVARCHAR(2000) NULL,
        Copap_Entity         NVARCHAR(200)  NULL,
        Insurer_Code         NVARCHAR(40)   NULL,
        ExtractBatchId       INT            NULL /* dbo.CreditInsurance_Extract_Batch.BatchId for CLM uploads; no FK */
    );
    CREATE NONCLUSTERED INDEX IX_Insurance_Import_History_ImportDate
        ON dbo.Insurance_Import_History (Import_Date DESC);
END
GO

IF OBJECT_ID(N'dbo.Insurance_Import_History', N'U') IS NOT NULL
BEGIN
    IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Insurance_Import_History', N'U') AND name = N'Copap_Entity')
        ALTER TABLE dbo.Insurance_Import_History ADD Copap_Entity NVARCHAR(200) NULL;
    IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Insurance_Import_History', N'U') AND name = N'Insurer_Code')
        ALTER TABLE dbo.Insurance_Import_History ADD Insurer_Code NVARCHAR(40) NULL;
    IF NOT EXISTS (SELECT 1 FROM sys.columns WHERE object_id = OBJECT_ID(N'dbo.Insurance_Import_History', N'U') AND name = N'ExtractBatchId')
        ALTER TABLE dbo.Insurance_Import_History ADD ExtractBatchId INT NULL;
END
GO

/* -------- AIG (typed layout aligned with legacy AIG extract columns) -------- */
IF OBJECT_ID(N'dbo.CreditInsurance_AIG_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_AIG_Extract (
        ExtractRowId         BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId              INT            NOT NULL,
        CopapEntityCode      NVARCHAR(200)  NOT NULL,
        ExtractDate          DATE           NOT NULL,
        SourceRow            INT            NOT NULL,
        Import_Date          DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        File_Path            NVARCHAR(2000) NULL,
        Buyer_Name           NVARCHAR(500)  NULL,
        Policy_number        NVARCHAR(200)  NULL,
        Total_limit          DECIMAL(19, 4) NULL,
        Currency             NVARCHAR(20)   NULL,
        Effective_date       DATE           NULL,
        Limit_expiry_date    DATE           NULL,
        Add_cov_expiry_date  DATE           NULL,
        National_ID          NVARCHAR(200)  NULL,
        DUNS_number          NVARCHAR(100)  NULL,
        Buyer_ref            NVARCHAR(200)  NULL,
        CID                  NVARCHAR(100)  NULL,
        Zip_code             NVARCHAR(50)   NULL,
        City                 NVARCHAR(200)  NULL,
        State_Province       NVARCHAR(200)  NULL,
        Country              NVARCHAR(200)  NULL,
        Limit                DECIMAL(19, 4) NULL,
        Additional_cover     NVARCHAR(500)  NULL,
        Insured_Percent      DECIMAL(9, 4)  NULL,
        Buyer_deductible     DECIMAL(19, 4) NULL,
        Payment_terms_days   INT            NULL,
        Special_conditions   NVARCHAR(MAX)  NULL,
        Reason               NVARCHAR(500)  NULL,
        Comment              NVARCHAR(MAX)  NULL,
        Primary_Limit        DECIMAL(19, 4) NULL,
        Broker               NVARCHAR(500)  NULL,
        Insured              NVARCHAR(500)  NULL,
        Request_date         DATE           NULL,
        Request_amount       DECIMAL(19, 4) NULL,
        Request_currency     NVARCHAR(20)   NULL,
        Created_At           DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        Created_By           NVARCHAR(200)  NULL,
        CONSTRAINT FK_CreditInsurance_AIG_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_AIG_Extract_Lookup
        ON dbo.CreditInsurance_AIG_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

/* -------- Atradius-style (BNC / CIBC — same column model, separate tables) -------- */
IF OBJECT_ID(N'dbo.CreditInsurance_Atradius_BNC_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_Atradius_BNC_Extract (
        ExtractRowId                                           BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId                                                INT            NOT NULL,
        CopapEntityCode                                        NVARCHAR(200)  NOT NULL,
        ExtractDate                                            DATE           NOT NULL,
        SourceRow                                              INT            NOT NULL,
        File_Path                                              NVARCHAR(2000) NULL,
        Import_Date                                            DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        Customer_Id                                            NVARCHAR(100)  NULL,
        Legacy_policy_Id                                       NVARCHAR(200)  NULL,
        Customer_name                                          NVARCHAR(500)  NULL,
        Customer_reference                                     NVARCHAR(500)  NULL,
        Buyer_Id                                               NVARCHAR(100)  NULL,
        Buyer_name                                             NVARCHAR(500)  NULL,
        Buyer_address                                          NVARCHAR(2000) NULL,
        Buyer_city                                             NVARCHAR(200)  NULL,
        Buyer_postcode                                         NVARCHAR(50)   NULL,
        Buyer_area                                             NVARCHAR(200)  NULL,
        Buyer_country_name                                     NVARCHAR(200)  NULL,
        Buyer_country_code                                     NVARCHAR(20)   NULL,
        National_reg_number                                    NVARCHAR(200)  NULL,
        Buyer_VAT_number                                       NVARCHAR(100)  NULL,
        Dun_and_Bradstreet                                     NVARCHAR(100)  NULL,
        Credit_reform                                          NVARCHAR(200)  NULL,
        Teikoku                                                NVARCHAR(200)  NULL,
        Fiscal_code                                            NVARCHAR(100)  NULL,
        Trade_sector                                           NVARCHAR(200)  NULL,
        Trade_sector_description                               NVARCHAR(MAX)  NULL,
        Current_buyer_rating                                   NVARCHAR(100)  NULL,
        Current_buyer_rating_class                             NVARCHAR(100)  NULL,
        Current_buyer_rating_date                              DATE           NULL,
        Previous_buyer_rating                                  NVARCHAR(100)  NULL,
        Previous_buyer_class                                   NVARCHAR(100)  NULL,
        Buyer_rating_change                                    NVARCHAR(200)  NULL,
        Credit_limit_Id                                        NVARCHAR(100)  NULL,
        Policy_currency_name                                   NVARCHAR(100)  NULL,
        Policy_currency_code                                   NVARCHAR(20)   NULL,
        Credit_limit_application_amount_policy_currency      DECIMAL(19, 4) NULL,
        Total_credit_limit_decision_amount_policy_currency     DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_1_policy_currency         DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_2_policy_currency         DECIMAL(19, 4) NULL,
        User_currency_name                                     NVARCHAR(100)  NULL,
        User_currency_code                                     NVARCHAR(20)   NULL,
        Credit_limit_application_amount_user_currency          DECIMAL(19, 4) NULL,
        Total_credit_limit_decision_amount_user_currency       DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_1_user_currency           DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_2_user_currency           DECIMAL(19, 4) NULL,
        Submitted_by                                           NVARCHAR(200)  NULL,
        Application_date                                       DATE           NULL,
        Decision_date                                          DATE           NULL,
        Expiry_date_amount_1                                   DATE           NULL,
        Expiry_date_amount_2                                   DATE           NULL,
        Effect_from_date                                       DATE           NULL,
        Withdrawal_date                                        DATE           NULL,
        Cancellation_date                                      DATE           NULL,
        End_date                                               DATE           NULL,
        Decision_type                                          NVARCHAR(200)  NULL,
        Cover_status                                           NVARCHAR(200)  NULL,
        Credit_limit_condition_amount_1                        DECIMAL(19, 4) NULL,
        Credit_limit_condition_amount_2                        DECIMAL(19, 4) NULL,
        Credit_limit_condition_total_amount                    DECIMAL(19, 4) NULL,
        Future_events_flag                                     NVARCHAR(50)   NULL,
        Non_payments_indicator                                 NVARCHAR(50)   NULL,
        Legal_type                                             NVARCHAR(200)  NULL,
        Legal_type_description                                 NVARCHAR(MAX)  NULL,
        CONSTRAINT FK_CreditInsurance_Atradius_BNC_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_Atradius_BNC_Extract_Lookup
        ON dbo.CreditInsurance_Atradius_BNC_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

IF OBJECT_ID(N'dbo.CreditInsurance_Atradius_CIBC_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_Atradius_CIBC_Extract (
        ExtractRowId                                           BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId                                                INT            NOT NULL,
        CopapEntityCode                                        NVARCHAR(200)  NOT NULL,
        ExtractDate                                            DATE           NOT NULL,
        SourceRow                                              INT            NOT NULL,
        File_Path                                              NVARCHAR(2000) NULL,
        Import_Date                                            DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        Customer_Id                                            NVARCHAR(100)  NULL,
        Legacy_policy_Id                                       NVARCHAR(200)  NULL,
        Customer_name                                          NVARCHAR(500)  NULL,
        Customer_reference                                     NVARCHAR(500)  NULL,
        Buyer_Id                                               NVARCHAR(100)  NULL,
        Buyer_name                                             NVARCHAR(500)  NULL,
        Buyer_address                                          NVARCHAR(2000) NULL,
        Buyer_city                                             NVARCHAR(200)  NULL,
        Buyer_postcode                                         NVARCHAR(50)   NULL,
        Buyer_area                                             NVARCHAR(200)  NULL,
        Buyer_country_name                                     NVARCHAR(200)  NULL,
        Buyer_country_code                                     NVARCHAR(20)   NULL,
        National_reg_number                                    NVARCHAR(200)  NULL,
        Buyer_VAT_number                                       NVARCHAR(100)  NULL,
        Dun_and_Bradstreet                                     NVARCHAR(100)  NULL,
        Credit_reform                                          NVARCHAR(200)  NULL,
        Teikoku                                                NVARCHAR(200)  NULL,
        Fiscal_code                                            NVARCHAR(100)  NULL,
        Trade_sector                                           NVARCHAR(200)  NULL,
        Trade_sector_description                               NVARCHAR(MAX)  NULL,
        Current_buyer_rating                                   NVARCHAR(100)  NULL,
        Current_buyer_rating_class                             NVARCHAR(100)  NULL,
        Current_buyer_rating_date                              DATE           NULL,
        Previous_buyer_rating                                  NVARCHAR(100)  NULL,
        Previous_buyer_class                                   NVARCHAR(100)  NULL,
        Buyer_rating_change                                    NVARCHAR(200)  NULL,
        Credit_limit_Id                                        NVARCHAR(100)  NULL,
        Policy_currency_name                                   NVARCHAR(100)  NULL,
        Policy_currency_code                                   NVARCHAR(20)   NULL,
        Credit_limit_application_amount_policy_currency      DECIMAL(19, 4) NULL,
        Total_credit_limit_decision_amount_policy_currency     DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_1_policy_currency         DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_2_policy_currency         DECIMAL(19, 4) NULL,
        User_currency_name                                     NVARCHAR(100)  NULL,
        User_currency_code                                     NVARCHAR(20)   NULL,
        Credit_limit_application_amount_user_currency          DECIMAL(19, 4) NULL,
        Total_credit_limit_decision_amount_user_currency       DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_1_user_currency           DECIMAL(19, 4) NULL,
        Credit_limit_decision_amount_2_user_currency           DECIMAL(19, 4) NULL,
        Submitted_by                                           NVARCHAR(200)  NULL,
        Application_date                                       DATE           NULL,
        Decision_date                                          DATE           NULL,
        Expiry_date_amount_1                                   DATE           NULL,
        Expiry_date_amount_2                                   DATE           NULL,
        Effect_from_date                                       DATE           NULL,
        Withdrawal_date                                        DATE           NULL,
        Cancellation_date                                      DATE           NULL,
        End_date                                               DATE           NULL,
        Decision_type                                          NVARCHAR(200)  NULL,
        Cover_status                                           NVARCHAR(200)  NULL,
        Credit_limit_condition_amount_1                        DECIMAL(19, 4) NULL,
        Credit_limit_condition_amount_2                        DECIMAL(19, 4) NULL,
        Credit_limit_condition_total_amount                    DECIMAL(19, 4) NULL,
        Future_events_flag                                     NVARCHAR(50)   NULL,
        Non_payments_indicator                                 NVARCHAR(50)   NULL,
        Legal_type                                             NVARCHAR(200)  NULL,
        Legal_type_description                                 NVARCHAR(MAX)  NULL,
        CONSTRAINT FK_CreditInsurance_Atradius_CIBC_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_Atradius_CIBC_Extract_Lookup
        ON dbo.CreditInsurance_Atradius_CIBC_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

/* -------- Allianz (typed columns — CLM export layout; RowJson optional audit). EDC: typed table below. -------- */
IF OBJECT_ID(N'dbo.CreditInsurance_Allianz_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_Allianz_Extract (
        ExtractRowId                              BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId                                   INT            NOT NULL,
        CopapEntityCode                           NVARCHAR(200)  NOT NULL,
        ExtractDate                               DATE           NOT NULL,
        SourceRow                                 INT            NOT NULL,
        File_Path                                 NVARCHAR(2000) NULL,
        Import_Date                               DATETIME2(0)   NULL,
        BuyerName                                 NVARCHAR(500)  NULL,
        PolicyRef                                 NVARCHAR(500)  NULL,
        NationalId                                NVARCHAR(200)  NULL,
        LimitAmount                               DECIMAL(19, 4) NULL,
        CurrencyCode                              NVARCHAR(20)   NULL,
        Country                                   NVARCHAR(200)  NULL,
        Num                                       BIGINT         NULL,
        Cover_id                                  NVARCHAR(120)  NULL,
        Primary_policy_number                     NVARCHAR(120)  NULL,
        Primary_policy_extension_number           NVARCHAR(80)   NULL,
        Credit_limit_type                         NVARCHAR(200)  NULL,
        Policy_name                               NVARCHAR(500)  NULL,
        EH_ID                                     BIGINT         NULL,
        Company_name                              NVARCHAR(500)  NULL,
        Customer_reference                        NVARCHAR(500)  NULL,
        Grade                                     INT            NULL,
        Grade_last_review_date                    DATE           NULL,
        Credit_limit_status                       NVARCHAR(200)  NULL,
        Decision_date                             DATE           NULL,
        Start_date                                DATE           NULL,
        Credit_limit_amount                       DECIMAL(19, 4) NULL,
        Credit_limit_currency                     NVARCHAR(20)   NULL,
        Decision                                  NVARCHAR(500)  NULL,
        Reason_for_decision                       NVARCHAR(MAX)  NULL,
        External_narratives                       NVARCHAR(MAX)  NULL,
        Underwriter_comment                       NVARCHAR(MAX)  NULL,
        Specific_insured_percentage               DECIMAL(9, 4)  NULL,
        Specific_payment_terms_days               INT            NULL,
        Delayed_effect_date                       DATE           NULL,
        Credit_limit_expiry_date                  DATE           NULL,
        Temporary_increase_amount                 DECIMAL(19, 4) NULL,
        Temporary_increase_currency               NVARCHAR(20)   NULL,
        Temporary_increase_expiry_date            DATE           NULL,
        Temporary_increase_insured_percentage     DECIMAL(9, 4)  NULL,
        Temporary_increase_payment_terms_days     INT            NULL,
        Request_date                              DATE           NULL,
        Requested_amount                          DECIMAL(19, 4) NULL,
        Requested_currency                        NVARCHAR(20)   NULL,
        Requested_payment_terms                   NVARCHAR(200)  NULL,
        Requested_expiry_date                     DATE           NULL,
        Temporary_increase_amount_requested       DECIMAL(19, 4) NULL,
        Temporary_increase_expiry_date_requested  DATE           NULL,
        Request_ID                                NVARCHAR(120)  NULL,
        Limit_endorsement_number                  BIGINT         NULL,
        Request_time                              NVARCHAR(200)  NULL,
        Response_time                             NVARCHAR(200)  NULL,
        Made_by                                   NVARCHAR(200)  NULL,
        Temporary_increase_start_date             DATE           NULL,
        Identifier_type                           NVARCHAR(120)  NULL,
        Identifier                                NVARCHAR(200)  NULL,
        Status_of_the_company                     NVARCHAR(500)  NULL,
        Street_name                               NVARCHAR(500)  NULL,
        Postcode                                  NVARCHAR(50)   NULL,
        City                                      NVARCHAR(200)  NULL,
        State_region_country                      NVARCHAR(200)  NULL,
        Buyer_country                             NVARCHAR(200)  NULL,
        Special_conditions                        NVARCHAR(MAX)  NULL,
        Permanent_other_terms_1                   NVARCHAR(MAX)  NULL,
        Permanent_other_terms_2                   NVARCHAR(MAX)  NULL,
        Permanent_other_terms_3                   NVARCHAR(MAX)  NULL,
        Permanent_other_terms_4                   NVARCHAR(MAX)  NULL,
        Temp_other_terms                          NVARCHAR(MAX)  NULL,
        Extraction_date                           DATE           NULL,
        Proactive_alert                           NVARCHAR(500)  NULL,
        Proactive_alert_date                      DATE           NULL,
        Cover_group_role                          NVARCHAR(200)  NULL,
        Cover_group_ID                            NVARCHAR(120)  NULL,
        Grade_cover                               NVARCHAR(200)  NULL,
        RowJson                                   NVARCHAR(MAX)  NULL,
        CONSTRAINT FK_CreditInsurance_Allianz_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_Allianz_Extract_Lookup
        ON dbo.CreditInsurance_Allianz_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

/* Upgrade existing Allianz extract table (add typed columns + file metadata). */
IF OBJECT_ID(N'dbo.CreditInsurance_Allianz_Extract', N'U') IS NOT NULL
BEGIN
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'File_Path') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD File_Path NVARCHAR(2000) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Import_Date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Import_Date DATETIME2(0) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Num') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Num BIGINT NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Cover_id') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Cover_id NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Primary_policy_number') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Primary_policy_number NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Primary_policy_extension_number') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Primary_policy_extension_number NVARCHAR(80) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Credit_limit_type') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Credit_limit_type NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Policy_name') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Policy_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'EH_ID') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD EH_ID BIGINT NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Company_name') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Company_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Customer_reference') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Customer_reference NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Grade') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Grade INT NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Grade_last_review_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Grade_last_review_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Credit_limit_status') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Credit_limit_status NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Decision_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Decision_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Start_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Start_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Credit_limit_amount') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Credit_limit_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Credit_limit_currency') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Credit_limit_currency NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Decision') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Decision NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Reason_for_decision') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Reason_for_decision NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'External_narratives') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD External_narratives NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Underwriter_comment') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Underwriter_comment NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Specific_insured_percentage') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Specific_insured_percentage DECIMAL(9, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Specific_payment_terms_days') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Specific_payment_terms_days INT NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Delayed_effect_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Delayed_effect_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Credit_limit_expiry_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Credit_limit_expiry_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_amount') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_currency') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_currency NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_expiry_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_expiry_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_insured_percentage') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_insured_percentage DECIMAL(9, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_payment_terms_days') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_payment_terms_days INT NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Request_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Request_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Requested_amount') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Requested_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Requested_currency') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Requested_currency NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Requested_payment_terms') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Requested_payment_terms NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Requested_expiry_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Requested_expiry_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_amount_requested') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_amount_requested DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_expiry_date_requested') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_expiry_date_requested DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Request_ID') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Request_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Limit_endorsement_number') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Limit_endorsement_number BIGINT NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Request_time') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Request_time NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Response_time') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Response_time NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Made_by') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Made_by NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temporary_increase_start_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temporary_increase_start_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Identifier_type') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Identifier_type NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Identifier') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Identifier NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Status_of_the_company') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Status_of_the_company NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Street_name') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Street_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Postcode') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Postcode NVARCHAR(50) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'City') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD City NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'State_region_country') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD State_region_country NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Buyer_country') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Buyer_country NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Special_conditions') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Special_conditions NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Permanent_other_terms_1') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Permanent_other_terms_1 NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Permanent_other_terms_2') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Permanent_other_terms_2 NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Permanent_other_terms_3') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Permanent_other_terms_3 NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Permanent_other_terms_4') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Permanent_other_terms_4 NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Temp_other_terms') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Temp_other_terms NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Extraction_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Extraction_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Proactive_alert') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Proactive_alert NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Proactive_alert_date') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Proactive_alert_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Cover_group_role') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Cover_group_role NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Cover_group_ID') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Cover_group_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'Grade_cover') IS NULL
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ADD Grade_cover NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Allianz_Extract', N'CurrencyCode') IS NOT NULL
      AND (SELECT CHARACTER_MAXIMUM_LENGTH FROM INFORMATION_SCHEMA.COLUMNS
           WHERE TABLE_SCHEMA = N'dbo' AND TABLE_NAME = N'CreditInsurance_Allianz_Extract' AND COLUMN_NAME = N'CurrencyCode') = 10
        ALTER TABLE dbo.CreditInsurance_Allianz_Extract ALTER COLUMN CurrencyCode NVARCHAR(20) NULL;
END
GO

/*
  Coface — Europe / International: one row per Excel row, columns aligned with Coface export
  (sample: Coface 2026-04-23.xlsx — 57 data columns). Same layout for both: no RowJson;
  Decision_1–3 as NVARCHAR(500); Easy_No NVARCHAR(120).
*/
IF OBJECT_ID(N'dbo.CreditInsurance_Coface_Europe_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_Coface_Europe_Extract (
        ExtractRowId                       BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId                            INT            NOT NULL,
        CopapEntityCode                    NVARCHAR(200)  NOT NULL,
        ExtractDate                        DATE           NOT NULL,
        SourceRow                          INT            NOT NULL,
        File_Path                          NVARCHAR(2000) NULL,
        Import_Date                        DATETIME2(0)   NULL,
        Company_name                       NVARCHAR(500)  NULL,
        International_business_name        NVARCHAR(500)  NULL,
        Easy_No                            NVARCHAR(120)  NULL,
        Address                            NVARCHAR(2000) NULL,
        Town                               NVARCHAR(200)  NULL,
        Local_town                         NVARCHAR(200)  NULL,
        Postcode                           NVARCHAR(50)   NULL,
        State_County                       NVARCHAR(200)  NULL,
        Country_name                       NVARCHAR(200)  NULL,
        Country_code                       NVARCHAR(20)   NULL,
        Phone                              NVARCHAR(100)  NULL,
        Buyer_No                           NVARCHAR(80)   NULL,
        Legal_identifier_type_1            NVARCHAR(200)  NULL,
        Legal_identifier_value_1           NVARCHAR(500)  NULL,
        Legal_identifier_type_2            NVARCHAR(200)  NULL,
        Legal_identifier_value_2           NVARCHAR(500)  NULL,
        Legal_identifier_type_3            NVARCHAR(200)  NULL,
        Legal_identifier_value_3           NVARCHAR(500)  NULL,
        Product                            NVARCHAR(300)  NULL,
        User_ID                            NVARCHAR(120)  NULL,
        Contract_number                    NVARCHAR(120)  NULL,
        Contract_type                      NVARCHAR(200)  NULL,
        Policyholder                       NVARCHAR(500)  NULL,
        Rating_notation                    NVARCHAR(200)  NULL,
        Request_date                       DATE           NULL,
        Customers_debtor_reference         NVARCHAR(200)  NULL,
        Amount_asked                       DECIMAL(19, 4) NULL,
        Currency_amount_asked              NVARCHAR(20)   NULL,
        Minimum_shipment_amount            DECIMAL(19, 4) NULL,
        Minimum_shipment_currency          NVARCHAR(20)   NULL,
        Mode_of_payment                    NVARCHAR(200)  NULL,
        Decision_date                      DATE           NULL,
        Decision_status                    NVARCHAR(200)  NULL,
        Decision_type                      NVARCHAR(200)  NULL,
        Decision_1                         NVARCHAR(500)  NULL,
        Decision_2                         NVARCHAR(500)  NULL,
        Decision_3                         NVARCHAR(500)  NULL,
        Effect_date                        DATE           NULL,
        End_date                           DATE           NULL,
        Amount_agreed                      DECIMAL(19, 4) NULL,
        Currency_amount_agreed             NVARCHAR(20)   NULL,
        Guarantors_required_1              DECIMAL(19, 4) NULL,
        Guarantors_required_2              DECIMAL(19, 4) NULL,
        Guarantors_required_3              DECIMAL(19, 4) NULL,
        Guarantors_provided_1              DECIMAL(19, 4) NULL,
        Guarantors_provided_2              DECIMAL(19, 4) NULL,
        Guarantors_provided_3              DECIMAL(19, 4) NULL,
        Decision_comment                   NVARCHAR(MAX)  NULL,
        Insured_percentage                 DECIMAL(9, 4)  NULL,
        DRA                                NVARCHAR(200)  NULL,
        Coface_NA_column                   DECIMAL(19, 4) NULL,
        Operation_label                    NVARCHAR(500)  NULL,
        Operation_number                   NVARCHAR(120)  NULL,
        Favorite_company                   NVARCHAR(500)  NULL,
        Customer_reference                 NVARCHAR(500)  NULL,
        Outstanding_amount                 DECIMAL(19, 4) NULL,
        Internal_credit_limit              DECIMAL(19, 4) NULL,
        CONSTRAINT FK_CreditInsurance_Coface_Europe_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_Coface_Europe_Extract_Lookup
        ON dbo.CreditInsurance_Coface_Europe_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

IF OBJECT_ID(N'dbo.CreditInsurance_Coface_International_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_Coface_International_Extract (
        ExtractRowId                       BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId                            INT            NOT NULL,
        CopapEntityCode                    NVARCHAR(200)  NOT NULL,
        ExtractDate                        DATE           NOT NULL,
        SourceRow                          INT            NOT NULL,
        File_Path                          NVARCHAR(2000) NULL,
        Import_Date                        DATETIME2(0)   NULL,
        Company_name                       NVARCHAR(500)  NULL,
        International_business_name        NVARCHAR(500)  NULL,
        Easy_No                            NVARCHAR(120)  NULL,
        Address                            NVARCHAR(2000) NULL,
        Town                               NVARCHAR(200)  NULL,
        Local_town                         NVARCHAR(200)  NULL,
        Postcode                           NVARCHAR(50)   NULL,
        State_County                       NVARCHAR(200)  NULL,
        Country_name                       NVARCHAR(200)  NULL,
        Country_code                       NVARCHAR(20)   NULL,
        Phone                              NVARCHAR(100)  NULL,
        Buyer_No                           NVARCHAR(80)   NULL,
        Legal_identifier_type_1            NVARCHAR(200)  NULL,
        Legal_identifier_value_1           NVARCHAR(500)  NULL,
        Legal_identifier_type_2            NVARCHAR(200)  NULL,
        Legal_identifier_value_2           NVARCHAR(500)  NULL,
        Legal_identifier_type_3            NVARCHAR(200)  NULL,
        Legal_identifier_value_3           NVARCHAR(500)  NULL,
        Product                            NVARCHAR(300)  NULL,
        User_ID                            NVARCHAR(120)  NULL,
        Contract_number                    NVARCHAR(120)  NULL,
        Contract_type                      NVARCHAR(200)  NULL,
        Policyholder                       NVARCHAR(500)  NULL,
        Rating_notation                    NVARCHAR(200)  NULL,
        Request_date                       DATE           NULL,
        Customers_debtor_reference         NVARCHAR(200)  NULL,
        Amount_asked                       DECIMAL(19, 4) NULL,
        Currency_amount_asked              NVARCHAR(20)   NULL,
        Minimum_shipment_amount            DECIMAL(19, 4) NULL,
        Minimum_shipment_currency          NVARCHAR(20)   NULL,
        Mode_of_payment                    NVARCHAR(200)  NULL,
        Decision_date                      DATE           NULL,
        Decision_status                    NVARCHAR(200)  NULL,
        Decision_type                      NVARCHAR(200)  NULL,
        Decision_1                         NVARCHAR(500)  NULL,
        Decision_2                         NVARCHAR(500)  NULL,
        Decision_3                         NVARCHAR(500)  NULL,
        Effect_date                        DATE           NULL,
        End_date                           DATE           NULL,
        Amount_agreed                      DECIMAL(19, 4) NULL,
        Currency_amount_agreed             NVARCHAR(20)   NULL,
        Guarantors_required_1              DECIMAL(19, 4) NULL,
        Guarantors_required_2              DECIMAL(19, 4) NULL,
        Guarantors_required_3              DECIMAL(19, 4) NULL,
        Guarantors_provided_1              DECIMAL(19, 4) NULL,
        Guarantors_provided_2              DECIMAL(19, 4) NULL,
        Guarantors_provided_3              DECIMAL(19, 4) NULL,
        Decision_comment                   NVARCHAR(MAX)  NULL,
        Insured_percentage                 DECIMAL(9, 4)  NULL,
        DRA                                NVARCHAR(200)  NULL,
        Coface_NA_column                   DECIMAL(19, 4) NULL,
        Operation_label                    NVARCHAR(500)  NULL,
        Operation_number                   NVARCHAR(120)  NULL,
        Favorite_company                   NVARCHAR(500)  NULL,
        Customer_reference                 NVARCHAR(500)  NULL,
        Outstanding_amount                 DECIMAL(19, 4) NULL,
        Internal_credit_limit              DECIMAL(19, 4) NULL,
        CONSTRAINT FK_CreditInsurance_Coface_International_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_Coface_International_Extract_Lookup
        ON dbo.CreditInsurance_Coface_International_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

/*
  Upgrade Coface Europe / International detail tables: DBs created before the 57-column layout
  keep the old table definition (IF OBJECT_ID ... IS NULL skips CREATE). Add any missing columns.
*/
IF OBJECT_ID(N'dbo.CreditInsurance_Coface_Europe_Extract', N'U') IS NOT NULL
BEGIN
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Company_name') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Company_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'International_business_name') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD International_business_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Easy_No') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Easy_No NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Address') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Address NVARCHAR(2000) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Town') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Town NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Local_town') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Local_town NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Postcode') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Postcode NVARCHAR(50) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'State_County') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD State_County NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Country_name') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Country_name NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Country_code') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Country_code NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Phone') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Phone NVARCHAR(100) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Buyer_No') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Buyer_No NVARCHAR(80) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Legal_identifier_type_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Legal_identifier_type_1 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Legal_identifier_value_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Legal_identifier_value_1 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Legal_identifier_type_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Legal_identifier_type_2 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Legal_identifier_value_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Legal_identifier_value_2 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Legal_identifier_type_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Legal_identifier_type_3 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Legal_identifier_value_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Legal_identifier_value_3 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Product') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Product NVARCHAR(300) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'User_ID') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD User_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Contract_number') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Contract_number NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Contract_type') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Contract_type NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Policyholder') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Policyholder NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Rating_notation') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Rating_notation NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Request_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Request_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Customers_debtor_reference') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Customers_debtor_reference NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Amount_asked') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Amount_asked DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Currency_amount_asked') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Currency_amount_asked NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Minimum_shipment_amount') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Minimum_shipment_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Minimum_shipment_currency') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Minimum_shipment_currency NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Mode_of_payment') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Mode_of_payment NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_status') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_status NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_type') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_type NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_1 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_2 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_3 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Effect_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Effect_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'End_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD End_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Amount_agreed') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Amount_agreed DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Currency_amount_agreed') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Currency_amount_agreed NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Guarantors_required_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Guarantors_required_1 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Guarantors_required_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Guarantors_required_2 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Guarantors_required_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Guarantors_required_3 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Guarantors_provided_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Guarantors_provided_1 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Guarantors_provided_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Guarantors_provided_2 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Guarantors_provided_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Guarantors_provided_3 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_comment') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Decision_comment NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Insured_percentage') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Insured_percentage DECIMAL(9, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'DRA') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD DRA NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Coface_NA_column') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Coface_NA_column DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Operation_label') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Operation_label NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Operation_number') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Operation_number NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Favorite_company') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Favorite_company NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Customer_reference') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Customer_reference NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Outstanding_amount') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Outstanding_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Internal_credit_limit') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ADD Internal_credit_limit DECIMAL(19, 4) NULL;

    /* Align existing Europe tables with International layout (no RowJson; text decisions; wider Easy_No). */
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Easy_No') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ALTER COLUMN Easy_No NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_1') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ALTER COLUMN Decision_1 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_2') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ALTER COLUMN Decision_2 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'Decision_3') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract ALTER COLUMN Decision_3 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_Europe_Extract', N'RowJson') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_Europe_Extract DROP COLUMN RowJson;
END
GO

IF OBJECT_ID(N'dbo.CreditInsurance_Coface_International_Extract', N'U') IS NOT NULL
BEGIN
    /* Legacy columns from an older layout — not in Coface CLM extract */
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Address_line') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Address_line;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'BuyerName') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN BuyerName;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Country') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Country;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Cover_status') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Cover_status;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Credit_limit_status') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Credit_limit_status;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'CurrencyCode') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN CurrencyCode;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Currency_name') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Currency_name;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Duns_number') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Duns_number;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Effective_date') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Effective_date;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Email') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Email;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Expiry_date') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Expiry_date;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantee_type') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Guarantee_type;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Last_review_date') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Last_review_date;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_form') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Legal_form;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'LimitAmount') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN LimitAmount;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Maximum_credit_limit') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Maximum_credit_limit;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'NationalId') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN NationalId;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'National_registration') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN National_registration;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Outstanding_balance') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Outstanding_balance;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Payment_terms_days') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Payment_terms_days;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'PolicyRef') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN PolicyRef;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Policy_contract_ref') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Policy_contract_ref;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Rating_grade') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Rating_grade;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Region_State') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Region_State;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Trade_sector') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Trade_sector;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Vat_number') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Vat_number;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Website') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN Website;

    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'RowJson') IS NOT NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract DROP COLUMN RowJson;

    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Easy_No') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ALTER COLUMN Easy_No NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_1') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ALTER COLUMN Decision_1 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_2') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ALTER COLUMN Decision_2 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_3') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ALTER COLUMN Decision_3 NVARCHAR(500) NULL;

    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Company_name') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Company_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'International_business_name') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD International_business_name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Easy_No') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Easy_No NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Address') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Address NVARCHAR(2000) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Town') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Town NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Local_town') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Local_town NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Postcode') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Postcode NVARCHAR(50) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'State_County') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD State_County NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Country_name') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Country_name NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Country_code') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Country_code NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Phone') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Phone NVARCHAR(100) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Buyer_No') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Buyer_No NVARCHAR(80) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_identifier_type_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Legal_identifier_type_1 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_identifier_value_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Legal_identifier_value_1 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_identifier_type_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Legal_identifier_type_2 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_identifier_value_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Legal_identifier_value_2 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_identifier_type_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Legal_identifier_type_3 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Legal_identifier_value_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Legal_identifier_value_3 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Product') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Product NVARCHAR(300) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'User_ID') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD User_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Contract_number') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Contract_number NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Contract_type') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Contract_type NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Policyholder') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Policyholder NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Rating_notation') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Rating_notation NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Request_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Request_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Customers_debtor_reference') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Customers_debtor_reference NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Amount_asked') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Amount_asked DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Currency_amount_asked') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Currency_amount_asked NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Minimum_shipment_amount') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Minimum_shipment_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Minimum_shipment_currency') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Minimum_shipment_currency NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Mode_of_payment') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Mode_of_payment NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_status') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_status NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_type') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_type NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_1 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_2 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_3 NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Effect_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Effect_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'End_date') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD End_date DATE NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Amount_agreed') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Amount_agreed DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Currency_amount_agreed') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Currency_amount_agreed NVARCHAR(20) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantors_required_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Guarantors_required_1 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantors_required_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Guarantors_required_2 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantors_required_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Guarantors_required_3 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantors_provided_1') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Guarantors_provided_1 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantors_provided_2') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Guarantors_provided_2 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Guarantors_provided_3') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Guarantors_provided_3 DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Decision_comment') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Decision_comment NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Insured_percentage') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Insured_percentage DECIMAL(9, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'DRA') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD DRA NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Coface_NA_column') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Coface_NA_column DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Operation_label') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Operation_label NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Operation_number') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Operation_number NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Favorite_company') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Favorite_company NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Customer_reference') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Customer_reference NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Outstanding_amount') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Outstanding_amount DECIMAL(19, 4) NULL;
    IF COL_LENGTH(N'dbo.CreditInsurance_Coface_International_Extract', N'Internal_credit_limit') IS NULL ALTER TABLE dbo.CreditInsurance_Coface_International_Extract ADD Internal_credit_limit DECIMAL(19, 4) NULL;
END
GO

/* Superseded single Coface table (replaced by Europe + International). Drops data in that table. */
IF OBJECT_ID(N'dbo.CreditInsurance_Coface_Extract', N'U') IS NOT NULL
    DROP TABLE dbo.CreditInsurance_Coface_Extract;
GO

/*
  EDC portfolio extract (.xls): real headers on row 4 of sheet (0-based row index 3).
  Sample: EDC 2026-04-23.xls — 12 columns (no RowJson).
*/
IF OBJECT_ID(N'dbo.CreditInsurance_EDC_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_EDC_Extract (
        ExtractRowId         BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId              INT            NOT NULL,
        CopapEntityCode      NVARCHAR(200)  NOT NULL,
        ExtractDate          DATE           NOT NULL,
        SourceRow            INT            NOT NULL,
        File_Path            NVARCHAR(2000) NULL,
        Import_Date          DATETIME2(0)   NULL,
        Policy               NVARCHAR(200)  NULL,
        Your_Reference       NVARCHAR(500)  NULL,
        Buyer                NVARCHAR(1000) NULL,
        CID                  NVARCHAR(80)   NULL,
        Ctry                 NVARCHAR(20)   NULL,
        Approved_Amount      DECIMAL(19, 4) NULL,
        Currency_code        NVARCHAR(20)   NULL,
        Expiry_Date          DATETIME2(0)   NULL,
        Other_Conditions     NVARCHAR(500)  NULL,
        Effective_date       DATETIME2(0)   NULL,
        Payment_terms        NVARCHAR(200)  NULL,
        Broker               NVARCHAR(500)  NULL,
        CONSTRAINT FK_CreditInsurance_EDC_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_EDC_Extract_Lookup
        ON dbo.CreditInsurance_EDC_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

IF OBJECT_ID(N'dbo.CreditInsurance_EDC_Extract', N'U') IS NOT NULL
BEGIN
    IF COL_LENGTH(N'dbo.CreditInsurance_EDC_Extract', N'RowJson') IS NOT NULL
        ALTER TABLE dbo.CreditInsurance_EDC_Extract DROP COLUMN RowJson;
END
GO

/*
  TCU extract — same batch FK pattern as other insurers; populate via import when available.
*/
IF OBJECT_ID(N'dbo.CreditInsurance_TCU_Extract', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.CreditInsurance_TCU_Extract (
        ExtractRowId         BIGINT         NOT NULL IDENTITY(1, 1) PRIMARY KEY,
        BatchId              INT            NOT NULL,
        CopapEntityCode      NVARCHAR(200)  NOT NULL,
        ExtractDate          DATE           NOT NULL,
        SourceRow            INT            NOT NULL,
        File_Path            NVARCHAR(2000) NULL,
        Import_Date          DATETIME2(0)   NOT NULL DEFAULT SYSUTCDATETIME(),
        Buyer_Name           NVARCHAR(500)  NULL,
        CID                  NVARCHAR(100)  NULL,
        Credit_limit         DECIMAL(19, 4) NULL,
        CONSTRAINT FK_CreditInsurance_TCU_Extract_Batch
            FOREIGN KEY (BatchId) REFERENCES dbo.CreditInsurance_Extract_Batch (BatchId) ON DELETE CASCADE
    );
    CREATE NONCLUSTERED INDEX IX_CreditInsurance_TCU_Extract_Lookup
        ON dbo.CreditInsurance_TCU_Extract (CopapEntityCode, ExtractDate) INCLUDE (BatchId, SourceRow);
END
GO

IF OBJECT_ID(N'dbo.CreditInsurance_TCU_Extract', N'U') IS NOT NULL
BEGIN
    IF COL_LENGTH(N'dbo.CreditInsurance_TCU_Extract', N'Total_limit') IS NULL
        ALTER TABLE dbo.CreditInsurance_TCU_Extract ADD Total_limit DECIMAL(19, 4) NULL;
END
GO
