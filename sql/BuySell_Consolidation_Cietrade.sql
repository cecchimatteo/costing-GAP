/*
  BuySell consolidation / profitability bridge (Cietrade) — Risk_Management_Copap

  Decisions locked:
  - Interco1 / Interco2: Counterparty.IsInterCompany on CustID only (never VendorID).
  - Related worksheets table: only intercompany-customer BuySell rows (Interco1 = 1); non-IC rows are removed unless ManualRelatedWorksheetNumeric is set.
  - Final WKS: exclude BuySell.Status = 'X'.
  - ManualRelatedWorksheetNumeric: refresh does not overwrite; Final RelNo = COALESCE(Manual, RelatedWorksheetNumeric).
  - RelNoExists on refresh (MATCHED): 1 if that Final (COALESCE existing Manual, incoming Related) exists as a Cietrade BuySellNo.
  - Related table rows not in the current IC merge source are deleted (including former non-IC leftovers).
  - Re-invoicing: manual rows via platform (INSERT into BuySell_Reinvoicing_Cietrade); no auto-detection here.

  Run after dbo.fn_ExtractNumericFromRelNo and Profitability_Invoice_Master_Cietrade exist.
  Refresh Related Worksheets + Final WKS after Profitability master refresh so RelNoNumeric is current.
  Existing databases: run sql/BuySell_Consolidation_Cietrade_Alter_v2.sql once, then redeploy this proc.
*/

USE Risk_Management_Copap;
GO

SET ANSI_NULLS ON;
SET QUOTED_IDENTIFIER ON;
GO

