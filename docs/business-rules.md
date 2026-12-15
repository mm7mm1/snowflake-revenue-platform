# Business rules applied by the models

How the dbt models treat each business situation. Source behaviour is defined in
[specification.md](specification.md) sections 2 and 6; metric formulas in section 5 and
[metrics.md](metrics.md).

## Subscription lifecycle

| Situation | Treatment |
|-----------|-----------|
| Trial (`trialing`) | MRR 0, no invoices. Conversion makes the subscription `active` at `trial_end`; the first month end with MRR > 0 is a `new` movement. |
| Trial expiry | `canceled` with `trial_expired`; the customer never had MRR, so it is neither churn nor a cohort member. |
| Upgrade (tier or seats up) | Effective immediately: the new state is valued from the end of the day of the event. Proration lines (credit negative, charge positive) are invoiced on a `subscription_update` invoice and recognized over their own period. |
| Downgrade (tier or seats down) | Takes effect at `current_period_end`; the source emits the state change at that time, so MRR falls then, not when the downgrade was requested. |
| Cancellation at period end | `cancel_at_period_end = true` keeps full MRR until the `subscription.canceled` event at period end (`change_type` `cancellation_scheduled`, then `canceled`). |
| Immediate cancellation | MRR stops at the end of the cancellation day. The prorated refund of annual plans appears in refunds and net cash, never as negative MRR. Recognition stops at `ended_at`; the unserved remainder net of `subscription_canceled` refunds is recognized in the cancellation month ([metrics.md](metrics.md)). |
| `past_due` | Stays in MRR during dunning (retries at +3, +5, +7 days). Recovery returns to `active` without any MRR movement. After four failed attempts the invoice becomes `uncollectible` and the subscription `canceled` with `payment_failed`. |
| Involuntary churn | A churned customer whose every subscription that contributed MRR at the previous month end ended with `payment_failed`; any other churn is voluntary. |
| Reactivation | A customer returning to MRR > 0 after an earlier month end with MRR (typically a new subscription). The customer keeps its original cohort. |
| Plan or subscription switch | Measured at customer level: switching plans or replacing one subscription by another within a month is expansion or contraction, not churn + new. |
| Add-on (`premium_support`) | Contributes MRR like any item; never labels the subscription (the base plan with the highest tier does). |

## Discounts

- A discount applies to every item while `start <= t < end` (`end` NULL for `forever`).
- Daily and month-end MRR evaluate the discount just before midnight ending the day, so a
  discount ending at `2024-06-01T00:00:00Z` still applies to the 31 May month end.
- `WELCOME20` (20 %, 3 months) expiring raises MRR; it is an `expansion` movement, because
  contracted recurring revenue did increase.
- Invoices carry discounts per line (`discount_amount`); invoiced amounts are net of them.

## Currency

- MRR and its movements use constant planning rates (seed `fx_planning_rates`), so FX
  moves never create expansion or contraction. Changing a planning rate restates history
  and requires a full refresh of the daily snapshot.
- Invoiced, collected, refunded and recognized amounts use the spot rate of their
  transaction date. Weekend and holiday gaps carry the last published rate forward; a
  restated `rate_date` uses the latest `published_at`. USD is 1.
- A transaction dated before the first published rate gets no USD value and fails the
  `not_null` tests instead of being converted with a guessed rate.
- Prices exist per currency and are never FX-converted; grandfathered prices keep their
  `price_id`.

## Corrections, late and duplicate data

- Duplicates are removed upstream (one CLEAN row per `event_id`, first delivered copy wins).
- An event referenced by any `supersedes_event_id` is excluded everywhere; the correction
  carries the same `occurred_at` and `entity_version`, so history is recomputed in place.
- State is always ordered by `(occurred_at, entity_version)`, never by arrival.
- Late events and corrections trigger reprocessing of every affected day in the
  incremental models (see [data-model.md](data-model.md)); results equal a full refresh.
- `as_of_date` bounds every time series and every fact (invoices, payments, refunds,
  subscription events, daily facts). One macro (`get_as_of_date`) defines it: the dbt var if
  set, else the latest `occurred_at` date among CLEAN billing rows committed before the dbt
  invocation started (`_cdc_processed_at <= run_started_at`), so all models of one
  invocation agree even if CDC commits meanwhile. Production deploys should pass it
  explicitly. The month that contains it is reported as incomplete.

## Customers and reference data

- CRM data can arrive days after the billing customer: segment and region are `UNKNOWN`
  until then, and the customer still appears in every mart.
- A CRM account marked deleted keeps its last attributes with `is_crm_deleted = true`.
- Facts that reference a customer without any dimension version (for example a customer
  whose billing events were quarantined) point to the unknown member `'-1'`.

## Account health (`mart_account_health`)

Rule-based, for prioritising follow-up; not a predictive model. Evaluated at `as_of_date`:
`inactive` (no MRR), `at_risk` (an open invoice in dunning, or no usage in the last 30
days), `watch` (a failed payment in the last 90 days, or fewer than 4 active usage days in
30), otherwise `healthy`.

## Dunning queue (`mart_dunning_queue`)

Invoices whose latest state is `open` with at least one attempt and a scheduled
`next_payment_attempt`. `amount_due_usd` uses the latest published spot rate (operational
prioritisation, not reporting). On Snowflake it is a dynamic table with a one-hour target
lag, so it follows CDC without waiting for the batch dbt run and its quality gate.
