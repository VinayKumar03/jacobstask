-- =====================================================================
-- Staging schemas and tables for the data warehouse
-- =====================================================================
-- This script builds a simple layered warehouse:
--   stg  -> cleaned/typed copies of bronze (raw) source tables
--   dim  -> dimension tables (company, month/calendar)
--   fact -> monthly grain fact tables (subscriptions, support tickets)
--   mart -> final denormalized reporting table joining dims + facts
-- =====================================================================

-- Create the four schemas if they don't already exist
IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'stg')
    EXEC('CREATE SCHEMA stg');

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'dim')
    EXEC('CREATE SCHEMA dim');

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'fact')
    EXEC('CREATE SCHEMA fact');

IF NOT EXISTS (SELECT 1 FROM sys.schemas WHERE name = 'mart')
    EXEC('CREATE SCHEMA mart');


-- ---------------------------------------------------------------------
-- STAGING: stg.companies
-- Cleaned copy of the bronze companies table:
--   - trims whitespace from string fields and casts to fixed-length types
--   - safely parses created_at using TRY_CAST (returns NULL on bad data
--     instead of erroring out the whole load)
--   - drops rows with a NULL company_id since that's the join key
-- ---------------------------------------------------------------------
IF OBJECT_ID('stg.companies', 'U') IS NOT NULL
    DROP TABLE stg.companies;

CREATE TABLE stg.companies
AS
SELECT
    CAST(TRIM(company_id) AS VARCHAR(100)) AS company_id,
    CAST(TRIM(company_name) AS VARCHAR(255)) AS company_name,
    TRY_CAST(created_at AS DATETIME2(6)) AS created_at,
    CAST(TRIM(industry) AS VARCHAR(150)) AS industry
FROM [lh_bronze_ops].[dbo].[bronze_raw_companies]
WHERE company_id IS NOT NULL;


-- ---------------------------------------------------------------------
-- STAGING: stg.subscriptions
-- Cleaned copy of the bronze subscriptions table:
--   - status is lower-cased for consistent downstream filtering
--   - monetary and date fields are safely cast with TRY_CAST
--   - requires both subscription_id and company_id to be present,
--     since both are used as keys further downstream
-- ---------------------------------------------------------------------
IF OBJECT_ID('stg.subscriptions', 'U') IS NOT NULL
    DROP TABLE stg.subscriptions;

CREATE TABLE stg.subscriptions
AS
SELECT
    CAST(TRIM(subscription_id) AS VARCHAR(100)) AS subscription_id,
    CAST(TRIM(company_id) AS VARCHAR(100)) AS company_id,
    CAST(TRIM(plan_name) AS VARCHAR(150)) AS plan_name,
    TRY_CAST(monthly_amount AS DECIMAL(18,2)) AS monthly_amount,
    LOWER(CAST(TRIM(status) AS VARCHAR(50))) AS status,
    TRY_CAST(start_date AS DATE) AS start_date,
    TRY_CAST(end_date AS DATE) AS end_date
FROM [lh_bronze_ops].[dbo].[bronze_raw_subscriptions]
WHERE subscription_id IS NOT NULL
  AND company_id IS NOT NULL;


-- ---------------------------------------------------------------------
-- STAGING: stg.support_tickets
-- Cleaned copy of the bronze support tickets table:
--   - status lower-cased for consistency
--   - resolution_time_hours safely cast to a numeric type
--   - telemetry_metadata is carried through as raw text (up to 8000 chars)
--   - requires both ticket_id and company_id
-- ---------------------------------------------------------------------
IF OBJECT_ID('stg.support_tickets', 'U') IS NOT NULL
    DROP TABLE stg.support_tickets;

CREATE TABLE stg.support_tickets
AS
SELECT
    CAST(TRIM(ticket_id) AS VARCHAR(100)) AS ticket_id,
    CAST(TRIM(company_id) AS VARCHAR(100)) AS company_id,
    TRY_CAST(created_at AS DATETIME2(6)) AS created_at,
    TRY_CAST(resolution_time_hours AS DECIMAL(18,2)) AS resolution_time_hours,
    LOWER(CAST(TRIM(status) AS VARCHAR(50))) AS status,
    CAST(telemetry_metadata AS VARCHAR(8000)) AS telemetry_metadata
