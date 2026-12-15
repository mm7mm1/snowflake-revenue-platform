# Implementation Status

Concise progress log so work can resume after interruptions. Newest entries first.

## Current state
- Phase: implementation and independent review complete; awaiting approval for cloud execution.
- Branch: `feature/revenue-platform` (main holds the initial scaffold).
- Snowflake/GCP execution: none performed. No cloud credentials used. All cloud work is
  prepared but unverified until run against a personal account with approval.

## Workstreams
| Area | Directory | Status |
|------|-----------|--------|
| Specification | `docs/specification.md` | done (binding contract) |
| Generator, contracts, golden scenarios | `src/srp/generator`, `contracts/`, `tests/golden` | done |
| Local loader + CDC simulation | `src/srp/local`, `src/srp/quality` | done |
| dbt project | `dbt/` | done (DuckDB verified; Snowflake unverified) |
| Snowflake SQL (ingestion, CDC, ops, recovery, security, perf) | `snowflake/` | done (offline lint/parse only) |
| Terraform (Snowflake + GCS) | `terraform/` | done (validate + 22 mock tests) |
| CI/CD | `.github/` | done (ci.yml green on GitHub except pending SQL job rerun) |
| Streamlit demo | `app/` | done (AppTest smoke test) |
| Documentation | `docs/`, `README.md` | done |
| Independent review | n/a | done: 2 reviews, 0 critical, 8 high fixed; open items in docs/limitations.md |

## Decisions log (details in docs/adr)
- One database per environment; schemas per layer; managed access everywhere.
- JSON loaded to RAW as text (COPY transformations do not support TRY_PARSE_JSON); parsing
  and quarantine happen in the CDC step.
- Streams + tasks for RAW -> CLEAN CDC; dbt for modelling; one dynamic table for an
  operational freshness use case only.
- Terraform for account-level objects and RBAC; versioned SQL for data-plane objects.
- Local path: DuckDB + dbt-duckdb + Python simulation of COPY/stream semantics.
- Review fixes (2026-12-15): range replacement for daily incremental facts; explicit CDC
  contract gate with JSON Schema parity test; RAW row identity, idempotent quarantine, replay
  lineage and event retraction; managed CRM schema evolution (task COPY does not support
  table schema evolution); ABORT_STATEMENT with per-file fallback instead of SKIP_FILE;
  provisioner used interactively with SSO/MFA instead of a stored key.

## Next steps
1. Owner merges `feature/revenue-platform` into main (PR) after reading the diff.
2. Cloud execution only after approval: docs/cloud-execution-plan.md.
