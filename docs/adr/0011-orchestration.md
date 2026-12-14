# ADR 0011: Snowflake tasks for ingestion, scheduled CI job for dbt

Status: Accepted

## Context
Ingestion and CDC must run close to the data; dbt needs a runner. Options for dbt: an
external orchestrator (Cloud Composer/Airflow), a container job (Cloud Run Jobs + Cloud
Scheduler), dbt Projects on Snowflake, or a scheduled GitHub Actions workflow.

## Decision
- Ingestion and CDC: Snowflake task graphs (ADR 0001, 0002).
- dbt: the `deploy-snowflake` GitHub Actions workflow runs `dbt build` for an environment
  on demand with an approval gate; a schedule can be enabled for dev. Authentication uses
  workload identity federation (OIDC) for a `TYPE = SERVICE` user, so no long-lived Snowflake
  secret is stored.
- Airflow/Composer was rejected as disproportionate for one DAG; Cloud Run Jobs are the
  documented next step if a GCP-native runner is required.

## Consequences
- GitHub schedules are best-effort (minutes of delay), acceptable for daily/hourly marts in a
  portfolio environment, not for a production SLA.
- Coupling between ingestion and dbt is through data (freshness checks on sources), not
  through a shared scheduler.