FROM [lh_bronze_ops].[dbo].[bronze_raw_support_tickets]
WHERE ticket_id IS NOT NULL
  AND company_id IS NOT NULL;


-- =====================================================================
-- DIMENSIONS
-- =====================================================================

-- ---------------------------------------------------------------------
-- dim.company
-- One row per company. Fills in friendly defaults for missing
-- name/industry values rather than leaving NULLs in the dimension.
-- ---------------------------------------------------------------------
IF OBJECT_ID('dim.company', 'U') IS NOT NULL
    DROP TABLE dim.company;

CREATE TABLE dim.company
AS
SELECT
    company_id,
    COALESCE(company_name, 'Unknown Company') AS company_name,
    COALESCE(industry, 'Unknown') AS industry,
    created_at
FROM stg.companies;


-- ---------------------------------------------------------------------
-- dim.month
-- A calendar/month spine used to drive the monthly grain of the fact
-- tables and the final mart (so every company gets a row for every
-- month in range, even months with no activity).
--
-- Logic:
--   1. date_bounds: find the earliest and latest month across both
--      subscription activity (start_date -> end_date/today) and
--      support ticket activity (created_at), truncated to the 1st
--      of the month.
--   2. numbers: a generated tally of 0..239 (up to 240 months / 20
--      years) built from cross-joined VALUES clauses, used as a
--      month offset generator.
--   3. Final SELECT: adds each offset (n) to the min_month to produce
--      one row per calendar month between min_month and max_month,
--      along with a numeric month_key (YYYYMM), month start/end dates,
--      calendar year/month, and a "YYYY-MM" display string.
-- ---------------------------------------------------------------------
IF OBJECT_ID('dim.month', 'U') IS NOT NULL
    DROP TABLE dim.month;
CREATE TABLE dim.month
AS
WITH date_bounds AS
(
    -- Truncate the overall min/max activity dates to the 1st of their month
    SELECT
        DATEFROMPARTS(YEAR(MIN(min_date)), MONTH(MIN(min_date)), 1) AS min_month,
        DATEFROMPARTS(YEAR(MAX(max_date)), MONTH(MAX(max_date)), 1) AS max_month
    FROM
    (
        -- Range covered by subscriptions (treat open-ended subscriptions
        -- as running through today)
        SELECT
            MIN(start_date) AS min_date,
            MAX(COALESCE(end_date, CAST(GETDATE() AS DATE))) AS max_date
        FROM stg.subscriptions

        UNION ALL

        -- Range covered by support tickets
        SELECT
            MIN(CAST(created_at AS DATE)) AS min_date,
            MAX(CAST(created_at AS DATE)) AS max_date
        FROM stg.support_tickets
    ) d
),
numbers AS
(
    -- Generates integers 0..239 using three cross-joined 10-value sets
    -- (10 x 10 x 10 = 1000 possible combinations, capped to the first 240)
    SELECT TOP (240)
        ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1 AS n
    FROM
        (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) a(n)
    CROSS JOIN
        (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) b(n)
    CROSS JOIN
        (VALUES (0),(1),(2),(3),(4),(5),(6),(7),(8),(9)) c(n)
)
SELECT
    -- Numeric YYYYMM key, e.g. 202607 for July 2026
    YEAR(DATEADD(MONTH, n.n, db.min_month)) * 100
        + MONTH(DATEADD(MONTH, n.n, db.min_month)) AS month_key,

    CAST(DATEADD(MONTH, n.n, db.min_month) AS DATE) AS month_start_date,
    CAST(EOMONTH(DATEADD(MONTH, n.n, db.min_month)) AS DATE) AS month_end_date,

    YEAR(DATEADD(MONTH, n.n, db.min_month)) AS calendar_year,
    MONTH(DATEADD(MONTH, n.n, db.min_month)) AS calendar_month,

    -- Display-friendly "YYYY-MM" string, zero-padded month
    CAST(
        CONCAT(
            YEAR(DATEADD(MONTH, n.n, db.min_month)),
            '-',
            RIGHT('0' + CAST(MONTH(DATEADD(MONTH, n.n, db.min_month)) AS VARCHAR(2)), 2)
        )
        AS VARCHAR(7)
    ) AS year_month
