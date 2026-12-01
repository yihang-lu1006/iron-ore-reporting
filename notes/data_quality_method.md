# Finding the errors that don't error

> Yihang (Eric) Lu · December 2026
> Companion to `sql/build_mart.sql` (RAW → STAGING → MART) and
> `sql/data_quality_checks.sql`.

Most data bugs I hit on this project did not throw an error. The query ran,
the row count looked sane, and the number was wrong. A loud failure costs an
afternoon; a silent one ships to a dashboard and gets quoted in a meeting.

This note is the method I ended up with for catching the silent ones. It is
written as a checklist because that is how it gets used, but the order and
the reasoning behind each step matter more than the list.

---

## The failures this method was built from

Every row below is a real defect from this project. None of them raised an
error, and most of them produced output that looked entirely plausible.

| What happened | How wrong | How it was caught |
|---|---|---|
| `02-Jan-26` parsed under a zh-CN locale | read as **2002-01-26** | year-range check |
| The same string parsed by Snowflake's AUTO inference | read as **0026-01-02**, *not* NULL | year-range check |
| `"9.43%"` auto-typed on import | became **0.0943** — out by 100× | value-range check |
| Stock snapshots summed across time | total **~88×** the real figure | business knowledge: stock is not additive over time |
| Year-on-year comparing 8 months against 12 | **−32.11%** instead of **+0.40%** | reconciliation against a like-for-like figure |
| A weighted average borrowing the wrong denominator | **7.43 days** credit on detail rows, correct grand total | the number could not be read aloud as a sentence |
| Unit price computed per row, then averaged | out by ~1 RMB/t ≈ **15m RMB** | reconciliation against total ÷ total |
| Bidirectional filtering added to one relationship | customer counts became **13/14** — i.e. plausible | cross-checking against the source data |
| Duplicate sale ID in an incoming batch | would have double-counted **31.8m RMB** | row-count conservation |
| A decimal point shifted one place | amount out by **10×** | *nothing caught it* — see "What this does not catch" |

Two patterns run through the list. First, the dangerous errors are the ones
that look like normal numbers; the ones that look obviously broken get fixed
immediately and cost nothing. Second, almost none of them were caught by a
generic check. They were caught by reconciliation against an independently
known figure, or by someone knowing what the number means.

---

## Two phases, and why they overlap

The method splits in two. The split is not about which checks to run — the
checks overlap — but about what question is being asked.

| | Question | Output | Runs against |
|---|---|---|---|
| **Investigate** | *How should I write this transform?* | a design decision | the raw, untyped layer |
| **Verify** | *Did the transform I wrote do what I intended?* | pass / fail | the typed layer |

The consequence worth stating explicitly:

> **An investigation result may be non-zero — that is the point of running it.
> A verification result must be zero — a non-zero one is an incident.**

The same count of two unparseable dates is a *finding* during investigation
and a *failure* during verification. If a known-bad row is loaded anyway, the
verification that covers it will fail forever, and one of two things happens:
the expected value gets edited to match reality, which kills that check, or
people get used to seeing it red, which kills all of them. A permanently red
light is worse than no light, because it looks like monitoring.

Everything bad must therefore be fixed, flagged, quarantined or blocked
before load — which is what the four dispositions below are for.

---

## Phase 1 — Investigate (against RAW, before transforming)

Five checks. Trim the list to the table: a check that cannot return a
non-zero value on a given table should not appear in that table's list, or it
becomes ritual.

1. **`SELECT *`, with a question in mind.** Not "have a look". Looking
   without knowing what you are looking for finds only the obvious.
2. **Empty values: `NULL` or empty string?** After conversion both are NULL
   and the distinction is gone forever. Note that missing data often arrives
   disguised as text — `N/A`, `-`, `TBD`, a single space — which an
   is-null check cannot see at all.
3. **Leading and trailing whitespace** (`COUNT_IF(col <> TRIM(col))`).
   Whitespace is invisible on screen, and once the transform applies `TRIM`
   this check is structurally guaranteed to return zero — not because the
   data is clean, but because it was just flattened.
4. **Castability — using the exact type the transform will use.** Probing
   with a wide type and then writing a narrow one means the investigation
   passes and the load fails.
