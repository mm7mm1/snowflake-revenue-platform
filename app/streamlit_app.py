"""Revenue analytics demo on the platform marts.

Reads the local DuckDB warehouse produced by `make run-local` (default) or, when
SRP_APP_SOURCE=snowflake, a Snowflake connection configured for Streamlit
(`.streamlit/secrets.toml`, never committed) using the read-only analyst role.
The app only reads marts; every number is computed in dbt so the app cannot drift from the
tested metric definitions.
"""

from __future__ import annotations

import os
from pathlib import Path

import altair as alt
import duckdb
import pandas as pd
import streamlit as st

SOURCE = os.environ.get("SRP_APP_SOURCE", "duckdb")
DUCKDB_PATH = Path(os.environ.get("SRP_DUCKDB_PATH", "data/local/warehouse.duckdb"))

# Fixed categorical order so a movement type keeps its colour in every chart.
MOVEMENT_COLORS = {
    "New": "#257de0",
    "Reactivation": "#f47230",
    "Expansion": "#00b894",
    "Contraction": "#f2a600",
    "Churn": "#ee7fac",
}
SERIES_COLORS = ["#257de0", "#f47230", "#00b894", "#f2a600"]
SEQUENTIAL_BLUE = ["#cce3fd", "#84b9f3", "#338ced", "#1b64be", "#0e3d7e"]


@st.cache_data(ttl=300)
def query(sql: str) -> pd.DataFrame:
    if SOURCE == "snowflake":
        conn = st.connection("snowflake")
        frame: pd.DataFrame = conn.query(sql)
        frame.columns = [c.lower() for c in frame.columns]
        return frame
    with duckdb.connect(str(DUCKDB_PATH), read_only=True) as con:
        return con.execute(sql).df()


def usd(value: float) -> str:
    return f"${value:,.0f}"


def pct(value: float | None) -> str:
    return "n/a" if value is None or pd.isna(value) else f"{value:.1%}"


def render_kpis(monthly: pd.DataFrame) -> None:
    complete = monthly[monthly["is_complete_month"]]
    latest = complete.iloc[-1]
    previous = complete.iloc[-2] if len(complete) > 1 else latest
    cols = st.columns(5)
    cols[0].metric(
        "Closing MRR",
        usd(latest["closing_mrr_usd"]),
        usd(latest["closing_mrr_usd"] - previous["closing_mrr_usd"]),
    )
    cols[1].metric("ARR", usd(latest["closing_arr_usd"]))
    cols[2].metric("Trailing 12m NRR", pct(latest["trailing_12m_net_revenue_retention"]))
    cols[3].metric("Trailing 12m GRR", pct(latest["trailing_12m_gross_revenue_retention"]))
    cols[4].metric("Logo churn (month)", pct(latest["logo_churn_rate"]))
    st.caption(
        f"Latest complete month: {latest['month_start']:%B %Y}. MRR in constant-currency USD."
    )


