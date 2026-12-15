{#-
  Incremental strategy `range_replace` (specification 4.1): replace every stored day
  >= reprocess_from with the recomputed days, in one transaction.

  Deleting by range, not by the keys of the new rows, is what makes a day that became empty
  disappear, so the table always equals a full refresh. Doing it in the strategy, not in a
  pre-hook, is what makes the publication atomic on Snowflake: dbt-snowflake connects with
  autocommit and creates the temporary relation (DDL, which commits any open transaction)
  between the pre-hooks and the insert, so a pre-hook delete is always committed on its own.

  Flow of an incremental run:
    1. the model filters on range_replace_filter(): reprocess_from is computed once, while the
       model compiles, and written into the SQL as a literal plus a marker comment
    2. dbt materializes the model SQL into a temporary table (dbt-snowflake's default for a
       strategy it does not know, not a view); a failure here leaves the target untouched
    3. get_incremental_range_replace_sql() reads the same date back from the compiled SQL and
       deletes and inserts in one transaction. The date is never computed twice: CDC may
       commit in between, and a delete range wider than the inserted range would lose days.
-#}
{% macro range_replace_filter(date_expr, change_sources, lookback_days) -%}
    {#- Only commands that write the table need the range; compile and docs show the full query. -#}
    {%- if execute and is_incremental() and flags.WHICH in ('run', 'build') -%}
        {#- none = the target is empty: replace everything. -#}
        {%- set reprocess_from = incremental_reprocess_from(change_sources, lookback_days, get_as_of_date()) or '1900-01-01' -%}
        and {{ date_expr }} >= {{ date_literal(reprocess_from) }} /* range_replace_from={{ reprocess_from }} */
    {%- endif -%}
{%- endmacro %}


{#- Called by dbt: incremental_strategy='range_replace' resolves to get_incremental_<name>_sql. -#}
{% macro get_incremental_range_replace_sql(arg_dict) -%}
    {%- set markers = modules.re.findall('range_replace_from=([0-9]{4}-[0-9]{2}-[0-9]{2})', compiled_code) | unique | list -%}
    {%- if markers | length != 1 -%}
        {{ exceptions.raise_compiler_error(
            "range_replace: " ~ arg_dict["target_relation"] ~ " must filter with range_replace_filter() "
            ~ "on exactly one date, found " ~ markers
        ) }}
    {%- endif -%}
    {%- set columns = get_quoted_csv(arg_dict["dest_columns"] | map(attribute="name")) -%}
    {{ return(adapter.dispatch('range_replace_dml', 'srp')(
        arg_dict["target_relation"], arg_dict["temp_relation"], columns, 'date_day', markers[0]
    )) }}
{%- endmacro %}


{#- DuckDB: dbt-duckdb opened the transaction before creating the temporary table. -#}
{% macro default__range_replace_dml(target_relation, temp_relation, columns, date_column, reprocess_from) -%}
delete from {{ target_relation }} where {{ date_column }} >= {{ date_literal(reprocess_from) }};
insert into {{ target_relation }} ({{ columns }})
select {{ columns }} from {{ temp_relation }};
{%- endmacro %}


{#-
  Snowflake: one scripting block, so dbt sends one statement. The usual dbt pattern of four
  statements (begin; delete; insert; commit;) is not enough here: a failed insert leaves the
  transaction open, dbt-snowflake does not roll it back and reuses the session
  (reuse_connections), and the next model's DDL would commit the orphaned delete.
-#}
{% macro snowflake__range_replace_dml(target_relation, temp_relation, columns, date_column, reprocess_from) -%}
execute immediate $$
begin
    begin transaction;
    delete from {{ target_relation }} where {{ date_column }} >= {{ date_literal(reprocess_from) }};
    insert into {{ target_relation }} ({{ columns }})
    select {{ columns }} from {{ temp_relation }};
    commit;
    return 'replaced {{ date_column }} >= {{ reprocess_from }}';
exception
    when other then
        rollback;
        raise;
end;
$$
{%- endmacro %}
