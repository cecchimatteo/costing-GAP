/*
  dbo.Customer_identification — Risk_Management_Copap

  Customer / insurer IDs and profile fields. Joined from dbo.Requests on CustID
  by Accounting app/routes/insurance.py (GET /insurance/api/requests).

  Deploy on the server where [Risk_Management_Copap] already exists
  (same database as LEDGER_DATABASE / Copap maps).

  Safe to re-run: creates table if missing; ALTER adds missing columns; renames legacy website -> Website;
  drops legacy Parent; creates index if missing.

  Batch CSV (Customer Identification Batch Upload.csv): Postal_Code -> PostalCode; trailing Agent / Final
  columns load into Batch_Agent and Batch_Final (see scripts/import_copap_customer_identification_csv.py).
*/

USE [Risk_Management_Copap];
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/* ---- Customer identification (LEFT JOIN from /insurance/api/requests on CustID) ---- */
IF OBJECT_ID(N'dbo.Customer_identification', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Customer_identification (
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
        /* Batch upload workbook: "Agent" / "Final" columns (e.g. initials vs full name) */
        Batch_Agent            NVARCHAR(200)  NULL,
        Batch_Final            NVARCHAR(200)  NULL,
        CONSTRAINT PK_Customer_identification PRIMARY KEY CLUSTERED (CustID)
    );

    CREATE NONCLUSTERED INDEX IX_Customer_identification_Company_Name
        ON dbo.Customer_identification (Company_Name)
        WHERE Company_Name IS NOT NULL;
END
GO

/* Align existing Customer_identification tables with the COPAP column set */
IF OBJECT_ID(N'dbo.Customer_identification', N'U') IS NOT NULL
BEGIN
    IF COL_LENGTH(N'dbo.Customer_identification', N'Business_Description') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Business_Description NVARCHAR(MAX) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Country') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Country NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Agent_1') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Agent_1 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Industry') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Industry NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'National_ID1') IS NULL
        ALTER TABLE dbo.Customer_identification ADD National_ID1 NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Atradius_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Atradius_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'AIG_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD AIG_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'DUNS_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD DUNS_ID NVARCHAR(100) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Founding_Year') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Founding_Year NVARCHAR(20) NULL;

    IF COL_LENGTH(N'dbo.Customer_identification', N'Company_Name') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Company_Name NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Allianz_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Allianz_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Coface_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Coface_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'TCU_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD TCU_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'EDC_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD EDC_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'National_ID2') IS NULL
        ALTER TABLE dbo.Customer_identification ADD National_ID2 NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'CapitalIQ_ID') IS NULL
        ALTER TABLE dbo.Customer_identification ADD CapitalIQ_ID NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Address') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Address NVARCHAR(500) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'City') IS NULL
        ALTER TABLE dbo.Customer_identification ADD City NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'PostalCode') IS NULL
        ALTER TABLE dbo.Customer_identification ADD PostalCode NVARCHAR(40) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Province') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Province NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Agent_2') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Agent_2 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Agent_3') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Agent_3 NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Ticker') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Ticker NVARCHAR(32) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Exchange') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Exchange NVARCHAR(120) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Multiple_listings') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Multiple_listings NVARCHAR(200) NULL;

    IF COL_LENGTH(N'dbo.Customer_identification', N'Batch_Agent') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Batch_Agent NVARCHAR(200) NULL;
    IF COL_LENGTH(N'dbo.Customer_identification', N'Batch_Final') IS NULL
        ALTER TABLE dbo.Customer_identification ADD Batch_Final NVARCHAR(200) NULL;

    /* Removed from batch layout; drop if a prior script version added it */
    IF COL_LENGTH(N'dbo.Customer_identification', N'Atradius_ID2') IS NOT NULL
        ALTER TABLE dbo.Customer_identification DROP COLUMN Atradius_ID2;

    IF NOT EXISTS (
        SELECT 1
        FROM INFORMATION_SCHEMA.COLUMNS
        WHERE TABLE_SCHEMA = N'dbo'
          AND TABLE_NAME = N'Customer_identification'
          AND COLUMN_NAME = N'Website'
    )
    BEGIN
        IF EXISTS (
            SELECT 1
            FROM INFORMATION_SCHEMA.COLUMNS
            WHERE TABLE_SCHEMA = N'dbo'
              AND TABLE_NAME = N'Customer_identification'
              AND COLUMN_NAME = N'website'
        )
            EXEC sys.sp_rename N'dbo.Customer_identification.website', N'Website', N'COLUMN';
        ELSE
            ALTER TABLE dbo.Customer_identification ADD Website NVARCHAR(500) NULL;
    END

    IF COL_LENGTH(N'dbo.Customer_identification', N'Parent') IS NOT NULL
        ALTER TABLE dbo.Customer_identification DROP COLUMN Parent;
END
GO

IF OBJECT_ID(N'dbo.Customer_identification', N'U') IS NOT NULL
   AND NOT EXISTS (
       SELECT 1
       FROM sys.indexes i
       WHERE i.object_id = OBJECT_ID(N'dbo.Customer_identification')
         AND i.name = N'IX_Customer_identification_Company_Name'
   )
BEGIN
    CREATE NONCLUSTERED INDEX IX_Customer_identification_Company_Name
        ON dbo.Customer_identification (Company_Name)
        WHERE Company_Name IS NOT NULL;
END
GO
