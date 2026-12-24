"""Load the Olist CSV files into the star schema created by schema.sql.

Usage:
    python load_olist.py <folder_with_csv_files>

Connection settings come from standard libpq environment variables:
    PGHOST (default localhost), PGPORT (default 5432), PGUSER (default postgres),
    PGPASSWORD (prompted for by libpq if unset), PGDATABASE (default olist)

Requires: pip install pandas psycopg2-binary

The load runs in one transaction: if anything fails, nothing is committed.
It truncates the data tables first, so it can be re-run safely. dim_date is kept.
"""
import os
import sys

import pandas as pd
import psycopg2
from psycopg2.extras import execute_values

if len(sys.argv) != 2:
    sys.exit(__doc__)

CSV_DIR = sys.argv[1]
DB = dict(
    host=os.environ.get("PGHOST", "localhost"),
    port=int(os.environ.get("PGPORT", "5432")),
    user=os.environ.get("PGUSER", "postgres"),
    password=os.environ.get("PGPASSWORD") or None,
    dbname=os.environ.get("PGDATABASE", "olist"),
)


def read(name, **kwargs):
    # Everything is read as text so zip prefixes keep leading zeros and
    # IDs are not mangled. Numbers and dates are converted explicitly below.
    return pd.read_csv(os.path.join(CSV_DIR, name), dtype=str, **kwargs)


def to_num(series):
    return pd.to_numeric(series, errors="coerce")


def to_ts(series):
    return pd.to_datetime(series, errors="coerce")


def clean(value):
    """Convert pandas/numpy values to plain Python values psycopg2 accepts."""
    if value is None:
        return None
    try:
        if pd.isna(value):
            return None
    except (TypeError, ValueError):
        pass
    if hasattr(value, "item"):
        return value.item()
    return value


def rows(df, cols):
    return [tuple(clean(v) for v in row)
            for row in df[cols].itertuples(index=False, name=None)]


def insert(cur, table, cols, data):
    sql = f"INSERT INTO {table} ({', '.join(cols)}) VALUES %s"
    execute_values(cur, sql, data, page_size=5000)
    print(f"  {table}: {len(data)} rows")


# ---------------------------------------------------------------------------
# Read source files
# ---------------------------------------------------------------------------
print("Reading CSV files from", CSV_DIR)
customers = read("olist_customers_dataset.csv")
geo = read("olist_geolocation_dataset.csv")
items = read("olist_order_items_dataset.csv")
payments = read("olist_order_payments_dataset.csv")
reviews = read("olist_order_reviews_dataset.csv")
orders = read("olist_orders_dataset.csv")
products = read("olist_products_dataset.csv")
sellers = read("olist_sellers_dataset.csv")
trans = read("product_category_name_translation.csv", encoding="utf-8-sig")

# ---------------------------------------------------------------------------
# Transform
# ---------------------------------------------------------------------------

# dim_location: deduplicate exact geolocation rows, then one row per zip prefix.
geo = geo.drop_duplicates()
geo = geo.assign(lat=to_num(geo.geolocation_lat), lng=to_num(geo.geolocation_lng))
location = (
    geo.groupby("geolocation_zip_code_prefix")
    .agg(latitude=("lat", "mean"), longitude=("lng", "mean"),
         city=("geolocation_city", "first"), state=("geolocation_state", "first"))
    .reset_index()
    .rename(columns={"geolocation_zip_code_prefix": "zip_code_prefix"})
)

# dim_product: translate categories, fill unknowns with 'unknown'.
products = products.merge(trans, on="product_category_name", how="left")
products["category_name_en"] = products["product_category_name_english"].fillna("unknown")
products = products.rename(columns={
    "product_category_name": "category_name_pt",
    "product_name_lenght": "name_length",
    "product_description_lenght": "description_length",
    "product_photos_qty": "photos_qty",
    "product_weight_g": "weight_g",
    "product_length_cm": "length_cm",
    "product_height_cm": "height_cm",
    "product_width_cm": "width_cm",
})
int_product_cols = ["name_length", "description_length", "photos_qty",
                    "weight_g", "length_cm", "height_cm", "width_cm"]
for c in int_product_cols:
    products[c] = to_num(products[c]).astype("Int64")

# Items: numeric columns and per-order aggregates.
items = items.assign(
    order_item_id=to_num(items.order_item_id).astype("Int64"),
    price=to_num(items.price),
    freight_value=to_num(items.freight_value),
)
items_agg = (
    items.groupby("order_id")
    .agg(item_count=("order_item_id", "size"),
         items_total=("price", "sum"),
         freight_total=("freight_value", "sum"))
    .reset_index()
)

# Payments: keep every row, aggregate per order for fact_orders.
payments = payments.assign(
    payment_sequential=to_num(payments.payment_sequential).astype("Int64"),
    payment_installments=to_num(payments.payment_installments).astype("Int64"),
    payment_value=to_num(payments.payment_value),
)
payments_agg = (
    payments.groupby("order_id")
    .agg(payment_total=("payment_value", "sum"))
    .reset_index()
)

# Reviews: one row per (review_id, order_id); average score per order.
reviews = reviews.assign(review_score=to_num(reviews.review_score).astype("Int64"))
reviews_agg = (
    reviews.groupby("order_id")
    .agg(review_score_avg=("review_score", "mean"))
    .reset_index()
)
reviews_agg["review_score_avg"] = reviews_agg["review_score_avg"].round(2)

