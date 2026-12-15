# Known limitations

## Execution status
- No Snowflake or Google Cloud resource has been created. Everything under `snowflake/` and
  `terraform/` is validated offline only (sqlfluff parse/lint, `terraform validate`,
  `terraform test` with mock providers). Grants, task graphs, Snowpipe, schema evolution,
  dynamic table refresh, policies, Time Travel, cloning and performance are unverified until
  the steps in [cloud-execution-plan.md](cloud-execution-plan.md) are executed.
- dbt models compile and run on DuckDB; the Snowflake branches of the cross-database macros,
  the dynamic table materialization, query tags and contract type mapping are unverified.
- No performance or cost figure in this repository is measured on Snowflake; the
  methodology and scripts exist, results tables are empty by design.

## Local simulation
- The DuckDB path reproduces documented Snowflake semantics (COPY load metadata, stream
  offsets, transactional CDC) but is not Snowflake. Differences are listed in
  [local-development.md](local-development.md), for example: local files that failed to load
  are retried on every run, and `_RAW_SEQ` exists only locally.

## Domain and metrics
- Month-end snapshots: a customer who starts and churns within the same month never appears
  in MRR or movements. This is the standard trade-off of month-end MRR.
- Constant-currency MRR uses fixed planning rates; changing them restates history. Spot-rate
  MRR and an FX movement bucket are not implemented.
- Segment and region in `mart_mrr_movements` are point-in-time (as of each month end). The
  company-level identity is exact, but a per-segment identity does not hold in a month where
  a customer moves between segments, because there are no segment transfer buckets.
- Revenue recognition is a straight-line daily allocation of invoice lines at the
  invoice-date rate. It ignores credit notes, contract modifications, variable consideration
  and uncollectible-invoice accounting; it is not ASC 606 / IFRS 15 compliant. Tax is out of
  scope.
- The simulated billing provider supports percent discounts only, one billing interval per
  subscription and per-seat prices. Usage events cover only the last 14 to 90 days of the
  window to keep volumes manageable.

## Reliability
- dbt runs tests after a model is materialized, so a mart can be replaced before its own tests
  fail. Financial identities are therefore tested on intermediate models before marts are
  built, and rollback uses Time Travel; a full write-audit-publish (build into a clone, then
  swap) is not implemented.
- Daily incremental facts are published by one Snowflake Scripting block (delete and insert in
  one transaction, rollback on error). Atomicity is tested on DuckDB only. Snowflake does not
  document whether an anonymous block may contain `BEGIN TRANSACTION`; if it may not, the
  incremental runs fail loudly before changing anything. Verify first with
  `snowflake/tests/atomic_publication_test.sql`
  ([procedure](cloud-execution-plan.md#verifying-atomic-publication)). The guarantee is per
  table: a reader joining both daily facts during a run can see one new and one old.
- `OPS.DBT_RUN_RESULTS.ROWS_AFFECTED` is null for incremental runs of the two daily facts on
  Snowflake, because the block returns a status row instead of a row count.
- The dbt incremental watermark on `CLEAN._CDC_PROCESSED_AT` relies on CLEAN having a single
  serialized writer (the CDC task). Ad-hoc writes to CLEAN outside the procedures break that
  assumption; replays and backfills therefore go through RAW and the stream.
- A payment can be delivered before the `invoice.paid` event of its invoice. A `dbt build` in
  between fails the test of `dq_cash_reconciliation_monthly` (`mismatched_invoices = 0`); the
  next load resolves it. The test stays strict, because a persistent mismatch is a real error.
- Streams that are not consumed within the retention plus `MAX_DATA_EXTENSION_TIME_IN_DAYS`
  (default 14 days) become stale and must be recreated (runbook provided).
- Quarantined records need a manual fix before replay; there is no automatic correction.
  Records that pass the contract gate but are wrong can only be superseded by the provider or
  retracted (`OPS.SP_RETRACT_EVENT`); CLEAN stays insert-only.
- Every deploy re-runs all idempotent migrations, and `V013__tasks.sql` leaves the task graphs
  suspended until `operations/resume_tasks.sql` runs; nothing in the workflow resumes them.
  This is deliberate for a cost-capped test account and would need a resume-and-verify step
  (or versioned migrations with change detection) for a continuously running environment.
- The optional Snowpipe keeps the pipe-only `ON_ERROR = SKIP_FILE`; the COPY documentation
  warns it may not behave as expected on a table with streams, so partial loads are monitored
  (`operations/pipe_status.sql`) rather than prevented.
- Unverified Snowflake assumptions in the procedures (to be checked in the first cloud run,
  [cloud-execution-plan.md](cloud-execution-plan.md)): data errors in a batch COPY surface
  with SQLSTATE class 22 (otherwise the whole batch fails instead of falling back to per-file
  loads); `INFER_SCHEMA` works inside an owner's rights procedure; stream offsets survive
  `ALTER TABLE ... ADD COLUMN`; `METADATA$FILE_LAST_MODIFIED` is UTC.
- Recognized revenue has unit tests but no independent oracle; MRR, movements, retention,
  GRR/NRR, cash and payment health are compared with an oracle computed outside dbt.
- GitHub Actions schedules are best-effort; there is no production orchestrator. OIDC tokens
  for the dbt CI connection are short-lived (about 5 minutes), so long runs rely on
  connection reuse.

## Security and cost
- The RBAC model is checked offline (Terraform mock tests, static tests of the migrations).
  Whether an account enforces it is unverified until `snowflake/tests/permission_tests.sql`
  has run there.
- `SRP_<ENV>_INGEST` may call `SP_LOAD_SOURCE` with `FORCE = TRUE` (the backfill script needs
  it). A misuse reloads files into RAW and costs credits; CDC deduplicates the rows.
- Replay and retraction need `SRP_<ENV>_OWNER`, which can do far more. A team with several
  operators should add a dedicated operator role holding `USAGE` on these two procedures only.
- Masking policies, row access policies and data classification require Enterprise edition;
  they are optional examples and are not applied by default.
- Resource monitors cap warehouses only. Snowpipe (and any serverless feature) needs budgets
  and usage monitoring instead. Creating resource monitors requires `ACCOUNTADMIN`.
- dbt model contracts on Snowflake enforce `not_null` only; other constraints are metadata.
- `SRP_PROVISIONER` holds `MANAGE GRANTS` and `CREATE USER`, so whoever assumes it can grant
  any privilege. It is limited to named administrators with SSO/MFA and no stored key; a
  network policy and authentication policy are recommended in the bootstrap but not applied.
- The optional Enterprise policy post-hook attaches masking after a model is rebuilt, so there
  is a short window in which `MARTS_R` can read unmasked rows of a replaced table.
- The Standard-edition pseudonymisation example (`security/05_standard_edition_alternative.sql`)
  uses unsalted `SHA2` on email addresses, which a dictionary attack can reverse; a keyed HMAC
  with a secret salt would be required before real personal data is used.
- `PAYLOAD_HASH` is computed over the raw line bytes, so a re-delivery of the same event with
  CRLF line endings or a different JSON key order is quarantined as `PAYLOAD_CONFLICT`
  instead of being treated as a duplicate. The synthetic provider never does this.
