# Olist E-commerce Data Warehouse

A PostgreSQL star schema built from the Brazilian Olist e-commerce dataset (about 100,000 orders, September 2016 to October 2018), with a Python loader, analysis views, and a seller delivery analysis.

## Repository layout

```
sql/
  schema.sql            Star schema: dimensions, facts, constraints, indexes, dim_date
  analysis_views.sql    Sales, category, seller, payment and delivery views
  stage_views.sql       Order journey: seller handling vs. carrier transit, late root cause
  deadline_views.sql    Shipping-deadline windows and seller deadline analysis
scripts/
  load_olist.py         Cleans the nine CSV files and loads them into the schema
```

## Setup

Requirements: PostgreSQL 16 or later, Python 3.10 or later, and the packages `pandas` and `psycopg2-binary`.

1. Download the dataset from Kaggle (Olist Brazilian E-commerce) and extract the nine CSV files into one folder.
2. Create a database and build the schema:
   ```bash
   createdb olist
   psql -d olist -v ON_ERROR_STOP=1 -f sql/schema.sql
   ```
3. Load the data. Connection settings come from the standard `PG*` environment variables:
   ```bash
   pip install pandas psycopg2-binary
   export PGPASSWORD=your_password   # or enter it when prompted
   python scripts/load_olist.py path/to/csv_folder
   ```
   The loader runs in one transaction and clears the data tables before loading, so it is safe to re-run. `dim_date` is kept.
4. Create the analysis views, in this order:
   ```bash
   psql -d olist -v ON_ERROR_STOP=1 -f sql/analysis_views.sql
   psql -d olist -v ON_ERROR_STOP=1 -f sql/stage_views.sql
   psql -d olist -v ON_ERROR_STOP=1 -f sql/deadline_views.sql
   ```

## Schema

| Table | Grain | Notes |
|---|---|---|
| `fact_order_items` | one row per order item | price, freight, seller and product keys |
| `fact_orders` | one row per order | includes orders with no items; delivery and review fields derived in the loader |
| `fact_payments` | one row per payment within an order | payment type, installments, value |
| `fact_reviews` | one row per (review_id, order_id) | a review ID can appear on more than one order |
| `dim_customer` | one row per `customer_id` | `customer_unique_id` identifies the person across orders |
| `dim_seller`, `dim_product`, `dim_location`, `dim_date` | one row per entity | categories translated to English; unknown values set to `unknown` |

## Cleaning rules

- Zip prefixes and IDs are read as text, so leading zeros are kept.
- Geolocation: exact duplicate rows removed, then one row per zip prefix with mean latitude and longitude.
- Products: categories translated to English. Products with no category, or with no translation, are set to `unknown`.
- Orders: delivery days and late flag computed from the delivery and estimated-delivery dates. Items, payments, and reviews are aggregated to order level before joining.
- Canceled and unavailable orders are excluded from revenue and seller views.

## Findings

These come from the full dataset loaded by `load_olist.py`.

- **Late deliveries hurt reviews.** Late orders average a review score of 2.57, against 4.29 for on-time orders. 54% of late orders get a low review (2 or below), compared with 9.2% of on-time orders.
- **Most lateness is not caused by sellers.** Of late orders, 72.8% were handed to the carrier on time. The other 27.2% were handed over after the seller's shipping deadline.
- **Handover lateness is concentrated in a few sellers.** 9.1% of shipped orders were handed over late overall. The worst sellers are at 40% or more, mostly in São Paulo state.
- **Deadlines do not explain handover lateness.** The handover-late rate is about 8–10% in every deadline band. The worst sellers have typical deadlines of 4–9 days, not tight ones.
- **Handover and delivery lateness do not always match.** Some sellers miss the handover deadline but deliver on time, so handover lateness alone is not a reliable measure of customer impact.
- Credit cards account for 78.5% of payment value, and boleto for 18%.

## Next steps

- A late-delivery prediction model using only information available at purchase time.
- A dashboard on top of the analysis views.
- Automating the load with Airflow.