# Orders: derived delivery fields, then join aggregates.
purchase = to_ts(orders.order_purchase_timestamp)
delivered = to_ts(orders.order_delivered_customer_date)
estimated = to_ts(orders.order_estimated_delivery_date)
orders = orders.assign(
    purchase_date_key=purchase.dt.strftime("%Y%m%d"),
    is_delivered=delivered.notna(),
    delivery_days=((delivered - purchase).dt.total_seconds() / 86400).round(2),
    is_late=[None if pd.isna(d) else bool(d > e) for d, e in zip(delivered, estimated)],
)
orders = orders.merge(items_agg, on="order_id", how="left")
orders = orders.merge(payments_agg, on="order_id", how="left")
orders = orders.merge(reviews_agg, on="order_id", how="left")
for c in ["item_count", "items_total", "freight_total"]:
    orders[c] = orders[c].fillna(0)
orders["item_count"] = orders["item_count"].astype("Int64")

# ---------------------------------------------------------------------------
# Load (single transaction)
# ---------------------------------------------------------------------------
conn = psycopg2.connect(**DB)
try:
    with conn:
        with conn.cursor() as cur:
            print("Clearing data tables (dim_date is kept)")
            cur.execute(
                "TRUNCATE fact_reviews, fact_payments, fact_order_items, fact_orders, "
                "dim_location, dim_seller, dim_product, dim_customer "
                "RESTART IDENTITY"
            )

            print("Loading dimensions")
            insert(cur, "dim_customer",
                   ["customer_id", "customer_unique_id", "zip_code_prefix", "city", "state"],
                   rows(customers.rename(columns={
                       "customer_zip_code_prefix": "zip_code_prefix",
                       "customer_city": "city",
                       "customer_state": "state"}),
                        ["customer_id", "customer_unique_id", "zip_code_prefix", "city", "state"]))

            insert(cur, "dim_seller",
                   ["seller_id", "zip_code_prefix", "city", "state"],
                   rows(sellers.rename(columns={
                       "seller_zip_code_prefix": "zip_code_prefix",
                       "seller_city": "city",
                       "seller_state": "state"}),
                        ["seller_id", "zip_code_prefix", "city", "state"]))

            insert(cur, "dim_location",
                   ["zip_code_prefix", "latitude", "longitude", "city", "state"],
                   rows(location, ["zip_code_prefix", "latitude", "longitude", "city", "state"]))

            product_cols = ["product_id", "category_name_pt", "category_name_en"] + int_product_cols
            insert(cur, "dim_product", product_cols, rows(products, product_cols))

            # Surrogate key lookups for the fact loads.
            cur.execute("SELECT customer_id, customer_key FROM dim_customer")
            customer_key = dict(cur.fetchall())
            cur.execute("SELECT seller_id, seller_key FROM dim_seller")
            seller_key = dict(cur.fetchall())
            cur.execute("SELECT product_id, product_key FROM dim_product")
            product_key = dict(cur.fetchall())

            print("Loading facts")
            orders = orders.assign(customer_key=orders.customer_id.map(customer_key).astype("Int64"))
            orders = orders.rename(columns={
                "order_approved_at": "approved_ts",
                "order_delivered_carrier_date": "carrier_ts",
                "order_delivered_customer_date": "delivered_ts",
                "order_estimated_delivery_date": "estimated_delivery_ts",
                "order_purchase_timestamp": "purchase_ts",
            })
            order_cols = ["order_id", "customer_key", "order_status", "purchase_date_key",
                          "purchase_ts", "approved_ts", "carrier_ts", "delivered_ts",
                          "estimated_delivery_ts", "is_delivered", "delivery_days", "is_late",
                          "item_count", "items_total", "freight_total", "payment_total",
                          "review_score_avg"]
            insert(cur, "fact_orders", order_cols, rows(orders, order_cols))

            items = items.assign(
                product_key=items.product_id.map(product_key).astype("Int64"),
                seller_key=items.seller_id.map(seller_key).astype("Int64"),
            ).rename(columns={"shipping_limit_date": "shipping_limit_ts"})
            item_cols = ["order_id", "order_item_id", "product_key", "seller_key",
                         "shipping_limit_ts", "price", "freight_value"]
            insert(cur, "fact_order_items", item_cols, rows(items, item_cols))

            pay_cols = ["order_id", "payment_sequential", "payment_type",
                        "payment_installments", "payment_value"]
            insert(cur, "fact_payments", pay_cols, rows(payments, pay_cols))

            reviews = reviews.rename(columns={
                "review_comment_title": "comment_title",
                "review_comment_message": "comment_message",
                "review_creation_date": "created_ts",
                "review_answer_timestamp": "answered_ts",
            })
            review_cols = ["review_id", "order_id", "review_score", "comment_title",
                           "comment_message", "created_ts", "answered_ts"]
            insert(cur, "fact_reviews", review_cols, rows(reviews, review_cols))

            print("Row counts after load:")
            for table in ["dim_date", "dim_customer", "dim_seller", "dim_location",
                          "dim_product", "fact_orders", "fact_order_items",
                          "fact_payments", "fact_reviews"]:
                cur.execute(f"SELECT count(*) FROM {table}")
                print(f"  {table}: {cur.fetchone()[0]}")
    print("Committed.")
finally:
    conn.close()
