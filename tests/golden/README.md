# Golden scenarios

Hand-authored oracle for the transformation logic (docs/specification.md section 7). Twelve
named customers `cus_g00001` ... `cus_g00012`, one behaviour each, window 2024-01-01 to
2024-08-31.

| File | Content |
|------|---------|
| `landing/` | Source files in the layout of spec section 2, valid against `contracts/` |
| `landing/_manifests/deliveries.jsonl` | Deliveries in delivery order |
| `expected_customer_month_end_mrr.csv` | `customer_id,month,mrr_usd`, every month from the creation month to 2024-08 (86 rows) |
| `expected_mrr_movements.csv` | `month,customer_id,movement_type,amount_usd`, amounts positive as in spec 5.2 |
| `expected_mrr_monthly.csv` | `month,opening,new,expansion,contraction,churn,reactivation,closing,customers` |
| `build_landing.py` | Serializes the hand-specified events below into `landing/` |
| `mrr_oracle.py` | Independent replay used by tests; shares no code with `srp.generator` |

The three `expected_*.csv` files were typed by hand from the arithmetic below. Neither the
generator nor the oracle wrote them; `tests/golden/test_golden_scenarios.py` checks that the
oracle replaying `landing/` agrees with them and that the landing files satisfy the contracts.

Regenerate the landing files after changing a scenario (then update the arithmetic and the
expected files by hand):

```
uv run python tests/golden/build_landing.py
```

## Rules used (spec section 5)

- Month-end evaluation instant `t_d` = midnight that ends the last day of the month
  (for May: `2024-06-01T00:00:00Z`). The state is the latest event with
  `occurred_at < t_d`.
- `item_mrr_local = round(unit_amount * quantity * (100 - percent_off) / 100 / interval_months / 100, 6)`,
  `item_mrr_usd = round(item_mrr_local * planning_rate, 6)`, ROUND_HALF_UP.
- Planning rates: USD 1.000000, EUR 1.080000, GBP 1.270000. Spot FX does not affect MRR.
- Only `active` and `past_due` subscriptions count; `trialing` and `canceled` count 0.
- A discount applies when `start < t_d` and (`end` is null or `end >= t_d`).
- List prices (minor units, monthly): starter USD 1900 / GBP 1500, growth USD 4900,
  scale USD/EUR 9900, premium_support USD 29900; growth annual USD/EUR 49000.

## Customer arithmetic

| Customer | Scenario | Arithmetic | Month-end MRR (USD) |
|----------|----------|-----------|---------------------|
| g01 | Monthly new, starter x5 USD from 2024-02-10 | 1900 x 5 / 100 = 95.00 | Feb-Aug 95.000000 |
| g02 | Annual normalization, growth annual x7 EUR from 2024-01-15 | 49000 x 7 / 12 / 100 = 285.8333333 -> 285.833333 EUR; x 1.08 = 308.69999964 -> 308.700000 | Jan-Aug 308.700000 |
| g03 | Mid-cycle tier upgrade growth x4 -> scale x4 on 2024-03-20 | Jan-Feb 4900 x 4 / 100 = 196.00; from Mar 9900 x 4 / 100 = 396.00 | Jan-Feb 196, Mar-Aug 396 |
| g04 | Downgrade at period end: scale x10 + premium support -> scale x6 + premium support from 2024-05-01 | 990.00 + 299.00 = 1289.00; 594.00 + 299.00 = 893.00 | Feb-Apr 1289, May-Aug 893 |
| g05 | Cancel at period end, starter x3 GBP; requested 2024-04-02, ends 2024-04-20 | 1500 x 3 / 100 = 45.00 GBP x 1.27 = 57.15 | Jan-Mar 57.15, Apr-Aug 0 |
| g06 | Immediate cancel of growth annual x2 USD on 2024-05-10 with prorated refund | 49000 x 2 / 12 / 100 = 81.6666667 -> 81.666667 | Jan-Apr 81.666667, May-Aug 0 |
| g07 | Renewal 2024-04-29 fails, first retry 2024-05-02 succeeds; starter x2 from 2024-03-29 | 1900 x 2 / 100 = 38.00; past_due at the April month end still counts | Mar-Aug 38 |
| g08 | Involuntary churn: growth x3 from 2024-01-25, renewal 2024-05-25 fails 4 times (05-25, 05-28, 05-30, 06-01), canceled `payment_failed` 2024-06-01 | 4900 x 3 / 100 = 147.00; past_due at the May month end | Jan-May 147, Jun-Aug 0 |
| g09 | Immediate cancel 2024-03-15 (starter x4), new subscription starter x6 on 2024-06-03 | 1900 x 4 / 100 = 76.00; 1900 x 6 / 100 = 114.00 | Jan-Feb 76, Mar-May 0, Jun-Aug 114 |
| g10 | WELCOME20 2024-03-01 to 2024-06-01 on growth x5 | 4900 x 5 x 80 / 100 / 100 = 196.00; May: `end` 06-01 >= `t_d` 06-01, still discounted; June: 245.00 | Mar-May 196, Jun-Aug 245 |
| g11 | Duplicate + late file + correction: scale x8 EUR from 2024-02-14, upgraded to x10 on 2024-04-18; the original upgrade event said x12 and is superseded | 9900 x 8 / 100 = 792.00 EUR x 1.08 = 855.36; 9900 x 10 / 100 = 990.00 x 1.08 = 1069.20 (x12 would give 1283.04) | Feb-Mar 855.36, Apr-Aug 1069.20 |
| g12 | 14-day trial from 2024-04-22, converts to starter x1 on 2024-05-06 | trialing at the April month end = 0; 1900 / 100 = 19.00 | Apr 0, May-Aug 19 |

