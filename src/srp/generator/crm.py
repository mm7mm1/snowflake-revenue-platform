"""Daily incremental CRM account exports (spec section 2.3)."""

from __future__ import annotations

import random
from datetime import date, timedelta

from srp.generator.config import GeneratorConfig
from srp.generator.landing import AnomalyRecord, Delivery, LandingFile
from srp.generator.model import CrmVersion
from srp.generator.timeutil import ONE_DAY, day_start

CRM_V1_COLUMNS = [
    "account_id",
    "account_name",
    "billing_customer_id",
    "segment",
    "industry",
    "country_code",
    "region",
    "owner_email",
    "employee_band",
    "is_deleted",
    "modified_at",
]
CRM_V2_EXTRA_COLUMN = "customer_tier"


def build_crm_delivery(
    versions: list[CrmVersion], config: GeneratorConfig, rng: random.Random
) -> Delivery:
    """One file per export day, header-only when nothing changed; the first export is full.

    Each export holds the latest version of every account modified that day. The file is
    named after the export day and delivered the next morning, so its date= partition is the
    following day.
    """
    by_day: dict[date, dict[str, dict[str, str]]] = {}
    for version in versions:
        day_rows = by_day.setdefault(version.modified_at.date(), {})
        day_rows[version.row["account_id"]] = version.row

    delivery = Delivery()
    drift_recorded = False
    day = config.start
    while day <= config.end:
        with_tier = day >= config.schema_change_date
        header = CRM_V1_COLUMNS + ([CRM_V2_EXTRA_COLUMN] if with_tier else [])
        file = LandingFile(
            source="crm",
            name=f"crm_accounts_{day:%Y%m%d}.csv",
            delivered_at=day_start(day + ONE_DAY)
            + timedelta(hours=2, seconds=rng.randint(0, 1800)),
            csv_header=header,
        )
        rows = by_day.get(day, {})
        for account_id in sorted(rows):
            row = rows[account_id]
            values = [row[column] for column in CRM_V1_COLUMNS]
            if with_tier:
                values.append("strategic" if row["segment"] == "ENTERPRISE" else "standard")
            file.csv_rows.append(values)
        delivery.files.append(file)
        if with_tier and not drift_recorded:
            delivery.anomalies.append(AnomalyRecord("SCHEMA_DRIFT", file))
            drift_recorded = True
        day += ONE_DAY
    return delivery
