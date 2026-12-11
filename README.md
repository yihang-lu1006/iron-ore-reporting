# Iron Ore Sales Reporting

A self-directed project: a cleaned dataset, a warehouse built in three
layers, a star-schema model, and the data-quality checks underneath them.

**The data is synthetic.** It is modelled on spot iron ore sales into China —
1,843 transactions across 2025–2026, 13 counterparties, 8 ports, 7 ore grades
— and was generated for this project. No real or employer data appears
anywhere in this repository. Dimension values are in Chinese because the
scenario is.

## What I found, and what I decided

The findings matter less than what was done about them. Each of these is a
number that is arithmetically correct and still wrong.

### Unit price is a measure, not a calculated column

A per-row unit price averaged across rows is an average of averages. Against
the weighted figure — total amount divided by total tonnes — it runs about
**0.9 yuan per tonne high in 2025 and 1.3 low in 2026**: roughly 16.6 million
and 15.0 million yuan on those years' volumes.

Neither version raises an error, and the sign flips with whether a year's
largest shipments priced above or below the rest, so there is no constant to
correct for. The calculated column was deleted from the model rather than left
in place — anything left in the field list is eventually dragged into a report.

### Stock is semi-additive

Summing the weekly inventory snapshots for one month gives **134,572,344
tonnes against a true month-end figure of 27,100,241**, because the same stock
is counted again each week. Stock is additive across ports and not across
time, so the model reports a period-end snapshot.

### Orphan records are kept, not deleted

Five transactions reference customers that do not exist, worth **0.19% of
transaction value** (51,915,733.61). Deleting them changes the totals; leaving
them unhandled puts them under Power BI's automatic blank row, where they are
invisible. They are routed to an explicit unknown member, so they stay in the
totals and can still be traced.

## Cleaning

The source is a hand-kept ledger with eleven classes of problem: mixed date
formats, text that looks numeric, subtotal rows inside the detail, blank rows
between months, duplicate records, and eight ports recorded under twenty-four
spellings.

It is now 729 rows that reconcile to the source to the cent
(10,961,104,269.06). Two rules the cleaning follows:

- **Filter by rule, not by position.** Rows are kept on "ID starts with SH",
  not by deleting the last N rows; columns are dropped by name, not by index.
  A step that hard-coded a column count made a field disappear silently when
  the source changed, and the error surfaced three steps downstream.
- **Resolve names with a mapping table someone else can maintain**, rather
  than with one-off replacements.

## Building the warehouse

The cleaning above produces a good dataset. `sql/build_mart.sql` does the same
job the way it would be done in production: a Snowflake database in three
layers, rebuilt from empty by running one file top to bottom.

```
RAW       every column VARCHAR, landed as-is
STAGING   trimmed, cast, one table per source
MART      star schema — 4 dimensions, 3 facts, views but one
```

**RAW is all text on purpose.** A column declared `DATE` rejects the file and
tells you nothing; a column declared `VARCHAR` accepts it and lets a query
count exactly how many values *would* fail to convert, and show them. The
conversion happens in STAGING with `TRY_CAST`, so a bad value becomes a null
that can be found rather than an error that stops the load.

**Snowflake enforces data types and `NOT NULL`. Nothing else.** `PRIMARY KEY`,
`UNIQUE` and `FOREIGN KEY` are recorded as metadata and not enforced; `CHECK`
is not supported at all. A duplicate key or an orphan foreign key loads
without complaint. The verification queries in this file are therefore not a
second opinion — they are the only enforcement there is.

They are split by what they are allowed to return:

| | |
|---|---|
| `[1.9]` RAW — 6 | Investigation. Row counts and conversion-failure counts; may legitimately be non-zero. |
| `[2.9]` STAGING — 30 | Must be zero: rows preserved, no failed conversions, values in range, keys unique. |
| `[3.9]` MART — 25 | Must be zero: dimension grain, no orphan keys, totals unchanged end to end. |

Run against an empty account the file passes all 61 and reproduces two figures
known independently: **27,106,012,244.79** in sales and **2,339,417,586**
tonnes of stock.

MART is views rather than tables, so it tracks STAGING without a rebuild step.
`DIM_DATE` is the exception, and is a table: a date dimension that silently
changes its range when the facts change is a date dimension that hides missing
data.

