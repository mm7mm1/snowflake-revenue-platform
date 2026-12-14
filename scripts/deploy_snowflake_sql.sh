#!/usr/bin/env bash
# Applies the versioned Snowflake SQL in snowflake/migrations with Snowflake CLI.
#
# Every migration is idempotent (IF NOT EXISTS for stateful objects, OR REPLACE for code), so
# the full ordered set runs on every deployment and a failed run can simply be re-run after
# the fix. Each applied file is recorded in OPS.SCHEMA_MIGRATIONS in the same connection.
# Tasks are left SUSPENDED; resume them with snowflake/operations/resume_tasks.sql after
# validation (docs/snowflake-deployment.md).
#
# Usage:
#   scripts/deploy_snowflake_sql.sh <DEV|TEST> [options]
# Options:
#   --gcs-bucket NAME            landing bucket (default: $SRP_GCS_BUCKET)
#   --connection NAME            Snowflake CLI named connection. Without it, -x (temporary
#                                connection from SNOWFLAKE_* variables, as in CI) is used when
#                                SNOWFLAKE_ACCOUNT is set, otherwise the default connection.
#   --with-snowpipe              also apply snowflake/migrations/optional (notification
#                                integration + usage pipe; needs GCS Pub/Sub notifications)
#   --pubsub-subscription NAME   projects/<p>/subscriptions/<s> (default: $SRP_PUBSUB_SUBSCRIPTION)
#   --dry-run                    print the plan and commands, execute nothing
set -euo pipefail

usage() {
    sed -n '2,/^set -euo/p' "$0" | sed -e '/^set -euo/d' -e 's/^# \{0,1\}//'
    exit "${1:-0}"
}

ENVIRONMENT="${1:-}"
[[ -z "${ENVIRONMENT}" || "${ENVIRONMENT}" == "-h" || "${ENVIRONMENT}" == "--help" ]] && usage 0
shift
ENVIRONMENT="$(printf '%s' "${ENVIRONMENT}" | tr '[:lower:]' '[:upper:]')"
case "${ENVIRONMENT}" in
    DEV | TEST) ;;
    *)
        echo "error: environment must be DEV or TEST (PROD is documented, not deployed)" >&2
        exit 2
        ;;
esac

GCS_BUCKET="${SRP_GCS_BUCKET:-}"
PUBSUB_SUBSCRIPTION="${SRP_PUBSUB_SUBSCRIPTION:-}"
CONNECTION=""
WITH_SNOWPIPE=0
DRY_RUN=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --gcs-bucket) GCS_BUCKET="${2:?--gcs-bucket needs a value}"; shift 2 ;;
        --connection) CONNECTION="${2:?--connection needs a value}"; shift 2 ;;
        --with-snowpipe) WITH_SNOWPIPE=1; shift ;;
        --pubsub-subscription) PUBSUB_SUBSCRIPTION="${2:?--pubsub-subscription needs a value}"; shift 2 ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h | --help) usage 0 ;;
        *) echo "error: unknown option $1" >&2; usage 2 ;;
    esac
done

if [[ -z "${GCS_BUCKET}" ]]; then
    echo "error: landing bucket not set (--gcs-bucket or SRP_GCS_BUCKET)" >&2
    exit 2
fi
if [[ ! "${GCS_BUCKET}" =~ ^[a-z0-9][a-z0-9._-]{1,220}[a-z0-9]$ ]]; then
    echo "error: '${GCS_BUCKET}' is not a valid GCS bucket name" >&2
    exit 2
fi
if [[ "${WITH_SNOWPIPE}" -eq 1 && ! "${PUBSUB_SUBSCRIPTION}" =~ ^projects/[a-z0-9-]+/subscriptions/[A-Za-z0-9._~+%-]+$ ]]; then
    echo "error: --with-snowpipe needs --pubsub-subscription projects/<project>/subscriptions/<name>" >&2
    exit 2
