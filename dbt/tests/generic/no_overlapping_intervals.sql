{#-
  SCD2 integrity: per entity, half-open [valid_from, valid_to) intervals must not overlap
  and must be non-empty; NULL valid_to means open-ended. Gaps are allowed.
-#}
{% test no_overlapping_intervals(model, entity_column, valid_from_column, valid_to_column) %}
with intervals as (
    select
        {{ entity_column }} as entity_id,
        {{ valid_from_column }} as valid_from,
        {{ valid_to_column }} as valid_to,
        lead({{ valid_from_column }}) over (
            partition by {{ entity_column }}
            order by {{ valid_from_column }}
        ) as next_valid_from
    from {{ model }}
)

select *
from intervals
where (valid_to is not null and valid_to <= valid_from)
    or (next_valid_from is not null and (valid_to is null or valid_to > next_valid_from))
{% endtest %}
