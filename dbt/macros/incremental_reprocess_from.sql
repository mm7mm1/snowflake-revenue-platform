{#-
  First day an incremental run must recompute (specification 4.1). Returns an ISO date
  string, or none when the model must be built in full (first run, --full-refresh, or an
  empty target).

  change_sources: list of dicts, each describing input rows that can change history:
    relation        - relation to scan
    filter          - optional SQL predicate on relation
    date_expr       - earliest business date the row can affect (DATE expression)
    loaded_at_expr  - monotonic load/CDC timestamp of the row
    watermark_column- column of {{ this }} storing the max loaded_at_expr seen by the run
                      that wrote the row. A column that {{ this }} does not have yet (the
                      source was added after the table was built) counts as "nothing seen":
                      every row of that source is a change, so the upgrade needs no
                      --full-refresh (on_schema_change appends the column).
  reprocess_from = min(
      earliest date_expr of rows loaded after (stored watermark - watermark_safety_minutes), per source,
      earliest stored day whose customer_key is no longer the one dim_customer assigns to it,
      day after the last stored day (as_of_date may advance by more than the lookback),
      as_of_date - lookback_days)
  Sources that share one clock may share one watermark column; sources written by
  different processes must not, because their commit order is unrelated.
-#}
{% macro incremental_reprocess_from(change_sources, lookback_days, as_of_date, date_column='date_day') -%}
    {%- if not (execute and is_incremental()) -%}
        {{ return(none) }}
    {%- endif -%}

    {%- set last_day = run_query("select max(" ~ date_column ~ ") from " ~ this).columns[0].values()[0] -%}
    {%- if last_day is none -%}
        {{ return(none) }}
    {%- endif -%}
    {%- if (last_day | string) > (as_of_date | string) -%}
        {{ exceptions.raise_compiler_error(
            this ~ " already holds " ~ last_day ~ ", after as_of_date " ~ as_of_date
            ~ "; as_of_date cannot move backwards in an incremental run, use --full-refresh"
        ) }}
    {%- endif -%}

    {%- set stored_columns = adapter.get_columns_in_relation(this) | map(attribute='name') | map('lower') | list -%}
    {%- set candidates = [stale_customer_key_day(date_column)] -%}
    {%- for change_source in change_sources -%}
        {%- if change_source.watermark_column | lower in stored_columns -%}
            {%- set stored_watermark = "(select coalesce(max(" ~ change_source.watermark_column
                ~ "), cast('1900-01-01' as timestamp)) from " ~ this ~ ")" -%}
        {%- else -%}
            {%- set stored_watermark = "cast('1900-01-01' as timestamp)" -%}
        {%- endif -%}
        {%- do candidates.append(
            "select cast(min(" ~ change_source.date_expr ~ ") as date) as candidate_day from "
            ~ change_source.relation ~ " where " ~ change_source.get('filter', 'true')
            ~ " and " ~ change_source.loaded_at_expr
            ~ " > " ~ dbt.dateadd('minute', -1 * watermark_safety_minutes(), stored_watermark)
        ) -%}
    {%- endfor -%}
    {%- do candidates.append(
        "select cast(" ~ dbt.dateadd('day', 1, "cast('" ~ last_day ~ "' as date)") ~ " as date)"
    ) -%}
    {%- do candidates.append(
        "select cast(" ~ dbt.dateadd('day', -1 * (lookback_days | int), "cast('" ~ as_of_date ~ "' as date)") ~ " as date)"
    ) -%}

    {%- set query -%}
        select min(candidate_day) from (
            {{ candidates | join('\n            union all\n            ') }}
        ) as candidates
    {%- endset -%}
    {%- set reprocess_from = run_query(query).columns[0].values()[0] -%}
    {#- Parsed by tests/e2e to prove that change detection, not a full rebuild, chose the date. -#}
    {{ log("incremental_reprocess_from(" ~ this ~ ") = " ~ reprocess_from, info=true) }}
    {{ return(reprocess_from | string) }}
{%- endmacro %}


{#-
  Earliest stored day whose customer_key differs from today's point-in-time lookup in
  dim_customer. Watermarks date a change by its own event, but an SCD2 version can start
  earlier than the row that created it: when CRM links an account to a customer late, every
  older version of that account becomes history of the customer. Comparing the stored keys
  with the rebuilt dimension finds such days whatever caused them. The calling models read
  dim_customer themselves, which orders them after it.
-#}
{% macro stale_customer_key_day(date_column='date_day') -%}
    select cast(min(stored.{{ date_column }}) as date) as candidate_day
    from {{ this }} as stored
    left join {{ ref('dim_customer') }} as customers
        on stored.customer_id = customers.customer_id
        and not customers.is_unknown_member
        and customers.valid_from < {{ day_end_exclusive('stored.' ~ date_column) }}
        and (customers.valid_to is null or customers.valid_to >= {{ day_end_exclusive('stored.' ~ date_column) }})
    where stored.customer_key <> coalesce(customers.customer_key, {{ unknown_member_key() }})
{%- endmacro %}


{#-
  Rows are re-examined from a safety margin before the stored watermark. On Snowflake a CDC
  commit can become visible after a later _cdc_processed_at was already read (the value is
  assigned inside the transaction, and the dbt run reads sources at different moments), so
  the default re-reads the last 60 minutes: re-detecting processed rows only widens the
  window, missing one would silently skip a correction. The local simulation is a single
  process that never runs CDC and dbt concurrently, so the default there is 0, which also
  lets the end-to-end tests prove that change detection (not the margin) picks the date.
-#}
{% macro watermark_safety_minutes() -%}
    {%- set configured = var('watermark_safety_minutes', none) -%}
    {%- if configured is not none -%}
        {{ return(configured | int) }}
    {%- endif -%}
    {{ return(60 if target.type == 'snowflake' else 0) }}
{%- endmacro %}