def render_mrr(monthly: pd.DataFrame) -> None:
    st.subheader("MRR trend")
    trend = (
        alt.Chart(monthly)
        .mark_line(strokeWidth=2, color=SERIES_COLORS[0], point=alt.OverlayMarkDef(size=60))
        .encode(
            x=alt.X("month_start:T", title=None),
            y=alt.Y("closing_mrr_usd:Q", title="Closing MRR (USD)"),
            tooltip=[
                alt.Tooltip("month_start:T", title="Month", format="%b %Y"),
                alt.Tooltip("closing_mrr_usd:Q", title="Closing MRR", format="$,.0f"),
                alt.Tooltip("closing_customers:Q", title="Customers"),
            ],
        )
        .properties(height=260)
    )
    st.altair_chart(trend, use_container_width=True)

    st.subheader("MRR movements")
    movements = monthly.melt(
        id_vars=["month_start"],
        value_vars=[
            "new_mrr_usd",
            "reactivation_mrr_usd",
            "expansion_mrr_usd",
            "contraction_mrr_usd",
            "churned_mrr_usd",
        ],
        var_name="movement",
        value_name="amount",
    )
    labels = {
        "new_mrr_usd": "New",
        "reactivation_mrr_usd": "Reactivation",
        "expansion_mrr_usd": "Expansion",
        "contraction_mrr_usd": "Contraction",
        "churned_mrr_usd": "Churn",
    }
    movements["movement"] = movements["movement"].map(labels)
    # Losses are drawn below zero so the bar height equals the net movement direction.
    movements.loc[movements["movement"].isin(["Contraction", "Churn"]), "amount"] *= -1
    bars = (
        alt.Chart(movements)
        .mark_bar(cornerRadiusEnd=4, stroke="white", strokeWidth=2)
        .encode(
            x=alt.X("yearmonth(month_start):O", title=None),
            y=alt.Y("amount:Q", title="MRR movement (USD)"),
            color=alt.Color(
                "movement:N",
                scale=alt.Scale(domain=list(MOVEMENT_COLORS), range=list(MOVEMENT_COLORS.values())),
                legend=alt.Legend(title=None, orient="top"),
            ),
            order=alt.Order("movement:N"),
            tooltip=[
                alt.Tooltip("month_start:T", title="Month", format="%b %Y"),
                alt.Tooltip("movement:N", title="Movement"),
                alt.Tooltip("amount:Q", title="Amount", format="$,.0f"),
            ],
        )
        .properties(height=300)
    )
    st.altair_chart(bars, use_container_width=True)
    with st.expander("Monthly reconciliation table"):
        st.dataframe(
            monthly[
                [
                    "month_start",
                    "opening_mrr_usd",
                    "new_mrr_usd",
                    "reactivation_mrr_usd",
                    "expansion_mrr_usd",
                    "contraction_mrr_usd",
                    "churned_mrr_usd",
                    "closing_mrr_usd",
                ]
            ],
            hide_index=True,
        )


def render_retention() -> None:
    st.subheader("Cohort logo retention")
    cohorts = query(
        "select cohort_month, months_since_cohort, cohort_customers, logo_retention_rate, "
        "net_revenue_retention_rate from marts.mart_customer_retention "
        "order by cohort_month, months_since_cohort"
    )
    heatmap = (
        alt.Chart(cohorts)
        .mark_rect(stroke="white", strokeWidth=2)
        .encode(
            x=alt.X("months_since_cohort:O", title="Months since first paid month"),
            y=alt.Y("yearmonth(cohort_month):O", title="Cohort"),
            color=alt.Color(
                "logo_retention_rate:Q",
                scale=alt.Scale(range=SEQUENTIAL_BLUE, domain=[0, 1]),
                legend=alt.Legend(title="Logo retention", format=".0%"),
            ),
            tooltip=[
                alt.Tooltip("cohort_month:T", title="Cohort", format="%b %Y"),
                alt.Tooltip("months_since_cohort:O", title="Months since"),
                alt.Tooltip("cohort_customers:Q", title="Cohort size"),
                alt.Tooltip("logo_retention_rate:Q", title="Logo retention", format=".1%"),
                alt.Tooltip("net_revenue_retention_rate:Q", title="Net revenue", format=".1%"),
            ],
        )
        .properties(height=420)
    )
    st.altair_chart(heatmap, use_container_width=True)


