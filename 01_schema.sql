-- Corporate Metrics: ARR reporting model
-- Dimensional (star) schema. One additive fact table of ARR movements,
-- three conformed dimensions. Every metric downstream is an aggregate of
-- fact_arr_movement.arr_delta sliced by a dimension.
--
-- Grain of the fact: one row per customer per plan per day per movement type.
-- arr_delta is signed: new and expansion are positive, contraction and churn
-- negative. That single choice is what makes the two independent derivations
-- of ARR in 03_metrics.sql reconcile.

CREATE CATALOG IF NOT EXISTS corporate_metrics;
CREATE SCHEMA  IF NOT EXISTS corporate_metrics.arr;
USE CATALOG corporate_metrics;
USE SCHEMA arr;

CREATE OR REPLACE TABLE dim_customer (
  customer_key   INT     NOT NULL COMMENT 'Surrogate key',
  customer_name  STRING  NOT NULL,
  segment        STRING  NOT NULL COMMENT 'Enterprise | Mid-Market | SMB',
  region         STRING  NOT NULL COMMENT 'NA | EMEA | APJ | LATAM',
  industry       STRING  NOT NULL,
  first_close_dt DATE    NOT NULL COMMENT 'Date of first closed-won contract'
) COMMENT 'Customer dimension. One row per customer, Type 1.';

CREATE OR REPLACE TABLE dim_plan (
  plan_key       INT     NOT NULL,
  plan_name      STRING  NOT NULL,
  tier           STRING  NOT NULL COMMENT 'Foundation | Advanced | Premier',
  billing_period STRING  NOT NULL COMMENT 'Monthly | Annual',
  list_per_seat  DECIMAL(10,2) NOT NULL COMMENT 'Annualized list price per seat'
) COMMENT 'Plan dimension. One row per sellable plan, Type 1.';

CREATE OR REPLACE TABLE dim_date (
  date_key       INT     NOT NULL COMMENT 'yyyyMMdd',
  cal_date       DATE    NOT NULL,
  cal_month      STRING  NOT NULL COMMENT 'yyyy-MM',
  month_end_dt   DATE    NOT NULL,
  cal_quarter    STRING  NOT NULL COMMENT 'yyyy-Qn',
  cal_year       INT     NOT NULL,
  is_month_end   BOOLEAN NOT NULL
) COMMENT 'Date dimension at day grain.';

CREATE OR REPLACE TABLE fact_arr_movement (
  movement_id    BIGINT  NOT NULL,
  date_key       INT     NOT NULL COMMENT 'FK -> dim_date',
  customer_key   INT     NOT NULL COMMENT 'FK -> dim_customer',
  plan_key       INT     NOT NULL COMMENT 'FK -> dim_plan',
  movement_type  STRING  NOT NULL COMMENT 'new | expansion | contraction | churn',
  seats_delta    INT     NOT NULL,
  arr_delta      DECIMAL(12,2) NOT NULL COMMENT 'Signed annualized change. Additive across every dimension.'
) COMMENT 'ARR movement fact. Additive; point-in-time ARR is its running total.';
