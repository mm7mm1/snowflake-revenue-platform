# Metrics

Formal definitions are in [specification.md](specification.md) section 5; dbt docs blocks
(`dbt/models/metric_docs.md`) carry the same text into the column documentation. This page
states what each family of numbers means and where it lives.

## Five different amounts

| Measure | Question it answers | Basis | FX | Model |
|---------|---------------------|-------|----|-------|
| Contracted (MRR, ARR) | What recurring revenue is under contract at a month end? | subscription state | planning rate (constant currency) | `mart_mrr_monthly`, `int_customer_month_end_mrr` |
| Invoiced | What did we bill this month? | invoice `total` by invoice date, excluding `void` | spot, invoice date | `mart_revenue_summary_monthly.invoiced_usd` |
| Collected | What cash came in? | `succeeded` payment attempts by attempt date | spot, attempt date | `collected_usd` |
| Refunds | What cash went back? | refunds by `refunded_at` | spot, refund date | `refunds_usd`, `net_cash_usd` |
| Recognized | What part of invoiced amounts belongs to this month? | straight-line per day over line periods | spot, invoice date | `recognized_revenue_usd` |

They are not expected to reconcile to each other: annual plans invoice twelve months at
once, failed payments delay cash, refunds can relate to earlier months, and MRR uses
planning rates while the others use spot rates. Uncollectible invoices remain in invoiced
but are not recognized.

**Recognized revenue is a simplified allocation for analytics. It is not ASC 606 or IFRS 15
revenue recognition** and must not be used for financial reporting.

## MRR

- Item MRR, local: `round(unit_amount * quantity * (100 - discount_pct) / 100 / interval_months / 100, 6)`.
- Item MRR, USD: `round(item_mrr_local * planning_rate, 6)` with `fx_planning_rates`
  (USD 1, EUR 1.08, GBP 1.27). Constant currency keeps FX moves out of the movement bridge.
- Subscription MRR = sum of item MRR when status is `active` or `past_due`, else 0.
- Valued at the end of each UTC day (`t_d = day + 1 day`) using the latest non-superseded
  event with `occurred_at < t_d`; a discount applies when `start < t_d <= end`.
- Month-end MRR uses the last day of the month; the month containing `as_of_date` is
  valued at `as_of_date` (`is_complete_month = false`).
- ARR = MRR x 12 (a run rate, not revenue).
- All arithmetic is exact decimal; division uses the `decimal_divide` macro, rounding half
  away from zero to 6 decimals on both Snowflake and DuckDB.

## Movements and retention

Customer-level month-end comparison (spec 5.2): `new`, `reactivation`, `expansion`,
`contraction`, `churn` (split `voluntary` / `involuntary`), plus `flat` and `inactive` for
completeness. Starts and cancellations that begin and end inside one month are invisible to
month-end measurement.

| Metric | Definition |
|--------|------------|
| Logo churn rate | churned customers / customers with opening MRR > 0 |
| GRR (monthly) | (opening - churn - contraction) / opening |
| NRR (monthly) | (opening - churn - contraction + expansion) / opening |
| Trailing-12-month NRR | customers with MRR at m-12: sum MRR(m) / sum MRR(m-12) |
| Trailing-12-month GRR | same base: sum min(MRR(m), MRR(m-12)) / sum MRR(m-12) |
| Cohort logo retention | customers with MRR > 0 at k / cohort size |
| Cohort net revenue retention | cohort MRR at k / cohort starting MRR |

Rates are NULL when the denominator is zero. Reactivation is excluded from NRR because
reactivated customers are not in the opening base.

## Payments

| Metric | Definition |
|--------|------------|
| Payment failure rate | failed attempts / all attempts, by attempt month |
| First-attempt failure rate | invoices whose attempt 1 failed / invoices with an attempt 1 |
| Dunning recovery rate | of invoices whose attempt 1 failed in the month, share with latest status `paid` |

Dunning recovery for recent months is provisional while retries are still scheduled.

## Verification

- `data/truth/` (generator state, independent of event processing):
  `customer_month_end_mrr.csv` vs `int_customer_month_end_mrr`, `monthly_cash.csv` vs
  `mart_revenue_summary_monthly`, `payment_attempts_monthly.csv` vs
  `mart_payment_health_monthly`.
- `tests/golden/expected_*.csv`: hand-calculated scenarios.
- dbt singular tests enforce the movement identity, opening = previous closing, movement
  totals per customer, snapshot vs month-end equality, invoice line totals, refund caps and
  RAW line accounting.
