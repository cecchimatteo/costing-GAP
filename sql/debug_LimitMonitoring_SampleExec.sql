/*
  Run from SSMS against the COPAP database where dbo.sp_LimitMonitoring_ByCopapEntity is deployed.

  The procedure returns TWO result sets:
    1) one row: TotalRows (INT)
    2) up to @FetchRows rows (one row per customer x COID 00-05 that has material limits):
       CustomerID, CustomerName, COID (NVARCHAR(2) text), ProgramLabel, CietradeLimit,
       InsuranceExtractSum, TotalDifference, Has_Pending_Request, Has_Cietrade_Limit, Has_Insurance_Extract

  Adjust catalog names below if your master / COPAP / Cietrade databases differ.
*/

USE [Risk_Management_Copap];
GO

DECLARE @MasterDb   sysname = N'Risk_management';           -- Customer_Master.INTERNAL_LIMIT / COID
DECLARE @CopapDb    sysname = N'Risk_Management_Copap';    -- this database (Customer_identification, extracts, Requests)
DECLARE @CietradeDb sysname = N'Cietrade';                 -- Credit, BuySell, PO, Counterparty

-- -----------------------------------------------------------------------------
-- Example A: First page, mismatches only, no TCU (matches typical app default)
-- -----------------------------------------------------------------------------
EXEC dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           = @MasterDb,
    @CopapDb             = @CopapDb,
    @CietradeDb          = @CietradeDb,
    @IncludeTcuExtract    = 0,
    @CustomerNameLike      = NULL,
    @ProgramCoidFilter     = NULL,
    @OnlyMismatch          = 1,
    @DifferenceSign        = NULL,
    @OffsetRows            = 0,
    @FetchRows             = 50;
GO

-- -----------------------------------------------------------------------------
-- Example B: Include TCU in insurance extract sum (program 05); larger page
-- -----------------------------------------------------------------------------
/*
EXEC dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           = @MasterDb,
    @CopapDb             = @CopapDb,
    @CietradeDb          = @CietradeDb,
    @IncludeTcuExtract    = 1,
    @CustomerNameLike      = NULL,
    @ProgramCoidFilter     = NULL,
    @OnlyMismatch          = 1,
    @DifferenceSign        = NULL,
    @OffsetRows            = 0,
    @FetchRows             = 100;
*/

-- -----------------------------------------------------------------------------
-- Example C: Filter to customers whose name matches a fragment
-- -----------------------------------------------------------------------------
/*
EXEC dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           = @MasterDb,
    @CopapDb             = @CopapDb,
    @CietradeDb          = @CietradeDb,
    @IncludeTcuExtract    = 0,
    @CustomerNameLike      = N'%paper%',
    @ProgramCoidFilter     = NULL,
    @OnlyMismatch          = 1,
    @DifferenceSign        = NULL,
    @OffsetRows            = 0,
    @FetchRows             = 50;
*/

-- -----------------------------------------------------------------------------
-- Example D: Only rows where Mon filter passes for program 01 (AIG+Allianz vs Cred_01)
--            See proc body for other COID meanings (00–05).
-- -----------------------------------------------------------------------------
/*
EXEC dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           = @MasterDb,
    @CopapDb             = @CopapDb,
    @CietradeDb          = @CietradeDb,
    @IncludeTcuExtract    = 0,
    @CustomerNameLike      = NULL,
    @ProgramCoidFilter     = N'01',
    @OnlyMismatch          = 1,
    @DifferenceSign        = NULL,
    @OffsetRows            = 0,
    @FetchRows             = 50;
*/

-- -----------------------------------------------------------------------------
-- Example E: Insurance extract total greater than Cietrade total (positive diff)
-- -----------------------------------------------------------------------------
/*
EXEC dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           = @MasterDb,
    @CopapDb             = @CopapDb,
    @CietradeDb          = @CietradeDb,
    @IncludeTcuExtract    = 0,
    @CustomerNameLike      = NULL,
    @ProgramCoidFilter     = NULL,
    @OnlyMismatch          = 1,
    @DifferenceSign        = N'positive',
    @OffsetRows            = 0,
    @FetchRows             = 50;
*/

-- -----------------------------------------------------------------------------
-- Example F: Show all rows with material limits (turn off mismatch-only)
-- -----------------------------------------------------------------------------
/*
EXEC dbo.sp_LimitMonitoring_ByCopapEntity
    @MasterDb           = @MasterDb,
    @CopapDb             = @CopapDb,
    @CietradeDb          = @CietradeDb,
    @IncludeTcuExtract    = 0,
    @CustomerNameLike      = NULL,
    @ProgramCoidFilter     = NULL,
    @OnlyMismatch          = 0,
    @DifferenceSign        = NULL,
    @OffsetRows            = 0,
    @FetchRows             = 50;
*/
