# Customer Health & Support Load Analytics Pipeline

This project builds a small analytics warehouse that combines subscription revenue (MRR) with support ticket activity to score and segment customers by "health" - flagging accounts where support cost is disproportionate to the revenue they generate.

The pipeline runs bronze (raw) data through staging, dimension, fact, and mart layers in SQL, enriches ticket-level data with month-over-month spike detection in PySpark, validates the final output, and closes with a business write-up and visuals.

## Contents

| File | Type | Purpose |
|---|---|---|
| `Task_1.sql` | SQL | Builds the warehouse: staging tables, dimensions, fact tables, and the final `mart.fact_company_monthly_metrics` reporting table |
| `Task_2.ipynb` | Jupyter / PySpark | Flattens ticket telemetry JSON, computes monthly high-priority ticket counts per company, and flags month-over-month (MoM) spikes in high-priority volume |
| `Task_3.pdf` | PDF | Data analysis & business strategy write-up: managed-growth vs. toxic segment definitions, escalation rules, and supporting visuals (industry MRR vs. Support Load Score scatter plot, customer risk matrix) |
| `Task_4_Validation.sql` | SQL | Data quality checks against the warehouse (duplicates, grain uniqueness, negative-value checks) plus a business query ranking industries by support cost per dollar of MRR |

## Pipeline overview
 
```mermaid
flowchart TD
    Bronze[("Bronze tables\ncompanies · subscriptions · support_tickets")]
 
    Bronze --> Task1
    Bronze --> Task2
 
    Task1["Task 1 - SQL\nstg → dim → fact → mart"]
    Task2["Task 2 - PySpark\nflatten telemetry → monthly counts → MoM spike flags"]
 
    Task1 --> Task4
    Task2 --> Task4
    Task4["Task 4 - SQL\nvalidation checks + industry ranking"]
    Task4 --> Task3
    Task3["Task 3 - PDF\nsegment strategy + visuals"]
```

### Task 1 - Warehouse build (`Task_1.sql`)
- **Staging (`stg`)**: trims/casts and null-filters the three bronze source tables (companies, subscriptions, support tickets).
- **Dimensions (`dim`)**: `dim.company` (one row per company, defaults for missing name/industry) and `dim.month` (a generated calendar spine covering the full observed date range).
- **Facts (`fact`)**: `fact.subscription_monthly` (active subscription count + MRR per company-month) and `fact.support_monthly` (ticket count, resolution hours, and a composite **Support Load Score** = `ticket_count + total_resolution_hours / 10`).
- **Mart (`mart`)**: `mart.fact_company_monthly_metrics` - every company x every month, with `support_load_per_mrr` and a rule-based `customer_health_segment` (Sustainable Growth, Revenue With High Support Load, Potentially Toxic, No Revenue / Support Consuming, Monitor).

### Task 2 - High-priority spike detection (`Task_2.ipynb`)
PySpark notebook that:
1. Parses the `telemetry_metadata` JSON column on support tickets into `browser`, `os`, and `priority`, saving the result as `support_tickets_flattened`.
2. Aggregates high-priority ticket counts per company per month.
3. Uses a window function (`LAG`) to compare each month's high-priority count to the prior month and flags a **MoM spike** when the count more than triples (>200% growth), handling zero/null prior months as edge cases.
4. Computes the percentage change and merges the spike flags back into both a ticket-level enriched table (`support_tickets_priority_enriched`) and a company-month summary table (`company_month_high_priority_spikes`).

### Task 3 - Strategy & visuals (`Task_3.pdf`)
Business interpretation of the metrics produced in Tasks 1–2:
- Defines **Managed Growth** (MRR growing, but Support Load Score growing ~2x faster - e.g. Healthcare/HealthPulse Systems) and recommends stabilizing support before scaling.
- Defines **Potentially Toxic** segments using MRR and support-load thresholds, plus escalation to **Toxic / Remediation Required** when a high-priority MoM spike exceeds 200% or persists for 2+ consecutive months (e.g. EduStream Labs).
- Includes an industry-level MRR vs. Support Load Score scatter plot and a customer risk matrix (MRR x Support Load) classifying example accounts (Quantum Tech Solutions, HealthPulse Systems, EduStream Labs).

### Task 4 - Validation (`Task_4_Validation.sql`)
Runs against the Task 1 output to confirm the warehouse is trustworthy before it's used for reporting:
- No duplicate `company_id` values in `dim.company`.
- Unique `(company_id, month_key)` grain in `mart.fact_company_monthly_metrics`.
- No negative `mrr`.
- No negative `support_load_score`, `total_resolution_hours`, or `ticket_count`.
- A business query ranking the top 5 industries by `support_load_per_mrr` (support cost per dollar of recurring revenue).

## Suggested run order
1. `Task_1.sql` - build the warehouse.
2. `Task_2.ipynb` - enrich ticket data with priority-spike flags (run in a Spark/Databricks-compatible environment).
3. `Task_4_Validation.sql` - validate the warehouse output.
4. `Task_3.pdf` - reference for the resulting business strategy and segment definitions.

## Requirements
- A SQL engine supporting `TRY_CAST`, `DATEFROMPARTS`, `EOMONTH`, and `CREATE TABLE ... AS SELECT` (e.g. Microsoft Fabric / Synapse-style T-SQL).
- A Spark runtime (e.g. Databricks or Microsoft Fabric notebooks) with `pyspark.sql.functions` available for Task 2.