Invoice details that tests and models can check against:

- g03 proration on 2024-03-20, period 2024-03-05 to 2024-04-05 = 31 days, 16 remaining:
  credit -(19600 x 16 / 31) = -10116.13 -> -10116, charge 39600 x 16 / 31 = 20438.71 -> 20439.
- g11 proration on 2024-04-18, period 2024-04-14 to 2024-05-14 = 30 days, 26 remaining:
  credit -(79200 x 26 / 30) = -68640, charge 99000 x 26 / 30 = 85800.
- g06 refund: paid 98000, period 2024-01-10 to 2025-01-10 = 366 days, 245 unused after
  2024-05-10: 98000 x 245 / 366 = 65601.09 -> 65601.
- g07 has one failed and one succeeded attempt; g08 has four failed attempts and its
  invoice ends `uncollectible`.

## Movements (spec 5.2)

| Month | Movements | Sum check |
|-------|-----------|-----------|
| 2024-01 | new: g02 308.700000, g03 196, g05 57.15, g06 81.666667, g08 147, g09 76 | new 866.516667 |
| 2024-02 | new: g01 95, g04 1289, g11 855.36 | new 2239.36 |
| 2024-03 | expansion g03 396 - 196 = 200; new g07 38, g10 196; churn g09 76 | new 234 |
| 2024-04 | churn g05 57.15; expansion g11 1069.20 - 855.36 = 213.84 | |
| 2024-05 | contraction g04 1289 - 893 = 396; churn g06 81.666667; new g12 19 | |
| 2024-06 | churn g08 147 (involuntary); reactivation g09 114; expansion g10 245 - 196 = 49 | |
| 2024-07, 2024-08 | none | |

## Monthly summary

`closing = opening + new + reactivation + expansion - contraction - churn`:

| Month | Calculation | Closing | Customers with MRR > 0 |
|-------|-------------|---------|------------------------|
| 2024-01 | 0 + 866.516667 | 866.516667 | 6 |
| 2024-02 | 866.516667 + 2239.36 | 3105.876667 | 9 |
| 2024-03 | 3105.876667 + 234 + 200 - 76 | 3463.876667 | 10 |
| 2024-04 | 3463.876667 + 213.84 - 57.15 | 3620.566667 | 9 |
| 2024-05 | 3620.566667 + 19 - 396 - 81.666667 | 3161.900000 | 9 |
| 2024-06 | 3161.9 + 114 + 49 - 147 | 3177.900000 | 9 |
| 2024-07 | no movement | 3177.900000 | 9 |
| 2024-08 | no movement | 3177.900000 | 9 |

Cross-check of the 2024-08 closing from the customer table: 95 + 308.7 + 396 + 893 + 0 + 0 +
38 + 0 + 114 + 245 + 1069.2 + 19 = 3177.9.

## Delivery and anomalies in `landing/`

- Billing: one file per emission day, delivered the next day at 00:10Z
  (`billing_events_<delivered>Z_000.jsonl`). Event ids `evt_g<cc><nnnn>` per customer,
  prices `evt_gp<nnnn>`.
- Duplicate event: the g11 `subscription.created` line is repeated in the next billing
  file; the g11 March `invoice.paid` line is repeated in the same file.
- Late file: the file with the g11 upgrade (named for 2024-04-19 delivery) is delivered on
  2024-05-03, after later files.
- Historical correction: emitted 2024-05-20T09:00:00Z with `supersedes_event_id` = the x12
  upgrade event, same `entity_id`, `occurred_at` and `entity_version`, quantity 10.
- Schema version 1 throughout (the window ends before the generator's 2025-03-01 change).
- CRM: one file per account-creation day plus a g04 segment change (MID_MARKET ->
  ENTERPRISE) on 2024-06-10; CRM has no effect on MRR.
- FX: one file per month (first business day) and a restatement of the 2024-02-01 EUR rate
  (1.080000 -> 1.081000) inside the 2024-03-01 file. FX has no effect on MRR.
- Usage: one hourly file with an identical duplicate of one event.
