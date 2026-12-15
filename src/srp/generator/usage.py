"""Product usage events (spec section 2.2), generated from simulated subscription state."""

from __future__ import annotations

import bisect
import random
from datetime import date, datetime, timedelta

from srp.generator.config import GeneratorConfig
from srp.generator.model import SubscriptionState, UsageEvent
from srp.generator.simulator import LIVE_STATUSES, SimulationResult, weighted_choice
from srp.generator.timeutil import ONE_DAY, day_start

EVENT_WEIGHTS = (
    ("login", 30),
    ("dashboard_viewed", 30),
    ("report_created", 15),
    ("export_run", 10),
    ("api_call", 15),
)
FEATURES = {
    "login": "auth",
    "dashboard_viewed": "dashboards",
    "report_created": "reports",
    "export_run": "exports",
    "api_call": "api",
}
PLATFORM_WEIGHTS = (("web", 70), ("ios", 15), ("android", 15))
MAX_EVENTS_PER_CUSTOMER_DAY = 12


def state_before(
    history: list[SubscriptionState], times: list[datetime], ts: datetime
) -> SubscriptionState | None:
    """Latest recorded state with occurred_at < ts (`times` are the history's timestamps)."""
    index = bisect.bisect_left(times, ts)
    return history[index - 1] if index else None


def usage_days(config: GeneratorConfig) -> list[date]:
    first = max(config.start, config.end - timedelta(days=config.profile.usage_days - 1))
    days = []
    current = first
    while current <= config.end:
        days.append(current)
        current += ONE_DAY
    return days


def simulate_usage(sim: SimulationResult, rng: random.Random) -> list[UsageEvent]:
    events: list[UsageEvent] = []
    seen: set[str] = set()
    times = {sid: [s.occurred_at for s in history] for sid, history in sim.sub_history.items()}
    for day in usage_days(sim.config):
        midday = day_start(day) + timedelta(hours=12)
        app_minor = 10 + max(0, (day.year - 2024) * 12 + day.month - 1) // 2
        for customer_id in sorted(sim.customer_subscriptions):
            seats = 0
            for sub_id in sim.customer_subscriptions[customer_id]:
                history = sim.sub_history.get(sub_id, [])
                state = state_before(history, times.get(sub_id, []), midday)
                if state is not None and state.status in LIVE_STATUSES:
                    seats = max(seats, *(item.quantity for item in state.items))
            if seats == 0:
                continue
            for _ in range(rng.randint(0, min(MAX_EVENTS_PER_CUSTOMER_DAY, 2 + seats // 5))):
                event_name = weighted_choice(rng, EVENT_WEIGHTS)
                occurred_at = day_start(day) + timedelta(seconds=rng.randint(0, 86_399))
                while True:
                    event_id = f"use_{rng.getrandbits(64):016x}"
                    if event_id not in seen:
                        seen.add(event_id)
                        break
                platform = (
                    "api" if event_name == "api_call" else weighted_choice(rng, PLATFORM_WEIGHTS)
                )
                events.append(
                    UsageEvent(
                        event_id=event_id,
                        event_name=event_name,
                        occurred_at=occurred_at,
                        received_at=occurred_at + timedelta(seconds=rng.randint(0, 90)),
                        customer_id=customer_id,
                        user_id=f"usr_{customer_id[4:]}_{rng.randint(1, min(seats, 99)):02d}",
                        properties={
                            "feature": FEATURES[event_name],
                            "duration_ms": rng.randint(20, 15_000),
                            "client": {
                                "platform": platform,
                                "app_version": f"4.{app_minor}.{rng.randint(0, 3)}",
                            },
                        },
                    )
                )
    events.sort(key=lambda event: (event.received_at, event.event_id))
    return events
