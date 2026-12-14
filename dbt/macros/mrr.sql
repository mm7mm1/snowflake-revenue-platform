{#-
  Subscription MRR formula of specification 5.1, shared by every model that values a
  subscription state so the daily snapshot and the month-end path cannot drift apart.
-#}

{#- Discount percent in force just before instant t (end-of-day valuation, t = t_d).
    The discount interval is half-open [start, end). -#}
{% macro discount_pct_before(t, percent_off, discount_start, discount_end) -%}
    (case
        when {{ percent_off }} is not null
            and ({{ discount_start }} is null or {{ discount_start }} < {{ t }})
            and ({{ discount_end }} is null or {{ discount_end }} >= {{ t }})
        then {{ percent_off }}
        else 0
    end)
{%- endmacro %}

{#- Discount percent in force at instant t (event-time valuation), same [start, end) rule. -#}
{% macro discount_pct_at(t, percent_off, discount_start, discount_end) -%}
    (case
        when {{ percent_off }} is not null
            and ({{ discount_start }} is null or {{ discount_start }} <= {{ t }})
            and ({{ discount_end }} is null or {{ discount_end }} > {{ t }})
        then {{ percent_off }}
        else 0
    end)
{%- endmacro %}

{#- round(unit_amount * quantity * (100 - pct) / 100 / interval_months / 100, 6), exact. -#}
{% macro item_mrr_local(unit_amount, quantity, discount_pct, interval_months) -%}
    {{ decimal_divide(
        "cast(" ~ unit_amount ~ " as bigint) * cast(" ~ quantity ~ " as bigint) * (100 - " ~ discount_pct ~ ")",
        "10000 * " ~ interval_months,
        6
    ) }}
{%- endmacro %}

{% macro item_mrr_usd(item_mrr_local_expr, planning_rate_to_usd) -%}
    {{ round_money("(" ~ item_mrr_local_expr ~ ") * " ~ planning_rate_to_usd, 6) }}
{%- endmacro %}

{% macro is_mrr_status(status) -%}
    ({{ status }} in ('active', 'past_due'))
{%- endmacro %}

{% macro interval_months(billing_interval) -%}
    (case {{ billing_interval }} when 'year' then 12 when 'month' then 1 end)
{%- endmacro %}
