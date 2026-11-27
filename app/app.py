"""
Corporate Metrics: ARR reporting app.

Reads the dimensional model in corporate_metrics.arr and presents ARR, the
monthly movement waterfall, and cohort retention.

The panel that matters is Validation. Every figure on the other tabs comes
from one derivation of ARR; the Validation tab recomputes the same number by
a structurally different query and shows the variance. If a row ever reads
VARIANCE, the dashboard is wrong and says so rather than rendering a plausible
number. That check is the reason to trust the rest of the page.
"""
import os

import pandas as pd
import streamlit as st
from databricks import sql
from databricks.sdk.core import Config

CATALOG = os.getenv("CATALOG", "corporate_metrics")
SCHEMA = os.getenv("SCHEMA", "arr")

st.set_page_config(page_title="Corporate Metrics | ARR", layout="wide")


@st.cache_resource
def _connection():
    """Databricks Apps injects the service principal credentials and the
    warehouse. No secrets live in this file."""
    cfg = Config()
    return sql.connect(
        server_hostname=cfg.host,
        http_path=f"/sql/1.0/warehouses/{os.environ['DATABRICKS_WAREHOUSE_ID']}",
        credentials_provider=lambda: cfg.authenticate,
    )


# Columns that are genuinely text and must not be coerced.
TEXT_COLS = {"cal_month", "status", "segment", "region", "tier", "billing_period",
             "plan_name", "customer_name", "industry", "movement_type", "cal_quarter"}


@st.cache_data(ttl=300)
def q(query: str) -> pd.DataFrame:
    with _connection().cursor() as cur:
        cur.execute(f"USE CATALOG {CATALOG}")
        cur.execute(f"USE SCHEMA {SCHEMA}")
        cur.execute(query)
        df = pd.DataFrame(cur.fetchall(), columns=[d[0] for d in cur.description])

    # Databricks returns DECIMAL as Python Decimal, which pandas holds as object
    # dtype. Charting an object column plots it as a category ordered as text,
    # so an ARR series climbing past a million renders as a descending line.
    # Coerce anything that is not deliberately text.
    for col in df.columns:
        if col in TEXT_COLS:
            continue
        converted = pd.to_numeric(df[col], errors="coerce")
        if converted.notna().all():
            df[col] = converted.astype(float)
    return df


def money(v) -> str:
    return f"${v:,.0f}"


st.title("Corporate Metrics")
st.caption(
    "ARR, movement and cohort retention over a dimensional model. "
    "Built on Databricks Free Edition against the Veeam Data Analyst job description."
)

recon = q("SELECT * FROM v_arr_reconciliation ORDER BY cal_month")
breaks = recon[recon["status"] != "RECONCILED"]

# The trust banner leads, because a number nobody has checked is not reporting.
if breaks.empty:
    st.success(
        f"Reconciled. ARR agrees to the cent across all {len(recon)} months "
        "under two independent derivations."
    )
else:
    st.error(
        f"{len(breaks)} month(s) fail reconciliation. Figures below are not trustworthy."
    )

ending = q("SELECT * FROM v_arr_ending_by_month ORDER BY cal_month")
moves = q("SELECT * FROM v_arr_movement_monthly ORDER BY cal_month")
ret = q("SELECT * FROM v_retention_ttm ORDER BY cal_month")

latest = ending.iloc[-1]
prior = ending.iloc[-13] if len(ending) > 12 else ending.iloc[0]
growth = (latest.ending_arr / prior.ending_arr - 1) * 100 if prior.ending_arr else 0
r_latest = ret.iloc[-1] if not ret.empty else None

c1, c2, c3, c4 = st.columns(4)
c1.metric("Ending ARR", money(latest.ending_arr), f"{growth:+.0f}% YoY")
c2.metric("Net New ARR, latest month", money(latest.net_new_arr))
c3.metric("Net revenue retention", f"{r_latest.nrr_pct:.0f}%" if r_latest is not None else "n/a")
c4.metric("Gross revenue retention", f"{r_latest.grr_pct:.0f}%" if r_latest is not None else "n/a")

if r_latest is not None and r_latest.nrr_pct > 110 and r_latest.grr_pct < 85:
    st.info(
        f"Worth flagging: NRR of {r_latest.nrr_pct:.0f}% is healthy, but GRR of "
        f"{r_latest.grr_pct:.0f}% means expansion inside the retained base is masking "
        "churn. The two move independently and only GRR sees the leak."
    )

tabs = st.tabs(["ARR trend", "Movement", "Retention", "Validation", "Model"])

with tabs[0]:
    st.line_chart(ending.set_index("cal_month")["ending_arr"], height=320)
    st.dataframe(ending, use_container_width=True, hide_index=True)

with tabs[1]:
    st.caption("Net New ARR = new + expansion + contraction + churn. The last two are negative.")
    st.bar_chart(
        moves.set_index("cal_month")[
            ["new_arr", "expansion_arr", "contraction_arr", "churn_arr"]
        ],
        height=320,
    )
    st.dataframe(moves, use_container_width=True, hide_index=True)

with tabs[2]:
    st.caption(
        "Trailing twelve months, measured on the cohort of customers carrying ARR at "
        "the opening date. New logos inside the window are excluded by construction, "
        "which is what stops a customer who both signed and cancelled in the window "
        "from being counted as churn against a base they were never in."
    )
    st.line_chart(ret.set_index("cal_month")[["nrr_pct", "grr_pct"]], height=320)
    st.dataframe(ret, use_container_width=True, hide_index=True)

with tabs[3]:
    st.subheader("Two derivations of the same number")
    st.markdown(
        "**A, roll forward.** A running total of every ARR movement up to the month end.\n\n"
        "**B, point in time.** Each customer-plan balance rebuilt as at the month end "
        "and summed. Different query shape, no window function.\n\n"
        "They share the fact table and nothing else. Agreement is evidence the grain "
        "and the sign convention are right; a variance localises the month to inspect."
    )
    st.dataframe(recon, use_container_width=True, hide_index=True)

with tabs[4]:
    st.subheader("Dimensional model")
    st.code(
        "fact_arr_movement        grain: customer x plan x day x movement type\n"
        "  +-- dim_customer       segment, region, industry\n"
        "  +-- dim_plan           tier, billing period, list price per seat\n"
        "  +-- dim_date           day, month, quarter, year\n\n"
        "arr_delta is signed and additive across every dimension, so point-in-time\n"
        "ARR is a running total and no snapshot table is needed.",
        language="text",
    )
    st.dataframe(q("SELECT * FROM v_arr_by_segment ORDER BY current_arr DESC"),
                 use_container_width=True, hide_index=True)
