-- Cumulative refunds per payment never exceed the payment amount (spec 2.1.6), and only
-- succeeded payments are refunded.
select
    refunds.payment_id,
    sum(refunds.amount_minor) as refunded_minor,
    max(payments.amount_minor) as payment_minor,
    max(payments.status) as payment_status
from {{ ref('fct_refunds') }} as refunds
left join {{ ref('fct_payments') }} as payments
    on refunds.payment_id = payments.payment_id
group by refunds.payment_id
having max(payments.amount_minor) is null
    or sum(refunds.amount_minor) > max(payments.amount_minor)
    or max(payments.status) <> 'succeeded'