def render_cash_and_payments() -> None:
    st.subheader("Contracted, invoiced, collected and recognized (USD)")
    summary = query(
        "select month_start, closing_mrr_usd, invoiced_usd, collected_usd, "
        "recognized_revenue_usd, refunds_usd, refund_rate "
        "from marts.mart_revenue_summary_monthly order by month_start"
    )
    long = summary.melt(
        id_vars=["month_start"],
        value_vars=["closing_mrr_usd", "invoiced_usd", "collected_usd", "recognized_revenue_usd"],
        var_name="measure",
        value_name="usd",
    )
    names = {
        "closing_mrr_usd": "Contracted MRR (constant currency)",
        "invoiced_usd": "Invoiced",
        "collected_usd": "Collected cash",
        "recognized_revenue_usd": "Recognized (simplified)",
    }
    long["measure"] = long["measure"].map(names)
    lines = (
        alt.Chart(long)
        .mark_line(strokeWidth=2)
        .encode(
            x=alt.X("month_start:T", title=None),
            y=alt.Y("usd:Q", title="USD"),
            color=alt.Color(
                "measure:N",
                scale=alt.Scale(domain=list(names.values()), range=SERIES_COLORS),
                legend=alt.Legend(title=None, orient="top"),
            ),
            tooltip=[
                alt.Tooltip("month_start:T", title="Month", format="%b %Y"),
                alt.Tooltip("measure:N", title="Measure"),
                alt.Tooltip("usd:Q", title="USD", format="$,.0f"),
            ],
        )
        .properties(height=300)
    )
    st.altair_chart(lines, use_container_width=True)
    st.caption(
        "Annual invoices make invoiced and collected amounts lumpy; recognized revenue spreads "
        "them over the service period. Recognition here is a simplification, not ASC 606."
    )

    st.subheader("Payment failure rates")
    payments = query(
        "select month_start, payment_failure_rate, first_attempt_failure_rate, "
        "dunning_recovery_rate, payment_attempts from marts.mart_payment_health_monthly "
        "order by month_start"
    )
    rates = payments.melt(
        id_vars=["month_start", "payment_attempts"],
        value_vars=["payment_failure_rate", "first_attempt_failure_rate"],
        var_name="rate",
        value_name="value",
    )
    rate_names = {
        "payment_failure_rate": "All attempts",
        "first_attempt_failure_rate": "First attempts",
    }
    rates["rate"] = rates["rate"].map(rate_names)
    chart = (
        alt.Chart(rates)
        .mark_line(strokeWidth=2, point=alt.OverlayMarkDef(size=60))
        .encode(
            x=alt.X("month_start:T", title=None),
            y=alt.Y("value:Q", title="Failure rate", axis=alt.Axis(format=".0%")),
            color=alt.Color(
                "rate:N",
                scale=alt.Scale(domain=list(rate_names.values()), range=SERIES_COLORS[:2]),
                legend=alt.Legend(title=None, orient="top"),
            ),
            tooltip=[
                alt.Tooltip("month_start:T", title="Month", format="%b %Y"),
                alt.Tooltip("rate:N", title="Rate"),
                alt.Tooltip("value:Q", title="Value", format=".1%"),
                alt.Tooltip("payment_attempts:Q", title="Attempts"),
            ],
        )
        .properties(height=260)
    )
    st.altair_chart(chart, use_container_width=True)


def render_accounts() -> None:
    st.subheader("Accounts needing attention")
    accounts = query(
        "select customer_id, segment, region, current_mrr_usd, usage_events_30d, "
        "failed_payments_90d, is_in_dunning, health_status "
        "from marts.mart_account_health "
        "where health_status <> 'healthy' and current_mrr_usd > 0 "
        "order by current_mrr_usd desc limit 50"
    )
    st.dataframe(accounts, hide_index=True)


def main() -> None:
    st.set_page_config(page_title="SaaS revenue analytics (synthetic data)", layout="wide")
    st.title("SaaS revenue analytics")
    st.caption(
        "Synthetic data generated by this project. Source: "
        + (
            "Snowflake marts"
            if SOURCE == "snowflake"
            else f"local DuckDB simulation ({DUCKDB_PATH})"
        )
    )
    if SOURCE != "snowflake" and not DUCKDB_PATH.exists():
        st.error("Local warehouse not found. Run `make run-local` first.")
        st.stop()

    monthly = query("select * from marts.mart_mrr_monthly order by month_start")
    render_kpis(monthly)
    tabs = st.tabs(["MRR", "Retention", "Cash and payments", "Accounts"])
    with tabs[0]:
        render_mrr(monthly)
    with tabs[1]:
        render_retention()
    with tabs[2]:
        render_cash_and_payments()
    with tabs[3]:
        render_accounts()


main()