5. **Baselines**: row count, distinct counts. These become the expected
   values in phase 2.

Checks 2 and 3 do not survive into verification. That is precisely why they
have to happen here.

### Plus three questions, per table

The five checks above are generic and, in this project, never once returned
a non-zero value. The checks that actually found things came from answering
these:

**What does one row represent?** Fill in the blank: *one row = one ____*. The
answer has to be complete. "Port information" generates no checks; "one row =
one port" immediately yields *port ID must be unique, and there should be 8*.
For the inventory table, "one row = one date × one port × one ore grade"
yields a completeness test — 87 Fridays × 8 ports × 7 grades = 4,872 — and
that test is what proves there are no holes. The 88× inventory error traces
directly back to a grain that was never stated precisely.

**Which values have a business range or a fixed set?** Percentages cannot
exceed 100. Dates must fall in the period the data claims to cover. A
category column with three known values should not suddenly have four.
Note the asymmetry: an upper bound set too loosely misses real defects, but a
lower bound set too tightly generates false alarms — and false alarms are how
checks die. Lump ore is considerably drier than fines, so a moisture floor
calibrated on fines would reject legitimate lump cargoes every month until
somebody switched the check off.

**What should be true between this table and others?** Referential integrity,
in both directions. Facts pointing at non-existent dimension members are an
error. Dimension members that never appear in any fact are usually not an
error, but they produce blank rows in reports, and "no data" needs to be
distinguishable from "data lost".

---

## Phase 2 — Verify (against STAGING/MART, after transforming)

Three layers, and the order matters.

1. **Row and total reconciliation** — against the source layer, and against
   any independently known figure.
2. **Conversion failures** — `TRY_CAST` returns NULL rather than raising, so
   failures are silent unless counted.
3. **Value ranges, uniqueness, completeness** — values that converted
   successfully but cannot be right.

Layer 3 depends on layer 2 passing. A NULL in any operand makes a comparison
UNKNOWN rather than FALSE, so `COUNT_IF` does not count it: a row that failed
conversion is invisible to every range check applied to it.

Two things only verification can do, because they need both layers to exist:
source-to-target reconciliation, and reconciliation against external figures.
The second is much stronger than the first. Confirming `SUM(AMOUNT_RMB)` is
unchanged between layers proves the transform did not break anything.
Confirming it equals the figure the Power BI model independently produces —
27,106,012,244.79 — proves two entirely different code paths agree. The
inventory total, 2,339,417,586, does the same job for the snapshot data.

The whole layer is written as a single `UNION ALL` returning
`table · check · actual · expected · status`, so the state of the pipeline is
one result set that is either all-OK or not. Verification scattered through a
script gets scrolled past; worse, in a notebook-style interface only the last
result is displayed, so intermediate checks run and are never seen.

---

## When something is wrong: four dispositions

There are four things to do with a bad row, and a fifth that is never
acceptable.

| | What it means | When |
|---|---|---|
| **Fix** | correct it in the transform | the rule is unambiguous — strip a `%`, strip thousands separators, trim whitespace |
| **Flag** | load it, carry a marker | suspicious, but it will not corrupt any figure |
| **Quarantine** | divert it to a reject table | it would corrupt a figure |
| **Block** | fail the pipeline | the batch is wrong enough that continuing is worse than stopping |

The fifth, which is never acceptable, is **dropping rows silently** —
`WHERE TRY_CAST(...) IS NOT NULL`, or Power Query's *Remove Errors*. It
produces a clean-looking result, a total that is short by an unknown amount,
and no way to find out by how much.

**"Ask the data owner" is not a disposition.** It is the right next action
for a genuinely ambiguous row — a negative amount might be a credit note, not
a typo — but the answer arrives next week and the pipeline runs tonight.
Waiting without choosing is the same as loading it.

The choice between flag and quarantine reduces to one question: **will this
row corrupt a figure somebody reads?** A missing moisture reading does not —
the amount, tonnage and counterparty on that row are all sound, and dropping
it would understate revenue. A moisture reading of 45% does, because it is a
valid number that will be used in arithmetic. A NULL is honest about not
knowing; a wrong value is not, and is the more dangerous of the two.

