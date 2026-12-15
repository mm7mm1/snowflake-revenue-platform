# Testing strategy

The goal is to prove financial correctness and pipeline semantics without cloud credentials,
and to keep everything that needs Snowflake small, explicit and repeatable.

## Test pyramid

| Layer | What it proves | Where | Runs in CI | Needs credentials |
|-------|----------------|-------|-----------|-------------------|
| Unit (Python) | generator determinism and business invariants, contract validation and gate/contract parity, COPY/stream simulation semantics, replay and retraction, verifier logic | `tests/unit/` | yes | no |
| Golden scenarios | transformation logic against results calculated by hand | `tests/golden/`, `tests/e2e` (`-k golden`) | yes | no |
| dbt data tests | keys, grains, relationships, SCD2 interval integrity, RAW line accounting; identity tests as regression guards | `dbt/models/**/*.yml`, `dbt/tests/` | yes (DuckDB) | no |
| dbt unit tests | movement classification, discount window rules, revenue recognition on cancellation, on mocked inputs | `dbt/models/intermediate/*.yml`, `dbt/models/marts/_marts.yml` | yes (DuckDB) | no |
| End-to-end | generated data through load, CDC and dbt equals ground truth; incremental equals full refresh; failure scenarios | `tests/e2e/` (marker `e2e`) | yes | no |
| Infrastructure | Terraform validity and policy assertions with mock providers; SQL parses in the Snowflake dialect | `terraform/**/tests`, `snowflake/.sqlfluff` | yes | no |
| Secret scanning | no credentials in the tree or history | `.gitleaks.toml` | yes | no |
| Snowflake integration | migrations apply, grants behave (positive and negative), dbt builds on Snowflake, reconciliation holds | `snowflake/tests/`, `deploy-snowflake` workflow | manual, approved | yes (OIDC) |

## Independent oracles

Financial results are checked against sources that do not share code with the dbt models:

1. **Golden scenarios** (`tests/golden/`): a dozen customers, each isolating one behaviour
   (annual normalization, mid-cycle upgrade with proration, downgrade at period end,
   immediate cancellation with partial refund, dunning recovery, involuntary churn,
   reactivation, discount expiry, duplicate + late + corrected events). Expected month-end
   MRR, movements and monthly totals were calculated by hand; the arithmetic is in
   `tests/golden/README.md`. `tests/golden/mrr_oracle.py` replays the same events with an
   independent implementation that imports nothing from the generator or dbt.
2. **Generator ground truth** (`data/truth/`): written from the simulation state, not from
   the emitted events. A unit test replays the clean events through a separate state machine
   and must reproduce the truth exactly, so a mismatch in the e2e test points at the pipeline,
   not at the generator.

`srp verify-local` recomputes MRR, movements, retention (cohort, monthly and trailing
12 months), payment failure rate and cash from the truth files in plain Python; checks and
tolerances are listed in [metrics.md](metrics.md#verification). A check that cannot run
fails instead of passing silently.

The singular dbt identity tests (movement bridge, movements sum to closing, opening equals
previous closing) hold by construction because movements are derived from closing and
opening. They are kept as cheap regression guards (NULLs, missing months, refactoring
mistakes); they are not evidence that a formula is right. That evidence comes from the
oracles above.

## Contract gate parity

`tests/unit/contracts/test_contract_parity.py` mutates one field per rule of the gate table
(spec 3.2) and requires both the local CDC gate (`srp.local.contract`) and `srp contracts`
(JSON Schemas in `contracts/` plus the cross-field rules JSON Schema cannot express:
equal item intervals, period order, discount end after start) to reject it. JSON Schema
"integer" is narrowed to integer literals, as in the gate.

## Incremental correctness

Every incremental e2e step must equal a full refresh, and the date each daily fact starts
from must equal the earliest changed date:

- `build_and_check_reprocess_from` parses the `incremental_reprocess_from(...) = <date>` log
  line of each fact and compares it with the minimum of the candidates of spec 4.1,
  recomputed from warehouse rows (rows loaded after the stored watermarks, day after the last
  stored day, `as_of_date - lookback`). The local safety margin is 0, so the margin cannot
  mask a missed change.
- `test_late_subscription_changes_and_corrections` stops before the late file with the largest
  lag and requires its subscription date to be the strict minimum, then loads the rest and
  compares with the full build and truth.
- `test_late_cancellation_empties_trailing_days` (golden data, fixed `as_of_date`) cancels
  every active subscription late so trailing days become empty; the incremental result must
  equal a full refresh and start at the cancellation date.
- `test_retraction_reprocesses_and_matches_full_refresh` retracts one billing and one usage
  event and checks both facts.
- `tests/e2e/test_customer_retraction.py` covers changes of customer history: a retracted
  customer event (the case of the external review), a back-dated `customer.updated` and its
  retraction, a CRM link that arrives months after the account, an unrelated invoice event
  and its retraction (no usage row may change), and the upgrade of a fact that was built
  before `billing_retraction_watermark` existed. Each compares with a full refresh.
- `tests/e2e/test_atomic_publication.py` makes the insert fail after the delete and requires
  every stored row to survive, then converge. It also renders the Snowflake block, checks
  that it is one statement that parses, and that `snowflake/tests/atomic_publication_test.sql`
  contains exactly that block. The Snowflake runtime behaviour is not covered locally.
- Mutation check (run manually 2026-12-15): removing the subscription-events change source
  from `dbt/macros/change_sources.sql` made `test_late_subscription_changes_and_corrections`
  and `test_late_cancellation_empties_trailing_days` fail (logged date later than expected);
  restoring it made them pass.

Replay and backfill: `test_replay_of_a_corrected_event_restores_truth` corrupts a genuine
event, shows the marts diverge from truth, replays the corrected line and requires a green
build that matches truth; `test_force_reload_keeps_dbt_green` reloads every file with FORCE.
`test_historical_as_of_date_builds` rebuilds with a mid-window `as_of_date`.

## Running the tests

```bash
make test        # unit tests, no dbt
```

```bash
make test-e2e    # generator -> load -> CDC -> dbt -> verify, plus failure scenarios
```

```bash
make run-local   # one full local pipeline run with the small profile
```

```bash
make tf-test     # Terraform tests with mock providers
```

## What the local tests cannot prove

The DuckDB simulation reproduces documented Snowflake semantics but is not Snowflake. The
following are verified only by running against an account: COPY load metadata,
`ABORT_STATEMENT` with the per-file fallback, Snowpipe `SKIP_FILE` on a table with streams, stream offsets and staleness, task graphs and retries, Snowpipe,
schema evolution on the real table, grants and managed access, masking and row access
policies, Time Travel, cloning and UNDROP, dynamic table refresh, query performance and cost.
They are listed with their scripts in [cloud-execution-plan.md](cloud-execution-plan.md).
