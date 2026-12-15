# All targets use paths relative to the repository root so they work in directories with spaces.
# Everything here runs locally without cloud credentials unless the target name starts with "sf-".

PROFILE ?= small
SEED ?= 42
DBT := uv run dbt
DBT_ARGS := --project-dir dbt --profiles-dir dbt
export SRP_DUCKDB_PATH ?= data/local/warehouse.duckdb

.PHONY: help setup lint format typecheck test test-e2e generate load cdc dbt-build verify run-local \
        golden docs sql-lint tf-validate tf-test secrets-scan app ci clean

help: ## List targets
	@grep -E '^[a-zA-Z_-]+:.*?## ' Makefile | awk 'BEGIN {FS = ":.*?## "}; {printf "%-14s %s\n", $$1, $$2}'

setup: ## Create the virtual environment with local, app and dev dependencies
	uv sync --extra local --extra app

lint: ## Ruff lint and format check
	uv run ruff check src tests app
	uv run ruff format --check src tests app

format: ## Apply ruff formatting and safe fixes
	uv run ruff check --fix src tests app
	uv run ruff format src tests app

typecheck: ## mypy strict on src/srp
	uv run mypy

test: ## Unit tests (no dbt run)
	uv run pytest tests -q -m "not e2e"

test-e2e: ## End-to-end local pipeline tests (DuckDB + dbt)
	uv run pytest tests -q -m e2e

generate: ## Generate synthetic landing files and ground truth
	uv run srp generate --profile $(PROFILE) --seed $(SEED) --landing data/landing --truth data/truth --clean

load: ## LOCAL SIMULATION of COPY INTO
	uv run srp load-local --landing data/landing --db $(SRP_DUCKDB_PATH)

cdc: ## LOCAL SIMULATION of stream + task CDC
	uv run srp cdc-local --db $(SRP_DUCKDB_PATH)

dbt-build: ## dbt build on the local DuckDB target
	$(DBT) build --target local $(DBT_ARGS)

verify: ## Compare marts with generator ground truth
	uv run srp verify-local --db $(SRP_DUCKDB_PATH) --truth data/truth

run-local: ## Full local pipeline: generate, load, CDC, dbt build, verify
	uv run srp run-local --profile $(PROFILE) --seed $(SEED)

golden: ## Run hand-calculated golden scenarios through the pipeline
	uv run pytest tests/e2e -q -k golden

docs: ## Generate dbt docs (lineage) for the local target
	$(DBT) docs generate --target local $(DBT_ARGS)

sql-lint: ## Lint native Snowflake SQL
	uv run sqlfluff lint snowflake

tf-validate: ## Terraform fmt and validate (no credentials, no backend)
	terraform fmt -check -recursive terraform
	cd terraform/envs/dev && terraform init -backend=false -input=false >/dev/null && terraform validate
	cd terraform/envs/test && terraform init -backend=false -input=false >/dev/null && terraform validate

tf-test: ## Terraform tests with mock providers (modules and environments)
	for d in modules/snowflake_environment modules/gcs_landing envs/dev envs/test; do \
	  terraform -chdir=terraform/$$d init -backend=false -input=false >/dev/null && \
	  terraform -chdir=terraform/$$d test || exit 1; \
	done

secrets-scan: ## Scan the working tree for secrets
	gitleaks dir . --no-banner --redact

app: ## Streamlit demo on the local DuckDB marts
	uv run streamlit run app/streamlit_app.py

ci: lint typecheck test sql-lint tf-validate secrets-scan ## Local equivalent of the credential-free CI

clean: ## Remove generated local data and dbt artifacts
	rm -rf data/landing data/truth data/local dbt/target dbt/logs