/*------------------------------------------------------------------------------
  1) Final WKS — BuySell anchors where customer is an "external" party for deal P&L
      Excludes inventory / placeholder customers; requires non–intercompany customer (CustID).
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.BuySell_FinalWKS_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_FinalWKS_Cietrade (
        BuySellNo      VARCHAR(24)  NOT NULL,
        InvoiceMasterID BIGINT NULL,
        LastRefreshedUtc DATETIME2 NOT NULL DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_BuySell_FinalWKS_Cietrade PRIMARY KEY (BuySellNo),
        CONSTRAINT FK_BuySell_FinalWKS_InvoiceMaster FOREIGN KEY (InvoiceMasterID)
            REFERENCES dbo.Profitability_Invoice_Master_Cietrade (InvoiceMasterID)
    );
    CREATE INDEX IX_BuySell_FinalWKS_InvoiceMaster ON dbo.BuySell_FinalWKS_Cietrade (InvoiceMasterID);
END
GO

/*------------------------------------------------------------------------------
  1b) Final WKS ↔ intercompany worksheet links (manual; many IC rows per Final)
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.BuySell_FinalWKS_IC_Link_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_FinalWKS_IC_Link_Cietrade (
        FinalBuySellNo VARCHAR(24) NOT NULL,
        ICBuySellNo    VARCHAR(24) NOT NULL,
        CreatedAtUtc   DATETIME2 NOT NULL CONSTRAINT DF_BuySell_IC_Link_Created DEFAULT (SYSUTCDATETIME()),
        CreatedBy      NVARCHAR(128) NULL,
        CONSTRAINT PK_BuySell_FinalWKS_IC_Link PRIMARY KEY (FinalBuySellNo, ICBuySellNo),
        CONSTRAINT FK_BuySell_IC_Link_Final FOREIGN KEY (FinalBuySellNo)
            REFERENCES dbo.BuySell_FinalWKS_Cietrade (BuySellNo) ON DELETE CASCADE
    );
    CREATE INDEX IX_BuySell_IC_Link_IC ON dbo.BuySell_FinalWKS_IC_Link_Cietrade (ICBuySellNo);
END
GO

/*------------------------------------------------------------------------------
  2) Related worksheets — intercompany-customer BuySell only (first column);
      RelNo source-of-truth: cietrade.dbo.BuySell.RelNo (what users edit in
      Cietrade today). PIM.RelNoNumeric is the fallback for legacy / messy
      RelNo strings that PIM has already curated. Manual overlay
      (ManualRelatedWorksheetNumeric) is preserved on refresh.
      Interco1 = IC customer on this BuySell | Interco2 = IC customer on related BuySell (CustID only)
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.BuySell_RelatedWorksheets_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_RelatedWorksheets_Cietrade (
        BuySellNo                     VARCHAR(24) NOT NULL,
        RelNoRaw                      NVARCHAR(100) NULL,
        RelatedWorksheetNumeric       BIGINT NULL,
        ManualRelatedWorksheetNumeric BIGINT NULL,
        ManualUpdatedUtc              DATETIME2 NULL,
        FinalRelatedWorksheetNumeric  AS (COALESCE(ManualRelatedWorksheetNumeric, RelatedWorksheetNumeric)) PERSISTED,
        RelNoExists                   BIT NOT NULL CONSTRAINT DF_BuySell_RelWS_RelNoExists DEFAULT (0),
        Interco1_Customer           BIT NOT NULL CONSTRAINT DF_BuySell_RelWS_Ic1 DEFAULT (0),
        Interco2_Customer           BIT NOT NULL CONSTRAINT DF_BuySell_RelWS_Ic2 DEFAULT (0),
        LastRefreshedUtc              DATETIME2 NOT NULL DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_BuySell_RelatedWorksheets_Cietrade PRIMARY KEY (BuySellNo)
    );
END
GO

/*------------------------------------------------------------------------------
  3) Re-invoicing — manual only (platform "Add" button inserts rows here)
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.BuySell_Reinvoicing_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_Reinvoicing_Cietrade (
        ReinvoicingID     BIGINT IDENTITY(1,1) NOT NULL,
        ReinvoiceBuySellNo VARCHAR(24) NOT NULL,
        OriginalBuySellNo  VARCHAR(24) NOT NULL,
        Notes              NVARCHAR(500) NULL,
        CreatedAtUtc       DATETIME2 NOT NULL DEFAULT SYSUTCDATETIME(),
        CreatedBy          NVARCHAR(128) NULL,
        CONSTRAINT PK_BuySell_Reinvoicing_Cietrade PRIMARY KEY (ReinvoicingID),
        CONSTRAINT UQ_BuySell_Reinvoicing_Pair UNIQUE (ReinvoiceBuySellNo, OriginalBuySellNo)
    );
    CREATE INDEX IX_BuySell_Reinvoicing_Original ON dbo.BuySell_Reinvoicing_Cietrade (OriginalBuySellNo);
    CREATE INDEX IX_BuySell_Reinvoicing_Reinvoice ON dbo.BuySell_Reinvoicing_Cietrade (ReinvoiceBuySellNo);
END
GO

/*------------------------------------------------------------------------------
  4) Profitability groups — combine several Final WKS
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.BuySell_ProfitabilityGroup_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_ProfitabilityGroup_Cietrade (
        GroupID      INT IDENTITY(1,1) NOT NULL,
        GroupName    NVARCHAR(200) NOT NULL,
        CreatedAtUtc DATETIME2 NOT NULL DEFAULT SYSUTCDATETIME(),
        CONSTRAINT PK_BuySell_ProfitabilityGroup_Cietrade PRIMARY KEY (GroupID)
    );
END
GO

IF OBJECT_ID(N'dbo.BuySell_ProfitabilityGroupMember_Cietrade', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.BuySell_ProfitabilityGroupMember_Cietrade (
        GroupID   INT NOT NULL,
        BuySellNo VARCHAR(24) NOT NULL,
        SortOrder INT NULL,
        CONSTRAINT PK_BuySell_ProfitGroupMember PRIMARY KEY (GroupID, BuySellNo),
        CONSTRAINT FK_BuySell_ProfitGroupMember_Group FOREIGN KEY (GroupID)
            REFERENCES dbo.BuySell_ProfitabilityGroup_Cietrade (GroupID) ON DELETE CASCADE,
        CONSTRAINT FK_BuySell_ProfitGroupMember_FinalWKS FOREIGN KEY (BuySellNo)
            REFERENCES dbo.BuySell_FinalWKS_Cietrade (BuySellNo) ON DELETE CASCADE
    );
    CREATE INDEX IX_BuySell_ProfitGroupMember_WKS ON dbo.BuySell_ProfitabilityGroupMember_Cietrade (BuySellNo);
END
GO

/*------------------------------------------------------------------------------
  5) Sales orders — REFSONo ↔ BuySellNo (read-only view over Cietrade)
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.vw_BuySell_SalesOrder_Cietrade', N'V') IS NOT NULL
    DROP VIEW dbo.vw_BuySell_SalesOrder_Cietrade;
GO

CREATE VIEW dbo.vw_BuySell_SalesOrder_Cietrade
AS
SELECT DISTINCT
    LTRIM(RTRIM(bs.REFSONo)) AS RefSoNo,
    LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo
FROM cietrade.dbo.BuySell AS bs
WHERE bs.REFSONo IS NOT NULL
  AND LTRIM(RTRIM(bs.REFSONo)) <> N'';
GO

/*------------------------------------------------------------------------------
  6) Refresh proc — MERGE Final WKS + Related Worksheets from Cietrade + PIM_Cietrade
      Interco flags: CustID → Counterparty.IsInterCompany only.
------------------------------------------------------------------------------*/
IF OBJECT_ID(N'dbo.sp_Refresh_BuySell_Consolidation_Cietrade', N'P') IS NOT NULL
    DROP PROCEDURE dbo.sp_Refresh_BuySell_Consolidation_Cietrade;
