/*
  Upsert ManualRelatedWorksheetNumeric for an IC-customer BuySell row.
  BuySellNo match uses LTRIM(RTRIM(...)) so keys align with MERGE refresh rows.

  UPDATE runs first; if @@ROWCOUNT = 0 (key mismatch was silently failing before), INSERT.

  FinalRelatedWorksheetNumeric is a PERSISTED computed column:
    COALESCE(ManualRelatedWorksheetNumeric, RelatedWorksheetNumeric)

  RelNoExists is recalculated on UPDATE/INSERT using the same effective value (final rel).

  Deploy to ledger DB (Risk_Management_Copap).
*/

USE [Risk_Management_Copap];
GO

CREATE OR ALTER PROCEDURE dbo.sp_RelatedWorksheetManagement_SetManual
    @BuySellNo NVARCHAR(100),
    @ManualRelatedWorksheetNumeric BIGINT NULL
AS
BEGIN
    SET NOCOUNT ON;

    DECLARE @B VARCHAR(24) = LTRIM(RTRIM(@BuySellNo));
    IF @B = N''
    BEGIN
        RAISERROR(N'BuySellNo is required', 16, 1);
        RETURN;
    END;

    IF NOT EXISTS (
        SELECT 1
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        INNER JOIN cietrade.dbo.Counterparty AS cust WITH (NOLOCK) ON cust.CPID = bs.CustID
        WHERE LTRIM(RTRIM(bs.BuySellNo)) = @B
          AND COALESCE(cust.IsInterCompany, 0) = 1
    )
    BEGIN
        RAISERROR(N'BuySell is not an intercompany-customer worksheet or was not found.', 16, 1);
        RETURN;
    END;

    UPDATE dbo.BuySell_RelatedWorksheets_Cietrade
    SET ManualRelatedWorksheetNumeric = @ManualRelatedWorksheetNumeric,
        ManualUpdatedUtc = SYSUTCDATETIME(),
        RelNoExists = CASE
            WHEN COALESCE(@ManualRelatedWorksheetNumeric, RelatedWorksheetNumeric) IS NULL THEN 0
            WHEN EXISTS (
                SELECT 1
                FROM cietrade.dbo.BuySell AS bx WITH (NOLOCK)
                WHERE LTRIM(RTRIM(bx.BuySellNo)) = CAST(COALESCE(@ManualRelatedWorksheetNumeric, RelatedWorksheetNumeric) AS VARCHAR(24))
            ) THEN 1
            ELSE 0
        END
    WHERE LTRIM(RTRIM(BuySellNo)) = @B;

    IF @@ROWCOUNT = 0
    BEGIN
        INSERT INTO dbo.BuySell_RelatedWorksheets_Cietrade (
            BuySellNo,
            RelNoRaw,
            RelatedWorksheetNumeric,
            RelNoExists,
            Interco1_Customer,
            Interco2_Customer,
            LastRefreshedUtc,
            ManualRelatedWorksheetNumeric,
            ManualUpdatedUtc
        )
        SELECT
            LTRIM(RTRIM(bs.BuySellNo)),
            im.RelNo,
            im.RelNoNumeric,
            CASE
                WHEN COALESCE(@ManualRelatedWorksheetNumeric, im.RelNoNumeric) IS NULL THEN 0
                WHEN EXISTS (
                    SELECT 1
                    FROM cietrade.dbo.BuySell AS bx WITH (NOLOCK)
                    WHERE LTRIM(RTRIM(bx.BuySellNo)) = CAST(COALESCE(@ManualRelatedWorksheetNumeric, im.RelNoNumeric) AS VARCHAR(24))
                ) THEN 1
                ELSE 0
            END,
            CASE WHEN COALESCE(cp.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END,
            CASE
                WHEN COALESCE(@ManualRelatedWorksheetNumeric, im.RelNoNumeric) IS NULL THEN 0
                WHEN NOT EXISTS (
                    SELECT 1
                    FROM cietrade.dbo.BuySell AS br0 WITH (NOLOCK)
                    WHERE LTRIM(RTRIM(br0.BuySellNo)) = CAST(COALESCE(@ManualRelatedWorksheetNumeric, im.RelNoNumeric) AS VARCHAR(24))
                ) THEN 0
                ELSE CASE WHEN COALESCE(cp2.IsInterCompany, 0) = 1 THEN 1 ELSE 0 END
            END,
            SYSUTCDATETIME(),
            @ManualRelatedWorksheetNumeric,
            SYSUTCDATETIME()
        FROM cietrade.dbo.BuySell AS bs WITH (NOLOCK)
        LEFT JOIN dbo.Profitability_Invoice_Master_Cietrade AS im WITH (NOLOCK)
            ON LTRIM(RTRIM(im.BuySellNo)) = LTRIM(RTRIM(bs.BuySellNo))
           AND im.SourceDatabase = N'Cietrade'
        LEFT JOIN cietrade.dbo.Counterparty AS cp WITH (NOLOCK)
            ON cp.CPID = bs.CustID
        LEFT JOIN cietrade.dbo.BuySell AS br WITH (NOLOCK)
            ON COALESCE(@ManualRelatedWorksheetNumeric, im.RelNoNumeric) IS NOT NULL
           AND LTRIM(RTRIM(br.BuySellNo)) = CAST(COALESCE(@ManualRelatedWorksheetNumeric, im.RelNoNumeric) AS VARCHAR(24))
        LEFT JOIN cietrade.dbo.Counterparty AS cp2 WITH (NOLOCK)
            ON cp2.CPID = br.CustID
        WHERE LTRIM(RTRIM(bs.BuySellNo)) = @B;

        IF @@ROWCOUNT = 0
            RAISERROR(N'BuySell row not found in Cietrade.', 16, 1);
    END;

    SELECT CAST(1 AS INT) AS Ok;
END
GO
