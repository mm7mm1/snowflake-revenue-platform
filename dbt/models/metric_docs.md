{% docs mrr_usd %}
Monthly recurring revenue in USD at **constant currency**: local amount x the planning rate
in seed `fx_planning_rates`, so FX moves never appear as expansion or contraction.
Per item: `round(unit_amount * quantity * (100 - discount_pct) / 100 / interval_months / 100, 6)`,
then `round(item_mrr_local * planning_rate, 6)`; summed over items. Only `active` and
`past_due` subscriptions contribute; `trialing` and `canceled` contribute 0. Exact decimal
arithmetic, rounded half away from zero. Specification 5.1.
{% enddocs %}

{% docs arr_usd %}
Annual run rate: MRR x 12 at constant currency. Not a revenue figure.
{% enddocs %}

{% docs month_end_valuation %}
Month-end values are the state at the end of the last UTC day of the month: the
non-superseded event with the greatest `(occurred_at, entity_version)` and
`occurred_at < last_day + 1 day`. The month that contains `as_of_date` is valued at
`as_of_date` and flagged `is_complete_month = false`.
{% enddocs %}

{% docs mrr_movement_type %}
Customer-level classification of the change from the previous month end (`opening`) to this
month end (`closing`), specification 5.2:
`new` (opening 0, closing > 0, never had MRR at an earlier month end),
`reactivation` (opening 0, closing > 0, had MRR at an earlier month end),
`expansion` (closing > opening > 0), `contraction` (0 < closing < opening),
`churn` (opening > 0, closing 0), `flat` (opening = closing > 0), `inactive` (both 0).
Changes that start and end within one month are not visible at month ends.
{% enddocs %}

{% docs churn_type %}
For churn rows only: `involuntary` when every subscription that contributed MRR at the
previous month end has ended with `cancellation_reason = 'payment_failed'`, otherwise
`voluntary`.
{% enddocs %}

{% docs logo_churn_rate %}
Churned customers / customers with MRR > 0 at the previous month end.
{% enddocs %}

{% docs gross_revenue_retention %}
Monthly GRR = (opening - churn - contraction) / opening. Never above 1.
{% enddocs %}

{% docs net_revenue_retention %}
Monthly NRR = (opening - churn - contraction + expansion) / opening. Reactivation is
excluded because reactivated customers are not in the opening base.
{% enddocs %}

{% docs trailing_12m_nrr %}
Sum over customers with `customer_mrr(m-12) > 0` of `customer_mrr(m)` divided by the sum of
their `customer_mrr(m-12)`. NULL for the first twelve months.
{% enddocs %}

{% docs trailing_12m_grr %}
Same base as trailing-12-month NRR; numerator `sum(min(customer_mrr(m), customer_mrr(m-12)))`.
{% enddocs %}

{% docs invoiced_usd %}
Sum of invoice `total` for invoices dated in the month (the provider sets `invoice_date` at
finalization), excluding invoices whose latest status is `void`; USD at the spot rate of the
invoice date.
{% enddocs %}

{% docs collected_usd %}
Sum of `amount` of `succeeded` payment attempts made in the month; USD at the spot rate of
the attempt date. Cash, not revenue.
{% enddocs %}

{% docs refunds_usd %}
Sum of refunds with `refunded_at` in the month; USD at the spot rate of the refund date.
{% enddocs %}

{% docs recognized_revenue_usd %}
Simplified recognition, **not** ASC 606 / IFRS 15 compliant: each line of an invoice that is
neither `void` nor `uncollectible` is spread straight-line per day over
`[period_start, period_end)` (proration lines over their own period) and converted at the
invoice-date spot rate. Daily allocation is by calendar date of the period bounds.
{% enddocs %}

{% docs payment_failure_rate %}
Failed payment attempts / all payment attempts in the month (by attempt date).
{% enddocs %}

{% docs first_attempt_failure_rate %}
Invoices whose attempt 1 in the month failed / invoices with an attempt 1 in the month.
{% enddocs %}

{% docs dunning_recovery_rate %}
Of the invoices whose first attempt failed in the month, the share whose latest status is
`paid`. Recent months are not final while dunning is still running.
{% enddocs %}

{% docs customer_key %}
Point-in-time surrogate key of the `dim_customer` version valid at the fact's timestamp
(event facts) or at the end of the fact's day (daily facts). `'-1'` is the unknown member
used when no version exists (for example a customer whose billing events were quarantined).
{% enddocs %}

{% docs source_watermark %}
Maximum `_cdc_processed_at` of the source events visible to the run that wrote the row.
The next incremental run recomputes every day affected by rows loaded after it. Watermark
columns record run state, so they are the only columns that may differ between an
incremental and a full-refresh build.
{% enddocs %}

{% docs crm_watermark %}
Maximum `RAW.CRM_ACCOUNTS._ingested_at` visible to the run that wrote the row. Kept separate
from the billing watermark because CRM is loaded by a different process with its own commit
order.
{% enddocs %}