One defect survives all three layers. A transaction with a misplaced decimal
point is a valid number, in range, with a unique key and a real customer —
every generic check passes it. It is caught only by the identity that defines
the invoice, amount = tonnes x unit price, which is the thirtieth check and
the only cross-column one.

## The method underneath

Every finding above has the same shape: arithmetically correct, and wrong.
None of them raised an error. What came out of chasing them is written up in
[`notes/data_quality_method.md`](notes/data_quality_method.md). Three ideas
from it:

- **Investigation and verification ask different questions.** Investigating
  the raw layer asks *how should I write this?*, and may legitimately return
  non-zero. Verifying the loaded layer asks *did it do what I meant?*, and must
  return zero — a check that is permanently red gets its expected value edited
  or gets ignored, and either way it stops being a check.
- **Bad rows are fixed, flagged, quarantined or blocked — never dropped.**
  Dropping produces a clean-looking total that is short by an unknown amount.
  The guard is conservation — rows in = rows loaded + rows rejected — enforced
  by classifying each row once and routing on the classification, rather than
  by remembering to check.
- **The generic checks have never found anything here.** Null, whitespace and
  castability counts return zero on every table in this repository. Every real
  defect above was caught either by reconciling against an independently known
  figure, or by someone knowing what the number meant.

## Layout

| | |
|---|---|
| `data/` | Synthetic source data, including the dirty ledger the cleaning starts from |
| `sql/` | `build_mart.sql` — the Snowflake build, RAW to MART, with 61 checks. Also a seven-check DuckDB suite and the exercise queries behind it |
| `excel/` | Power Query cleaning of the dirty ledger |
| `powerbi/` | The star-schema model |
| `notes/` | The data-quality method above, plus working notes on dimensional modelling, filter context, and measures vs calculated columns |

## Reproducing it

**Snowflake.** `sql/build_mart.sql` runs top to bottom in a worksheet against
an empty account. It creates the database, the three schemas and an internal
stage; load `data/*.csv` into that stage, then keep going. The check blocks are
`[1.9]`, `[2.9]` and `[3.9]`: the first prints row counts to compare against
the source files, and the other two must return `OK` on every row.

**DuckDB.** Paths inside the scripts are relative to the repository root, so
run them from there:

1. `data/load_into_duckdb.sql` creates the tables and prints the expected row
   counts (fact_sales 1843, dim_customer 13, fact_port_inventory 4872, and so on).
2. `sql/data_quality_checks.sql` runs the seven checks. The fifth reports the
   orphan records above; the others return zero rows.

## A note on the model

The model came before the report pages, and that order was deliberate. A chart
built over a wrong relationship or an average of averages looks correct and is
wrong, so the relationships and the checks came first and the three pages came
after. All relationships are single-direction, the date table is marked as a
date table, and one row-level security role restricts a reader to a single
region.

Built with Snowflake, DuckDB, SQL, Power Query and Power BI.

## Power BI Business Dashboard (`powerbi/`)

Two Power BI workbooks are included in `powerbi/`:

- **`Yihang_Lu_IronOre_Snowflake.pbix`** *(primary)*: Connected directly to `IRON_ORE.MART` views in Snowflake with verified **Query Folding** (`View Native Query` active on column lowercasing) and cloud scheduled refresh configured in Power BI Service.
- **`Yihang_Lu_IronOre_Model.pbix` + `.pbip` project files**: Local CSV-backed version preserved for offline portability and plain-text DAX/M code inspection on GitHub.

### Report Pages (4-Page Executive Layout)
1. **Sales Overview**: Revenue (`27.11bn RMB`), Volume (`29.78M WMT`), Weighted Avg Realised Price (`910.24 RMB/WMT`), Deal Count (`1,843`), monthly revenue vs. 3-month rolling average, top customers, and regional share.
2. **Port & Inventory**: Point-in-time `Closing Stock` (`26.49M`) and `Avg Weekly Stock` (`26.89M`) built with semi-additive DAX logic (preventing weekly snapshot double-counting), plus a Port × Product inventory heatmap.
3. **Pricing & Premium**: Realised Price (`¥910.24`) vs. moisture- and FX-adjusted `Avg Implied Index Price` (`¥804.03`), highlighting lump-grade premiums (`19%–23%`) over fines (`7%–14%`).
4. **Guide & Definitions**: In-report metric glossary and business FAQ for self-service hand-over.
