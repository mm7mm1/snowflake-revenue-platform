# Testing strategy

The goal is to prove financial correctness and pipeline semantics without cloud credentials,
and to keep everything that needs Snowflake small, explicit and repeatable.

## Test pyramid

| Layer | What it proves | Where | Runs in CI | Needs credentials |
|-------|----------------|-------|-----------|-------------------|
| Unit (Python) | generator determinism and business invariants, contract validation, COPY/stream simulation semantics, verifier logic | `tests/unit/` | yes | no |
| Golden scenarios | transformation logic against results calculated by hand | `tests/golden/`, `tests/e2e` (`-k golden`) | yes | no |
| dbt data tests | keys, grains, relationships, SCD2 interval integrity, financial identities | `dbt/models/**/*.yml`, `dbt/tests/` | yes (DuckDB) | no |
| dbt unit tests | movement classification and discount window rules on mocked inputs | `dbt/models/intermediate/*.yml` | yes (DuckDB) | no |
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

`srp verify-local` compares customer month-end MRR per customer-month (tolerance 1e-6 USD,
both sides round to 6 decimals), MRR movements, payment attempt counts and monthly cash
(tolerance 0.01 USD per month: dbt rounds each converted transaction to 6 decimals, the truth
sums unrounded values).

## Incremental correctness

`test_incremental_cutoffs_equal_full_build_and_truth` loads deliveries in three cut-offs (each
later cut-off contains late files and corrections for earlier periods), runs dbt
incrementally after each, and asserts that every core and mart table equals a full refresh
and the ground truth. A longer manual run (52 cut-offs of 15 days on the tiny profile) gave
identical results except the watermark columns, which differ by design.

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
following are verified only by running against an account: COPY load metadata and
`SKIP_FILE` behaviour, stream offsets and staleness, task graphs and retries, Snowpipe,
schema evolution on the real table, grants and managed access, masking and row access
policies, Time Travel, cloning and UNDROP, dynamic table refresh, query performance and cost.
They are listed with their scripts in [cloud-execution-plan.md](cloud-execution-plan.md).