FROM date_bounds db
JOIN numbers n
    -- Only keep offsets that land within the observed date range
    ON DATEADD(MONTH, n.n, db.min_month) <= db.max_month;


-- =====================================================================
-- FACTS
-- =====================================================================

-- ---------------------------------------------------------------------
-- fact.subscription_monthly
-- One row per company per month, counting active subscriptions and
-- summing their monthly amount (MRR) for that month.
--
-- A subscription "covers" a given calendar month if that month falls
-- between the subscription's start month and its end month (or today,
-- if still open-ended). Only 'active' status subscriptions with a
-- valid start_date and non-negative monthly_amount are included.
-- ---------------------------------------------------------------------
IF OBJECT_ID('fact.subscription_monthly', 'U') IS NOT NULL
    DROP TABLE fact.subscription_monthly;

CREATE TABLE fact.subscription_monthly
AS
SELECT
    s.company_id,
    m.month_key,
    m.month_start_date,
    COUNT(DISTINCT s.subscription_id) AS active_subscription_count,
    SUM(COALESCE(s.monthly_amount, 0)) AS mrr
FROM stg.subscriptions s
JOIN dim.month m
    -- Month must fall within [start_date's month, end_date's month
    -- (or today's month if the subscription hasn't ended)]
    ON m.month_start_date >= DATEFROMPARTS(YEAR(s.start_date), MONTH(s.start_date), 1)
   AND m.month_start_date <= DATEFROMPARTS(
                                YEAR(COALESCE(s.end_date, CAST(GETDATE() AS DATE))),
                                MONTH(COALESCE(s.end_date, CAST(GETDATE() AS DATE))),
                                1
                              )
WHERE s.status = 'active'
  AND s.start_date IS NOT NULL
  AND COALESCE(s.monthly_amount, 0) >= 0
GROUP BY
    s.company_id,
    m.month_key,
    m.month_start_date;


-- ---------------------------------------------------------------------
-- fact.support_monthly
-- One row per company per month, aggregating ticket volume and
-- resolution time, and computing a composite "support load score".
--
-- Support Load Score = ticket_count + (total_resolution_hours / 10)
-- (i.e. each ticket contributes 1 point, and every 10 hours of total
-- resolution time contributes another point)
-- ---------------------------------------------------------------------
IF OBJECT_ID('fact.support_monthly', 'U') IS NOT NULL
    DROP TABLE fact.support_monthly;

CREATE TABLE fact.support_monthly
AS
SELECT
    t.company_id,

    -- Numeric YYYYMM key derived directly from ticket created_at
    YEAR(CAST(t.created_at AS DATE)) * 100
        + MONTH(CAST(t.created_at AS DATE)) AS month_key,

    DATEFROMPARTS(
        YEAR(CAST(t.created_at AS DATE)),
        MONTH(CAST(t.created_at AS DATE)),
        1
    ) AS month_start_date,

    COUNT(*) AS ticket_count,
    SUM(CASE WHEN t.status = 'solved' THEN 1 ELSE 0 END) AS solved_ticket_count,
    SUM(COALESCE(t.resolution_time_hours, 0)) AS total_resolution_hours,

    -- Composite score: 1 pt per ticket + 1 pt per 10 hrs of resolution time
    CAST(
        COUNT(*) + SUM(COALESCE(t.resolution_time_hours, 0)) / 10.0
        AS DECIMAL(18,2)
    ) AS support_load_score
FROM stg.support_tickets t
WHERE t.created_at IS NOT NULL
  AND COALESCE(t.resolution_time_hours, 0) >= 0
