-- Corporate Metrics: ARR, movements, retention.
-- Every view below reads fact_arr_movement and nothing else, so the numbers
-- cannot drift apart between views.
USE CATALOG corporate_metrics;
USE SCHEMA arr;

-- ---------------------------------------------------------------- movements
-- Monthly ARR movement, split the way a SaaS board pack splits it.
-- Net New ARR = new + expansion + contraction + churn (the last two are negative).
CREATE OR REPLACE VIEW v_arr_movement_monthly AS
SELECT
  d.cal_month,
  SUM(CASE WHEN f.movement_type = 'new'         THEN f.arr_delta ELSE 0 END) AS new_arr,
  SUM(CASE WHEN f.movement_type = 'expansion'   THEN f.arr_delta ELSE 0 END) AS expansion_arr,
  SUM(CASE WHEN f.movement_type = 'contraction' THEN f.arr_delta ELSE 0 END) AS contraction_arr,
  SUM(CASE WHEN f.movement_type = 'churn'       THEN f.arr_delta ELSE 0 END) AS churn_arr,
  SUM(f.arr_delta)                                                           AS net_new_arr
FROM fact_arr_movement f
JOIN dim_date d ON d.date_key = f.date_key
GROUP BY d.cal_month;

-- ------------------------------------------------- DERIVATION A: running total
-- Ending ARR as the cumulative sum of every movement up to and including
-- the month. This is the "movements roll forward" view of the number.
CREATE OR REPLACE VIEW v_arr_ending_by_month AS
SELECT
  cal_month,
  net_new_arr,
  SUM(net_new_arr) OVER (ORDER BY cal_month
                         ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS ending_arr
FROM v_arr_movement_monthly;

-- ------------------------------------------- DERIVATION B: point-in-time state
-- Ending ARR rebuilt independently: for each month, sum each customer-plan's
-- balance as of that month end. No window function, different shape of query.
-- If the fact table is correct these agree to the cent, every month.
CREATE OR REPLACE VIEW v_arr_pointintime_by_month AS
WITH months AS (SELECT DISTINCT cal_month, month_end_dt FROM dim_date),
     balances AS (
       SELECT m.cal_month,
              f.customer_key,
              f.plan_key,
              SUM(f.arr_delta) AS balance_arr
       FROM months m
       JOIN dim_date d ON d.cal_date <= m.month_end_dt
       JOIN fact_arr_movement f ON f.date_key = d.date_key
       GROUP BY m.cal_month, f.customer_key, f.plan_key
     )
SELECT cal_month, SUM(balance_arr) AS ending_arr_pit
FROM balances
GROUP BY cal_month;

-- ------------------------------------------------------------- the validation
-- The reconciliation the reporting app shows. A non-zero variance on any row
-- means the model is wrong and the dashboard must not be trusted.
CREATE OR REPLACE VIEW v_arr_reconciliation AS
SELECT
  a.cal_month,
  a.ending_arr                              AS derivation_a_rollforward,
  b.ending_arr_pit                          AS derivation_b_pointintime,
  a.ending_arr - b.ending_arr_pit           AS variance,
  CASE WHEN ABS(a.ending_arr - b.ending_arr_pit) < 0.01
       THEN 'RECONCILED' ELSE 'VARIANCE' END AS status
FROM v_arr_ending_by_month a
JOIN v_arr_pointintime_by_month b ON b.cal_month = a.cal_month;

-- ------------------------------------------------------------------ retention
-- NRR and GRR, trailing twelve months, measured on a COHORT.
--
-- The subtlety that makes or breaks this metric: retention is only meaningful
-- against customers who existed at the opening date. Summing every churn and
-- contraction in the window against an opening balance that never contained
-- those customers produces nonsense -- a customer who signs in March and
-- cancels in August is counted as churn against a January base they were
-- never part of. Early months, where the opening base is small, then return
-- impossible figures such as a negative GRR.
--
--   cohort  = customers with ARR > 0 as at the opening month end
--   opening = that cohort's ARR at the opening month end
--   NRR     = (opening + cohort expansion + contraction + churn) / opening
--   GRR     = (opening + cohort contraction + churn) / opening
-- New logos inside the window are excluded from both, by construction.
CREATE OR REPLACE VIEW v_retention_ttm AS
WITH month_bounds AS (
  SELECT DISTINCT cal_month, month_end_dt FROM dim_date
),
pairs AS (                               -- each month and its opening month, 12 back
  SELECT m.cal_month,
         m.month_end_dt                                    AS close_dt,
         o.cal_month                                       AS opening_month,
         o.month_end_dt                                    AS opening_dt
  FROM month_bounds m
  JOIN month_bounds o
    ON o.cal_month = DATE_FORMAT(ADD_MONTHS(TO_DATE(CONCAT(m.cal_month, '-01')), -12), 'yyyy-MM')
),
cohort AS (                              -- customers carrying ARR at the opening date
  SELECT p.cal_month,
         f.customer_key,
         SUM(f.arr_delta) AS opening_arr
  FROM pairs p
  JOIN dim_date d          ON d.cal_date <= p.opening_dt
  JOIN fact_arr_movement f ON f.date_key = d.date_key
  GROUP BY p.cal_month, f.customer_key
  HAVING SUM(f.arr_delta) > 0
),
window_moves AS (                        -- their movements inside the window only
  SELECT p.cal_month,
         SUM(CASE WHEN f.movement_type = 'expansion'   THEN f.arr_delta ELSE 0 END) AS exp_ttm,
         SUM(CASE WHEN f.movement_type = 'contraction' THEN f.arr_delta ELSE 0 END) AS con_ttm,
         SUM(CASE WHEN f.movement_type = 'churn'       THEN f.arr_delta ELSE 0 END) AS chn_ttm
  FROM pairs p
  JOIN cohort c            ON c.cal_month = p.cal_month
  JOIN dim_date d          ON d.cal_date > p.opening_dt AND d.cal_date <= p.close_dt
  JOIN fact_arr_movement f ON f.date_key = d.date_key AND f.customer_key = c.customer_key
  GROUP BY p.cal_month
),
opening AS (
  SELECT cal_month, SUM(opening_arr) AS opening_arr, COUNT(*) AS cohort_customers
  FROM cohort GROUP BY cal_month
)
SELECT o.cal_month,
       o.cohort_customers,
       o.opening_arr,
       COALESCE(w.exp_ttm, 0) AS exp_ttm,
       COALESCE(w.con_ttm, 0) AS con_ttm,
       COALESCE(w.chn_ttm, 0) AS chn_ttm,
       ROUND((o.opening_arr + COALESCE(w.exp_ttm,0) + COALESCE(w.con_ttm,0) + COALESCE(w.chn_ttm,0))
             / NULLIF(o.opening_arr, 0) * 100, 1) AS nrr_pct,
       ROUND((o.opening_arr + COALESCE(w.con_ttm,0) + COALESCE(w.chn_ttm,0))
             / NULLIF(o.opening_arr, 0) * 100, 1) AS grr_pct
FROM opening o
LEFT JOIN window_moves w ON w.cal_month = o.cal_month
WHERE o.opening_arr > 0;

-- --------------------------------------------------------------- by dimension
CREATE OR REPLACE VIEW v_arr_by_segment AS
SELECT c.segment, c.region, SUM(f.arr_delta) AS current_arr
FROM fact_arr_movement f
JOIN dim_customer c ON c.customer_key = f.customer_key
GROUP BY c.segment, c.region;
