# ADR 0010: Warehouse-backed tasks instead of serverless tasks in dev/test

Status: Accepted

## Context
Tasks can run on a user-managed warehouse or serverless compute. Serverless tasks avoid the
60-second minimum billing on resume and auto-size, but they are not covered by resource
monitors and need the account-level `EXECUTE MANAGED TASK` privilege.

## Decision
Dev and test tasks run on `SRP_<ENV>_INGEST_WH` (XSMALL, auto-suspend 60 s), so every
credit they use is capped by the environment resource monitor. Billing COPY and CDC share one
task graph run, so one warehouse resume serves both.

## Consequences
- Hourly runs pay at least 60 s per resume; at XSMALL that is bounded and predictable
  (docs/cost-management.md).
- For production, serverless tasks are worth re-evaluating once runtime statistics exist,
  together with budgets for serverless spend.
