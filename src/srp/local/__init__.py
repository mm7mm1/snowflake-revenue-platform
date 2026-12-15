"""Local, credential-free simulation of the Snowflake ingestion layer on DuckDB.

The modules here reproduce the documented Snowflake semantics (COPY load metadata, append-only
streams, CDC transactions) closely enough to test the pipeline end to end. They are a
simulation and never talk to Snowflake; see docs/local-development.md for the differences.
"""

SIMULATION_BANNER = (
    "[srp] LOCAL SIMULATION on DuckDB - this is not Snowflake execution "
    "(no credentials, no cloud calls)."
)