GO

CREATE PROCEDURE dbo.sp_Refresh_BuySell_Consolidation_Cietrade
AS
BEGIN
    SET NOCOUNT ON;
    /* Plan-cache alignment: ODBC/pyodbc connections default to ARITHABORT OFF
       while SSMS uses ARITHABORT ON, so without this block the SP gets a
       separate, often much worse compiled plan when called from the web app
       (observed 90s via Flask vs 20s in SSMS for the same MERGE). Forcing
       these to the SSMS defaults at runtime makes both code paths hit the
       same plan cache entry. See KB on parameter-sniffing-by-set-options. */
    SET ARITHABORT ON;
    SET ANSI_WARNINGS ON;
    SET CONCAT_NULL_YIELDS_NULL ON;
    SET NUMERIC_ROUNDABORT OFF;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    /* --- Related worksheets: intercompany-customer BuySell rows only (CustID IsInterCompany = 1).
          Manual RelNo columns are never overwritten by refresh.

          RelNo resolution: prefer cietrade.dbo.BuySell.RelNo (the value users
          edit in Cietrade; visible to us instantly after the next consolidation
          run, even when our PIM ingest hasn't picked the worksheet up yet).
          Fall back to PIM only when the BuySell.RelNo cannot be parsed as a
          BIGINT — that covers historical / free-text RelNo strings where PIM's
          curation logic (RelNoNumeric) does the heavy lifting.

          r.RelatedWorksheetNumeric / r.RelNoRaw are computed once via
          CROSS APPLY (VALUES …) so every downstream join and CASE reads the
          same merged value (no copy-paste drift). --- */
    MERGE dbo.BuySell_RelatedWorksheets_Cietrade AS t
    USING (
        SELECT
            s0.BuySellNo,
            s0.RelNoRaw,
            s0.RelatedWorksheetNumeric,
            s0.RelNoExists,
            s0.Interco1_Customer,
            s0.Interco2_Customer
        FROM (
            SELECT
                LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo,
                r.RelNoRaw,
                r.RelatedWorksheetNumeric,
                CASE
                    WHEN r.RelatedWorksheetNumeric IS NULL THEN 0
                    WHEN br.BuySellNo IS NOT NULL THEN 1
                    ELSE 0
                END AS RelNoExists,
                CASE WHEN COALESCE(cp.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END AS Interco1_Customer,
                CASE
                    WHEN r.RelatedWorksheetNumeric IS NULL THEN 0
                    WHEN br.BuySellNo IS NULL THEN 0
                    ELSE CASE WHEN COALESCE(cp2.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
                END AS Interco2_Customer
            FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
            LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
                ON LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(bs.BuySellNo))
               AND im.SourceDatabase = N'Cietrade'
            CROSS APPLY (VALUES (
                COALESCE(NULLIF(LTRIM(RTRIM(bs.RelNo)), N''), im.RelNo),
                /* NULLIF(..., 0) so a stored '0' (either as the raw RelNo or
                   as PIM's already-parsed RelNoNumeric) collapses to NULL
                   instead of materialising as a bogus cluster key. Without
                   this guard, every IC worksheet with RelNo='0' chains into
                   a single fake Final BuySell '0' on the CAC page. */
                COALESCE(
                    NULLIF(TRY_CAST(LTRIM(RTRIM(bs.RelNo)) AS BIGINT), 0),
                    NULLIF(im.RelNoNumeric, 0)
                )
            )) AS r (RelNoRaw, RelatedWorksheetNumeric)
            LEFT JOIN cietrade.dbo.Counterparty AS cp WITH (NOLOCK)
                ON cp.CPID = bs.CustID
            LEFT JOIN cietrade.dbo.BuySell AS br WITH (NOLOCK)
                ON r.RelatedWorksheetNumeric IS NOT NULL
               AND LTRIM(RTRIM(br.BuySellNo)) = CAST(r.RelatedWorksheetNumeric AS VARCHAR(24))
            LEFT JOIN cietrade.dbo.Counterparty AS cp2 WITH (NOLOCK)
                ON cp2.CPID = br.CustID
        ) AS s0
        WHERE s0.Interco1_Customer = 1
    ) AS s
    ON t.BuySellNo = s.BuySellNo
    WHEN MATCHED THEN
        UPDATE SET
            RelNoRaw                = s.RelNoRaw,
            RelatedWorksheetNumeric = s.RelatedWorksheetNumeric,
            RelNoExists             = CASE
                WHEN COALESCE(t.ManualRelatedWorksheetNumeric, s.RelatedWorksheetNumeric) IS NULL THEN 0
                WHEN EXISTS (
                    SELECT 1
                    FROM cietrade.dbo.BuySell AS bx WITH (NOLOCK)
                    WHERE LTRIM(RTRIM(bx.BuySellNo)) = CAST(COALESCE(t.ManualRelatedWorksheetNumeric, s.RelatedWorksheetNumeric) AS VARCHAR(24))
                ) THEN 1
                ELSE 0
            END,
            Interco1_Customer       = s.Interco1_Customer,
            Interco2_Customer       = s.Interco2_Customer,
            LastRefreshedUtc        = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN
        INSERT (
            BuySellNo, RelNoRaw, RelatedWorksheetNumeric, RelNoExists,
            Interco1_Customer, Interco2_Customer, LastRefreshedUtc,
            ManualRelatedWorksheetNumeric, ManualUpdatedUtc
        )
        VALUES (
            s.BuySellNo, s.RelNoRaw, s.RelatedWorksheetNumeric, s.RelNoExists,
            s.Interco1_Customer, s.Interco2_Customer, SYSUTCDATETIME(),
            NULL, NULL
        )
    WHEN NOT MATCHED BY SOURCE THEN
        DELETE;

    /* Drop IC links whose IC worksheet row was removed from Related */
    DELETE l
    FROM dbo.BuySell_FinalWKS_IC_Link_Cietrade AS l
    WHERE NOT EXISTS (
        SELECT 1
        FROM dbo.BuySell_RelatedWorksheets_Cietrade AS rw WITH (NOLOCK)
        WHERE rw.BuySellNo = l.ICBuySellNo
    );

    /* --- Final WKS: external customer (non-IC on CustID) OR Inventory placeholder
           ('(INV)'). Inventory is included so it can serve as a manual IC link
           target (e.g. rolling up an IC sale leg into the inventory worksheet
           that anchors the commercial cluster). The period cache filters
           Inventory back out unless it actually has IC links — see
           sql/Costing_FinalWKS_Profitability_IC_Adjust.sql.
           Always excluded: '{C}', '(PLANT)', Status = 'X'. --- */
    MERGE dbo.BuySell_FinalWKS_Cietrade AS f
    USING (
        SELECT
            LTRIM(RTRIM(bs.BuySellNo)) AS BuySellNo,
            im.InvoiceMasterID
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        LEFT JOIN cietrade.dbo.Counterparty AS cp WITH (NOLOCK)
            ON cp.CPID = bs.CustID
        LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
            ON LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(bs.BuySellNo))
           AND im.SourceDatabase = N'Cietrade'
        WHERE LTRIM(RTRIM(bs.CustID)) NOT IN (N'{C}', N'(PLANT)')
          AND (
                LTRIM(RTRIM(bs.CustID)) = N'(INV)'
                OR COALESCE(cp.IsInterCompany, 0) = 0
              )
          AND LTRIM(RTRIM(bs.[Status])) <> N'X'
    ) AS s
    ON f.BuySellNo = s.BuySellNo
    WHEN MATCHED THEN
        UPDATE SET
            InvoiceMasterID  = s.InvoiceMasterID,
            LastRefreshedUtc = SYSUTCDATETIME()
    WHEN NOT MATCHED THEN
        INSERT (BuySellNo, InvoiceMasterID, LastRefreshedUtc)
        VALUES (s.BuySellNo, s.InvoiceMasterID, SYSUTCDATETIME());

    /* Remove Final WKS that no longer qualify (filter must mirror the MERGE
       source above, otherwise valid Inventory rows would be re-deleted on every
       refresh because the Counterparty INNER JOIN drops them). */
    DELETE f
    FROM dbo.BuySell_FinalWKS_Cietrade AS f
    WHERE NOT EXISTS (
        SELECT 1
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        LEFT JOIN cietrade.dbo.Counterparty AS cp WITH (NOLOCK)
            ON cp.CPID = bs.CustID
        WHERE LTRIM(RTRIM(bs.BuySellNo)) = f.BuySellNo
          AND LTRIM(RTRIM(bs.CustID)) NOT IN (N'{C}', N'(PLANT)')
          AND (
                LTRIM(RTRIM(bs.CustID)) = N'(INV)'
                OR COALESCE(cp.IsInterCompany, 0) = 0
              )
          AND LTRIM(RTRIM(bs.[Status])) <> N'X'
    );

    /* IC sale vs final purchase amounts on Related Worksheets (requires amt columns + sp_BuySell_RelatedWorksheets_RefreshAmtCheck). */
    IF OBJECT_ID(N'dbo.sp_BuySell_RelatedWorksheets_RefreshAmtCheck', N'P') IS NOT NULL
        EXEC dbo.sp_BuySell_RelatedWorksheets_RefreshAmtCheck @BuySellNo = NULL;
END
GO

PRINT N'BuySell_Consolidation_Cietrade objects created. Execute dbo.sp_Refresh_BuySell_Consolidation_Cietrade after PIM refresh.';
GO