fi

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${REPO_ROOT}"
# shellcheck source=scripts/oidc_token.sh
source "${REPO_ROOT}/scripts/oidc_token.sh"

CONN_ARGS=()
if [[ -n "${CONNECTION}" ]]; then
    CONN_ARGS=(--connection "${CONNECTION}")
elif [[ -n "${SNOWFLAKE_ACCOUNT:-}" ]]; then
    CONN_ARGS=(-x)
fi

# STANDARD only: the legacy &name syntax would make any ampersand in SQL a variable.
VAR_ARGS=(--enable-templating STANDARD -D "env=${ENVIRONMENT}" -D "gcs_bucket=${GCS_BUCKET}")
if [[ "${WITH_SNOWPIPE}" -eq 1 ]]; then
    VAR_ARGS+=(-D "pubsub_subscription=${PUBSUB_SUBSCRIPTION}")
fi

MIGRATIONS=()
while IFS= read -r f; do MIGRATIONS+=("$f"); done < <(find snowflake/migrations -maxdepth 1 -name 'V*.sql' | LC_ALL=C sort)
if [[ "${WITH_SNOWPIPE}" -eq 1 ]]; then
    while IFS= read -r f; do MIGRATIONS+=("$f"); done < <(find snowflake/migrations/optional -maxdepth 1 -name 'V*.sql' | LC_ALL=C sort)
fi
if [[ ${#MIGRATIONS[@]} -eq 0 ]]; then
    echo "error: no migrations found under snowflake/migrations" >&2
    exit 1
fi

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

DEPLOY_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

echo "deploy ${DEPLOY_ID}: ${#MIGRATIONS[@]} file(s) to SRP_${ENVIRONMENT} (bucket ${GCS_BUCKET}, snowpipe=${WITH_SNOWPIPE})"
if [[ "${DRY_RUN}" -eq 0 ]] && ! command -v snow >/dev/null 2>&1; then
    echo "error: Snowflake CLI (snow) not found on PATH" >&2
    exit 1
fi

for file in "${MIGRATIONS[@]}"; do
    checksum="$(sha256 "${file}")"
    record="${WORK_DIR}/record_$(basename "${file}")"
    # Runs in the same connection right after the migration, so a failed file is never
    # recorded. The role is reset because a migration may end on another role.
    cat >"${record}" <<SQL
USE ROLE SRP_${ENVIRONMENT}_OWNER;
INSERT INTO SRP_${ENVIRONMENT}.OPS.SCHEMA_MIGRATIONS (DEPLOY_ID, SCRIPT_NAME, SCRIPT_SHA256)
VALUES ('${DEPLOY_ID}', '${file}', '${checksum}');
SQL
    cmd=(snow sql ${CONN_ARGS[@]+"${CONN_ARGS[@]}"} "${VAR_ARGS[@]}" -f "${file}" -f "${record}")
    if [[ "${DRY_RUN}" -eq 1 ]]; then
        printf 'would run: %s\n' "${cmd[*]}"
        continue
    fi
    echo "applying ${file} (sha256 ${checksum:0:12})"
    # Each snow sql call opens a new connection; in GitHub Actions it gets a fresh OIDC token
    # (no-op elsewhere). See scripts/oidc_token.sh.
    srp_refresh_oidc_token
    if ! "${cmd[@]}" >"${WORK_DIR}/out.log" 2>&1; then
        tail -n 40 "${WORK_DIR}/out.log" >&2
        echo "error: ${file} failed; earlier files are applied and recorded with deploy id ${DEPLOY_ID}." >&2
        echo "       Fix and re-run (all files are idempotent). Runbook: docs/runbooks/failed-deployment.md" >&2
        exit 1
    fi
done

echo "done. Tasks are suspended. Next: snow sql -f snowflake/tests/infrastructure_validation.sql -D env=${ENVIRONMENT},"
echo "then snowflake/operations/resume_tasks.sql when the environment should run on schedule."