### Conservation

```
rows in  =  rows loaded  +  rows rejected
```

This is the only thing separating quarantine from silent loss. Rows may be
removed, but they have to turn up somewhere else, and the two sides have to
add up.

Enforcing it by remembering to check is fragile. Enforcing it structurally is
not: classify every row once, then route on the classification.

```sql
-- one pass assigns at most one reason per row; NULL means it is clean
CASE WHEN <range violation>  THEN 'out of range'
     WHEN <negative amount>  THEN 'negative amount'
     WHEN ROW_NUMBER() OVER (PARTITION BY <key> ORDER BY <tiebreak>) > 1
                             THEN 'duplicate key'
END AS REJECT_REASON
```

The target table takes `REJECT_REASON IS NULL`, the reject table takes
`IS NOT NULL`. The two are strictly complementary, so conservation holds by
construction rather than by discipline. An earlier version of this filtered
the target table by *key* against the reject table, which removed both copies
of a duplicated key and lost a row — the conservation check is what caught it.

The reject table keeps the original untyped values alongside the reason and a
timestamp. Once a value has been through `TRY_CAST` its original text is gone,
and "`SH202609008` failed" is far less useful to whoever has to fix it than
"`02_fact_sales.csv` line 847 failed".

---

## Types as the first range check

In Snowflake, data types and `NOT NULL` are the only constraints actually
enforced — `PRIMARY KEY`, `UNIQUE` and `FOREIGN KEY` are metadata only, and
`CHECK` is not supported at all. Verification queries are therefore not a
nice-to-have on this platform; they are the only line of defence.

Given that, the type declaration is worth treating as the earliest and
cheapest range check. Precision does not affect storage or performance here,
so declaring a narrow type buys exactly one thing: it demotes an
out-of-range value into a conversion failure, which layer 2 counts.

Two rules for `NUMBER(p, s)`:

- **Scale comes from the data** — the precision the business actually
  reports. RMB to two places, FX rates to four, assay percentages to whatever
  the certificate states. Declaring too few decimals rounds silently; too few
  integer digits raises an error. The asymmetry is worth internalising,
  because only one of those two tells you about itself.
- **Precision comes from the business** — the largest value the quantity can
  take, not the largest value in today's sample. An assay percentage cannot
  exceed 100, so three integer digits, giving `(4,1)`, `(5,2)`, `(7,4)` for
  columns reported to one, two and four decimals. Sizing from the sample is
  how `NUMBER(3,2)` — maximum 9.99 — ends up on a column whose values are
  simply all below 10 today.

And one rule across tables: **the same column name, or the same quantity
under two names, takes the same type everywhere**. Not tidiness — Power BI
refuses to build a relationship between a text column and a numeric one, so
an inconsistent key is a failure at the point of use, long after it was
introduced.

---

## What this does not catch

A method is only useful alongside its limits.

**The generic checks have never found anything here.** Null counts,
whitespace counts and castability have returned zero on every table in this
project. They stay because they are nearly free and because the first dirty
file will trip them — but a clean sweep of them means nothing on its own.

**A check that always returns zero may be checking for something that cannot
occur.** The index price series has no gaps beyond weekends — not even for
New Year's Day. Real Platts data, assessed on Singapore business days, would
be missing fifteen to twenty weekdays a year. Output that is too clean is
itself a finding: either the data is synthetic, or the check is not looking
at what you think it is.

**Internal consistency is a separate problem.** A deliberately corrupted row
in the test batch — amount out by a factor of ten, decimal point in the wrong
place — passed every layer. It converts, it is positive, the date is in
range, the key is unique, the counterparty exists. Catching it requires
knowing that the columns are related:

```
index USD/dry tonne  ×  FX  ×  (1 − moisture)  ×  wet tonnes  ≈  amount RMB
```

The index is quoted per dry tonne; cargo is sold wet. That identity is a
business fact, not a schema property, and no amount of generic checking will
discover it. Rows that fail it are either priced at a premium or discount —
which is normal — or wrong, and telling those apart is a conversation with
whoever owns the data.

Which is the general shape of it: the checks that matter are the ones that
require knowing what the numbers mean.
