#!/usr/bin/env bash
# Mints a fresh GitHub Actions OIDC token for Snowflake workload identity federation.
#
# Why: snowflakedb/snowflake-actions (use-oidc) requests the token once and later steps reuse
# SNOWFLAKE_TOKEN; it does not refresh a token that is already set. GitHub does not document the
# token lifetime, and Snowflake checks the token whenever a connection is opened, so a step that
# connects late in a long job (or the deploy script, which opens one connection per migration)
# can fail authentication. Refreshing right before connecting removes that dependency.
# https://docs.github.com/en/actions/reference/security/oidc
#
# Usage:
#   source scripts/oidc_token.sh && srp_refresh_oidc_token   # exports SNOWFLAKE_TOKEN here
#   bash scripts/oidc_token.sh --github-env                  # also hands it to later steps
# Outside GitHub Actions (no ACTIONS_ID_TOKEN_REQUEST_URL) the function does nothing, so local
# runs keep using their named connection. SNOWFLAKE_AUDIENCE comes from snowflake-actions.

srp_refresh_oidc_token() {
    if [[ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" || -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]]; then
        return 0
    fi
    if [[ -z "${SNOWFLAKE_AUDIENCE:-}" ]]; then
        echo "error: SNOWFLAKE_AUDIENCE is not set; run snowflakedb/snowflake-actions with use-oidc first" >&2
        return 1
    fi
    local response token
    response="$(curl --fail --silent --show-error --max-time 30 \
        -H "Authorization: bearer ${ACTIONS_ID_TOKEN_REQUEST_TOKEN}" \
        "${ACTIONS_ID_TOKEN_REQUEST_URL}&audience=${SNOWFLAKE_AUDIENCE}")" || return 1
    token="$(printf '%s' "${response}" | python3 -c 'import json, sys; print(json.load(sys.stdin)["value"])')" || return 1
    if [[ -z "${token}" ]]; then
        echo "error: empty OIDC token from GitHub" >&2
        return 1
    fi
    # Masked before any later command could print it.
    echo "::add-mask::${token}"
    export SNOWFLAKE_TOKEN="${token}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -euo pipefail
    srp_refresh_oidc_token
    if [[ "${1:-}" == "--github-env" && -n "${GITHUB_ENV:-}" && -n "${SNOWFLAKE_TOKEN:-}" ]]; then
        echo "SNOWFLAKE_TOKEN=${SNOWFLAKE_TOKEN}" >>"${GITHUB_ENV}"
    fi
fi
