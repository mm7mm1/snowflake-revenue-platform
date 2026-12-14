{#-
  First day an incremental run must recompute (specification 4.1). Returns an ISO date
  string, or none when the model must be built in full (first run, --full-refresh, or an
  empty target).

  change_sources: list of dicts, each describing input rows that can change history:
    relation        - relation to scan
    date_expr       - earliest business date the row can affect (DATE expression)
    loaded_at_expr  - monotonic load/CDC timestamp of the row
    watermark_column- column of {{ this }} storing the max loaded_at_expr seen by the run
                      that wrote the row
  reprocess_from = min(
      earliest date_expr of rows loaded after (stored watermark - watermark_safety_minutes), per source,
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

    {#- Rows are re-examined from a safety margin before the stored watermark. Re-detecting a
        few already-processed rows only widens the window; missing one (clock skew between
        CDC runs, or a commit that becomes visible late) would silently skip a correction. -#}
    {%- set safety_minutes = var('watermark_safety_minutes', 60) | int -%}
    {%- set candidates = [] -%}
    {%- for change_source in change_sources -%}
        {%- set stored_watermark = "(select coalesce(max(" ~ change_source.watermark_column
            ~ "), cast('1900-01-01' as timestamp)) from " ~ this ~ ")" -%}
        {%- do candidates.append(
            "select cast(min(" ~ change_source.date_expr ~ ") as date) as candidate_day from "
            ~ change_source.relation ~ " where " ~ change_source.loaded_at_expr
            ~ " > " ~ dbt.dateadd('minute', -1 * safety_minutes, stored_watermark)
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
    {{ log("incremental_reprocess_from(" ~ this ~ ") = " ~ reprocess_from, info=true) }}
    {{ return(reprocess_from | string) }}
{%- endmacro %}
