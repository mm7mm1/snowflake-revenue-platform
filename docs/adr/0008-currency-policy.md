# ADR 0008: Constant-currency MRR, spot rates for cash

Status: Accepted

## Context
Customers pay in USD, EUR and GBP; reporting is in USD. Converting MRR at daily spot rates
would create MRR movements that no customer caused, breaking the movement identity unless an
FX bucket is added.

## Decision
- MRR, ARR and movements use fixed planning rates (`fx_planning_rates` seed): constant
  currency. Every movement is customer-driven and the identity holds exactly.
- Invoiced amounts, cash, refunds and recognized revenue use the spot rate of the
  transaction date (forward-filled over weekends; latest restatement wins).

## Consequences
- Constant-currency MRR differs from a spot-converted figure; the difference is an FX effect,
  not a business movement. Changing planning rates restates history and must be versioned.
- Recognized revenue uses the invoice-date rate, a simplification consistent with treating
  deferred revenue at historical rates; it is not a compliance claim.
