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
                      that wrote the row
  reprocess_from = min(
      earliest date_expr of rows loaded after (stored watermark - watermark_safety_minutes), per source,
      day after the last stored day (as_of_date may advance by more than the lookback; also
          repairs a run whose insert failed after its delete),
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

    {%- set candidates = [] -%}
    {%- for change_source in change_sources -%}
        {%- set stored_watermark = "(select coalesce(max(" ~ change_source.watermark_column
            ~ "), cast('1900-01-01' as timestamp)) from " ~ this ~ ")" -%}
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


{#-
  Pre-hook of the range-replaced incremental models. Deletes every stored day >= reprocess_from;
  the model then inserts all days after the last day that survived the delete. Deleting by
  range (not by the keys of the new rows) is what makes a day that became empty disappear,
  so the table always equals a full refresh. On DuckDB the hook and the insert share one
  transaction. Where they do not (Snowflake autocommit), a failed insert leaves a shorter
  table, and the next run's "day after the last stored day" candidate rebuilds the gap.
-#}
{% macro delete_reprocessed_days(change_sources, lookback_days, date_column='date_day') -%}
    {%- if not (execute and is_incremental()) -%}
        {{ return('') }}
    {%- endif -%}
    {%- set reprocess_from = incremental_reprocess_from(change_sources, lookback_days, get_as_of_date(), date_column) -%}
    {%- if reprocess_from is none -%}
        {{ return('') }}
    {%- endif -%}
    {{ return('delete from ' ~ this ~ ' where ' ~ date_column ~ ' >= ' ~ date_literal(reprocess_from)) }}
{%- endmacro %}


{#- Filter of the range-replaced models: the days the pre-hook deleted (none on a full build). -#}
{% macro after_last_stored_day(date_expr, date_column='date_day') -%}
    {%- if is_incremental() -%}
        and {{ date_expr }} > (select coalesce(max({{ date_column }}), cast('1900-01-01' as date)) from {{ this }})
    {%- endif -%}
{%- endmacro %}
