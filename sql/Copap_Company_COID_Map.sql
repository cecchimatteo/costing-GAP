/*
  Copap entity list: COID as text (preserves leading zeros). Join from cietrade.dbo.BuySell.COID
  after normalizing to two characters, e.g. RIGHT(REPLICATE(N'0',2)+CAST(COID AS NVARCHAR(20)),2).

  Deploy to the ledger database (Risk_Management_Copap / LEDGER_DATABASE).
*/

USE [Risk_Management_Copap];
GO

IF OBJECT_ID(N'dbo.Copap_Company_COID_Map', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.Copap_Company_COID_Map (
        COID NVARCHAR(10) NOT NULL,
        CompanyName NVARCHAR(200) NOT NULL,
        CONSTRAINT PK_Copap_Company_COID_Map PRIMARY KEY CLUSTERED (COID)
    );
END
GO

DELETE FROM dbo.Copap_Company_COID_Map;
INSERT INTO dbo.Copap_Company_COID_Map (COID, CompanyName) VALUES
    (N'00', N'Copap Inc.'),
    (N'01', N'Copap Trading Inc.'),
    (N'02', N'Copap Europe S.A.S.'),
    (N'03', N'Sigma Trade Finance Inc.'),
    (N'04', N'Copap International Inc.'),
    (N'05', N'Copap USA Inc.');
GO
