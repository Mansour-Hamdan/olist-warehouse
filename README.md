# Olist E-commerce Data Warehouse and Late-Delivery Model

A PostgreSQL star schema built from the Brazilian Olist e-commerce dataset (about 100,000 orders, September 2016 to October 2018), with a Python loader, analysis views, a seller delivery analysis, and a late-delivery prediction model.

## Repository layout

```
sql/
  schema.sql              Star schema: dimensions, facts, constraints, indexes, dim_date
  analysis_views.sql      Sales, category, seller, payment and delivery views
  stage_views.sql         Order journey: seller handling vs. carrier transit, late root cause
  deadline_views.sql      Shipping-deadline windows and seller deadline analysis
  ml_training_view.sql    Purchase-time features and target for the late-delivery model
scripts/
  load_olist.py           Cleans the nine CSV files and loads them into the schema
  train_late_model.py     Trains and evaluates the late-delivery model (time and random splits)
  feature_check.py        Validation-based feature check, then one test-set evaluation
notebooks/
  late_delivery_model.ipynb   Step-by-step version of the model, with outputs and plots
docs/
  late_model_results.md   Model results, interpretation and caveats
```

## Setup

Requirements: PostgreSQL 16 or later, Python 3.10 or later, and the packages `pandas`, `psycopg2-binary`, `scikit-learn`, and `matplotlib` (the last two only for the model and notebook).

1. Download the dataset from Kaggle (Olist Brazilian E-commerce) and extract the nine CSV files into one folder.
2. Create a database and build the schema:
   ```bash
   createdb olist
   psql -d olist -v ON_ERROR_STOP=1 -f sql/schema.sql
   ```
3. Load the data. Connection settings come from the standard `PG*` environment variables:
   ```bash
   pip install pandas psycopg2-binary scikit-learn matplotlib
   export PGPASSWORD=your_password   # or enter it when prompted
   python scripts/load_olist.py path/to/csv_folder
   ```
   The loader runs in one transaction and clears the data tables before loading, so it is safe to re-run. `dim_date` is kept.
4. Create the analysis views and the model's training view, in this order:
   ```bash
   psql -d olist -v ON_ERROR_STOP=1 -f sql/analysis_views.sql
   psql -d olist -v ON_ERROR_STOP=1 -f sql/stage_views.sql
   psql -d olist -v ON_ERROR_STOP=1 -f sql/deadline_views.sql
   psql -d olist -v ON_ERROR_STOP=1 -f sql/ml_training_view.sql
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
- Canceled and unavailable orders are excluded from revenue, seller, and model views.

## Findings

These come from the full dataset loaded by `load_olist.py`.

- **Late deliveries hurt reviews.** Late orders average a review score of 2.57, against 4.29 for on-time orders. 54% of late orders get a low review (2 or below), compared with 9.2% of on-time orders.
- **Most lateness is not caused by sellers.** Of late orders, 72.8% were handed to the carrier on time. The other 27.2% were handed over after the seller's shipping deadline.
- **Handover lateness is concentrated in a few sellers.** 9.1% of shipped orders were handed over late overall. The worst sellers are at 40% or more, mostly in São Paulo state.
- **Deadlines do not explain handover lateness.** The handover-late rate is about 8–10% in every deadline band. The worst sellers have typical deadlines of 4–9 days, not tight ones.
- **Handover and delivery lateness do not always match.** Some sellers miss the handover deadline but deliver on time, so handover lateness alone is not a reliable measure of customer impact.
- Credit cards account for 78.5% of payment value, and boleto for 18%.

## Late-delivery model

The goal is to predict whether a delivered order will arrive after its estimated delivery date, using only information known at purchase. The training data has 96,476 delivered orders; 8.1% were late.

**Features** are purchase-time only: the estimated delivery window, purchase timing, order contents (items, price, freight, weight, volume, categories), seller and customer location, and the payment plan. Approval, handover, and delivery timestamps, reviews, and order status are excluded because they reveal the outcome.

**Evaluation** uses a time-based split: the earliest 80% of orders for training, the latest 20% for testing. This mirrors real use, where the model predicts orders placed after its training data.

| Setup | Model | ROC-AUC | PR-AUC |
|---|---|---|---|
| Time split | Estimated window only | 0.797 | 0.253 |
| Time split | Gradient boosting, all features | 0.685 | 0.091 |
| Random split | Estimated window only | 0.559 | 0.119 |
| Random split | Gradient boosting, all features | 0.774 | 0.282 |

**What this means**

- The estimated window is the most reliable predictor on a time-based split, and the only model that beats the baseline out of time.
- The late rate changes sharply between periods (about 4–5% in most of 2017, 14.6% in Q1 2018, 5.1% in Q2 2018). Models that learn period-specific patterns look good on a random split but do not hold up on later orders.
- Removing features chosen on a validation slice did not improve the test result. Removing `purchase_month` lowered test PR-AUC from 0.091 to 0.078, so the period-proxy explanation did not hold.

See `docs/late_model_results.md` for the full discussion and caveats, and `notebooks/late_delivery_model.ipynb` for a step-by-step walkthrough.

## Next steps

- Retrain regularly on recent data, and monitor the late rate and model accuracy by month.
- Add an operational signal known at purchase time, such as order volume in the same week, to capture regime changes.
- Build a dashboard on top of the analysis views.
- Automate the load and retraining with Airflow.