GROUP BY
    t.company_id,
    YEAR(CAST(t.created_at AS DATE)) * 100
        + MONTH(CAST(t.created_at AS DATE)),
    DATEFROMPARTS(
        YEAR(CAST(t.created_at AS DATE)),
        MONTH(CAST(t.created_at AS DATE)),
        1
    );


-- =====================================================================
-- MART
-- =====================================================================

-- ---------------------------------------------------------------------
-- mart.fact_company_monthly_metrics
-- Final reporting table: every company x every month in the calendar
-- spine (dim.month), left-joined to subscription and support facts so
-- months/companies with no activity still show up with zeroed metrics.
--
-- Adds two derived measures:
--   - support_load_per_mrr: support burden normalized by revenue
--     (NULL/0 MRR -> NULL via NULLIF to avoid divide-by-zero)
--   - customer_health_segment: a rule-based classification of each
--     company-month combining revenue (MRR) and support load:
--       * 'No Revenue / Support Consuming'   -> costing support time
--                                               with zero MRR
--       * 'Sustainable Growth'               -> high MRR, low relative
--                                               support load (<=5%)
--       * 'Revenue With High Support Load'   -> high MRR, high relative
--                                               support load (>10%)
--       * 'Potentially Toxic'                -> very low MRR but a high
--                                               absolute support load
--       * 'Monitor'                          -> everything else (default)
-- ---------------------------------------------------------------------
IF OBJECT_ID('mart.fact_company_monthly_metrics', 'U') IS NOT NULL
    DROP TABLE mart.fact_company_monthly_metrics;

CREATE TABLE mart.fact_company_monthly_metrics
AS
SELECT
    c.company_id,
    c.company_name,
    c.industry,

    m.month_key,
    m.month_start_date,
    m.month_end_date,
    m.year_month,

    COALESCE(sub.active_subscription_count, 0) AS active_subscription_count,
    COALESCE(sub.mrr, 0) AS mrr,

    COALESCE(sup.ticket_count, 0) AS ticket_count,
    COALESCE(sup.solved_ticket_count, 0) AS solved_ticket_count,
    COALESCE(sup.total_resolution_hours, 0) AS total_resolution_hours,
    COALESCE(sup.support_load_score, 0) AS support_load_score,

    -- Support load normalized by MRR; NULLIF avoids divide-by-zero,
    -- yielding NULL when there's no MRR to normalize against
    CAST(
        COALESCE(sup.support_load_score, 0)
        / NULLIF(COALESCE(sub.mrr, 0), 0)
        AS DECIMAL(18,6)
    ) AS support_load_per_mrr,

    CASE
        -- Generating support cost with zero revenue to show for it
        WHEN COALESCE(sub.mrr, 0) = 0
             AND COALESCE(sup.support_load_score, 0) > 0
            THEN 'No Revenue / Support Consuming'

        -- Healthy: solid MRR and support load is a small share of it
        WHEN COALESCE(sub.mrr, 0) >= 10000
             AND COALESCE(sup.support_load_score, 0) / NULLIF(COALESCE(sub.mrr, 0), 0) <= 0.05
            THEN 'Sustainable Growth'

        -- Warning: solid MRR but support load is disproportionately high
        WHEN COALESCE(sub.mrr, 0) >= 10000
             AND COALESCE(sup.support_load_score, 0) / NULLIF(COALESCE(sub.mrr, 0), 0) > 0.10
            THEN 'Revenue With High Support Load'

        -- Red flag: minimal MRR but a large absolute support burden
        WHEN COALESCE(sub.mrr, 0) < 1000
             AND COALESCE(sup.support_load_score, 0) > 50
            THEN 'Potentially Toxic'

        -- Default bucket for anything not matching the rules above
        ELSE 'Monitor'
    END AS customer_health_segment
FROM dim.company c
CROSS JOIN dim.month m
LEFT JOIN fact.subscription_monthly sub
    ON c.company_id = sub.company_id
   AND m.month_key = sub.month_key
LEFT JOIN fact.support_monthly sup
    ON c.company_id = sup.company_id
   AND m.month_key = sup.month_key;
   