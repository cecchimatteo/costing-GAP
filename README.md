# Costing Gap

Flask web app for comparing costing worksheet profitability against the COPAP transaction ledger (income statement view by trade type, with worksheet detail and cluster expand).

## Setup

1. Install dependencies:

   ```powershell
   pip install -r requirements.txt
   ```

2. Configure the database — copy `.env.example` to `.env` and set `DB_SERVER`, `DB_USERNAME`, `DB_PASSWORD`, and `LEDGER_DATABASE`.

3. Deploy SQL objects on the ledger database (see `sql/` and root `COPAP_*.sql` scripts).

4. Start the server:

   ```powershell
   python run_windows.py
   ```

   Or:

   ```powershell
   .\start_server.ps1
   ```

5. Open [http://localhost:5001](http://localhost:5001)

## Routes

| Path | Description |
|------|-------------|
| `/` | Costing Gap main page |
| `/api/cac/cluster-journals` | JSON API for worksheet cluster expand |
| `/costing-accounting-comparison` | Legacy redirect to `/` |

## Project structure

```
app/
  __init__.py          Flask app factory
  config.py            Environment-based settings
  routes/main.py       Page + API logic
  services/database.py SQL Server access
templates/
  base.html            Layout shell
  costing_gap.html     Main page
sql/                   Stored procedures and supporting scripts
```

## SQL deployment (ledger database)

Minimum objects used by the app:

- `dbo.GL_Account_Profitability_Map` (+ seed data)
- `dbo.CAC_TradeType_Alias`
- `dbo.COPAP_TRANSACTION_LEDGER_V2`
- `dbo.COPAP_IntercompanyTransactionJournal`
- `dbo.sp_Refresh_BuySell_Consolidation_Cietrade`
- `dbo.Costing_FinalWKS_Profitability_IC_Adjust_Cietrade` + refresh proc
- `dbo.COPAP_CAC_WorksheetDetail_Get`
- `dbo.COPAP_ClusterJournals_Get` (recommended)

After first deploy, open `/?refresh_cache=1` once to populate the period cache.
