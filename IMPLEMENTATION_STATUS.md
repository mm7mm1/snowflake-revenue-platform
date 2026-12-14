# Implementation Status

Concise progress log so work can resume after interruptions. Newest entries first.

## Current state
- Phase: foundation and parallel implementation.
- Branch: `feature/revenue-platform` (main holds the initial scaffold).
- Snowflake/GCP execution: none performed. No cloud credentials used. All cloud work is
  prepared but unverified until run against a personal account with approval.

## Workstreams
| Area | Directory | Status |
|------|-----------|--------|
| Specification | `docs/specification.md` | done (binding contract) |
| Generator, contracts, golden scenarios | `src/srp/generator`, `contracts/`, `tests/golden` | in progress |
| Local loader + CDC simulation | `src/srp/local` | in progress |
| dbt project | `dbt/` | in progress |
| Snowflake SQL (ingestion, CDC, ops, recovery, security, perf) | `snowflake/` | in progress |
| Terraform (Snowflake + GCS) | `terraform/` | in progress |
| CI/CD | `.github/` | pending |
| Streamlit demo | `app/` | pending |
| Documentation | `docs/`, `README.md` | pending |
| Independent review | n/a | pending |

## Decisions log (details in docs/adr)
- One database per environment; schemas per layer; managed access everywhere.
- JSON loaded to RAW as text (COPY transformations do not support TRY_PARSE_JSON); parsing
  and quarantine happen in the CDC step.
- Streams + tasks for RAW -> CLEAN CDC; dbt for modelling; one dynamic table for an
  operational freshness use case only.
- Terraform for account-level objects and RBAC; versioned SQL for data-plane objects.
- Local path: DuckDB + dbt-duckdb + Python simulation of COPY/stream semantics.

## Next steps
1. Integrate generator output with local loader and dbt; run end-to-end.
2. CI workflows, docs, Streamlit.
3. Independent review, fixes, push.
