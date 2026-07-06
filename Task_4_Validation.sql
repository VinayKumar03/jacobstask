-- =====================================================================
-- DATA QUALITY CHECKS
-- =====================================================================
-- A set of validation queries to sanity-check the dim/mart tables
-- built by the warehouse script. Each query should return zero rows
-- if the data is clean; any rows returned indicate a problem to
-- investigate. The final query is a business query (not a validation
-- check) used to identify the industries with the highest support
-- cost relative to revenue.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Check for duplicate values in dim.company
-- Expectation: dim.company should have exactly one row per company_id.
-- Any company_id with COUNT(*) > 1 means the dimension has duplicate
-- rows for that company, which would fan out downstream joins.
-- ---------------------------------------------------------------------
SELECT
    company_id,
    COUNT(*) AS duplicate_count
FROM dim.company
GROUP BY company_id
HAVING COUNT(*) > 1;


-- ---------------------------------------------------------------------
-- Unique Company x Month grain
-- Expectation: mart.fact_company_monthly_metrics should have exactly
-- one row per (company_id, month_key) combination, since that's the
-- intended grain of the mart table. Any pair with COUNT(*) > 1 means
-- the joins in the mart build produced duplicate rows for that
-- company-month (e.g. a fan-out from a many-to-one join upstream).
-- ---------------------------------------------------------------------
SELECT
    company_id,
    month_key,
    COUNT(*) AS duplicate_count
FROM mart.fact_company_monthly_metrics
GROUP BY
    company_id,
    month_key
HAVING COUNT(*) > 1;


-- ---------------------------------------------------------------------
-- No negative MRR
-- Expectation: mrr is a summed monetary amount and should never be
-- negative. Any rows returned here indicate bad source data or a
-- calculation error upstream that let a negative value through.
-- ---------------------------------------------------------------------
SELECT *
FROM mart.fact_company_monthly_metrics
WHERE mrr < 0;


-- ---------------------------------------------------------------------
-- No negative support metrics
-- Expectation: support_load_score, total_resolution_hours, and
-- ticket_count are all counts/derived sums and should never be
-- negative. Any rows returned here indicate bad source data or a
-- calculation error upstream (e.g. a bad resolution_time_hours value
-- that slipped past the >= 0 filter in the staging/fact build).
-- ---------------------------------------------------------------------
SELECT *
FROM mart.fact_company_monthly_metrics
WHERE support_load_score < 0
   OR total_resolution_hours < 0
   OR ticket_count < 0;


-- ---------------------------------------------------------------------
-- Top 5 expensive industries
-- Business query (not a data quality check): aggregates the mart to
-- the industry level and ranks industries by support_load_per_mrr —
-- i.e. how much support burden each industry generates per dollar of
-- recurring revenue. Industries with no MRR at all are excluded via
-- the HAVING clause, since support_load_per_mrr wouldn't be meaningful
-- (and would be NULL) for them. Higher support_load_per_mrr means the
-- industry is relatively more expensive to support given its revenue.
-- ---------------------------------------------------------------------
SELECT TOP 5
    industry,
    SUM(mrr) AS total_mrr,
    SUM(support_load_score) AS total_support_load_score,
    SUM(ticket_count) AS total_ticket_count,
    SUM(total_resolution_hours) AS total_resolution_hours,
    CAST(
        SUM(support_load_score) / NULLIF(SUM(mrr), 0)
        AS DECIMAL(18,6)
    ) AS support_load_per_mrr
FROM mart.fact_company_monthly_metrics
GROUP BY industry
HAVING SUM(mrr) > 0
ORDER BY support_load_per_mrr DESC;
