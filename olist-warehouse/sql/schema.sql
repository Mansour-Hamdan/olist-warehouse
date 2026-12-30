BEGIN;
-- Olist e-commerce star schema (PostgreSQL)
-- Grain summary:
--   fact_order_items : one row per item in an order
--   fact_orders      : one row per order (includes orders with no items)
--   fact_payments    : one row per payment within an order
--   fact_reviews     : one row per (review_id, order_id) pair
-- Loader is responsible for: reading zip prefixes and IDs as text (keep leading zeros),
-- deduplicating geolocation, averaging lat/lng per zip prefix, and filling
-- unknown categories with 'unknown'.

DROP TABLE IF EXISTS fact_reviews, fact_payments, fact_order_items, fact_orders,
    dim_location, dim_seller, dim_product, dim_customer, dim_date CASCADE;

-- ---------------------------------------------------------------------------
-- Dimensions
-- ---------------------------------------------------------------------------

CREATE TABLE dim_date (
    date_key      INTEGER PRIMARY KEY,              -- yyyymmdd
    full_date     DATE     NOT NULL UNIQUE,
    year          SMALLINT NOT NULL,
    quarter       SMALLINT NOT NULL,
    month         SMALLINT NOT NULL,
    month_name    VARCHAR(12) NOT NULL,
    day_of_month  SMALLINT NOT NULL,
    day_of_week   SMALLINT NOT NULL,                -- ISO: 1 = Monday ... 7 = Sunday
    is_weekend    BOOLEAN  NOT NULL
);

INSERT INTO dim_date (date_key, full_date, year, quarter, month, month_name,
                      day_of_month, day_of_week, is_weekend)
SELECT
    to_char(d, 'YYYYMMDD')::INTEGER,
    d::DATE,
    EXTRACT(YEAR FROM d)::SMALLINT,
    EXTRACT(QUARTER FROM d)::SMALLINT,
    EXTRACT(MONTH FROM d)::SMALLINT,
    TRIM(to_char(d, 'Month')),
    EXTRACT(DAY FROM d)::SMALLINT,
    EXTRACT(ISODOW FROM d)::SMALLINT,
    EXTRACT(ISODOW FROM d) >= 6
FROM generate_series('2016-01-01'::DATE, '2019-12-31'::DATE, INTERVAL '1 day') AS d;

-- customer_id is the per-order account key used by orders (natural key).
-- customer_unique_id identifies the actual person across orders.
CREATE TABLE dim_customer (
    customer_key        SERIAL PRIMARY KEY,
    customer_id         VARCHAR(32) NOT NULL UNIQUE,
    customer_unique_id  VARCHAR(32) NOT NULL,
    zip_code_prefix     VARCHAR(5),
    city                VARCHAR(100),
    state               CHAR(2)
);
CREATE INDEX ix_dim_customer_unique_id ON dim_customer (customer_unique_id);

CREATE TABLE dim_product (
    product_key          SERIAL PRIMARY KEY,
    product_id           VARCHAR(32) NOT NULL UNIQUE,
    category_name_pt     VARCHAR(100),              -- NULL when the product has no category
    category_name_en     VARCHAR(100) NOT NULL DEFAULT 'unknown',
    name_length          INTEGER,
    description_length   INTEGER,
    photos_qty           INTEGER,
    weight_g             INTEGER,
    length_cm            INTEGER,
    height_cm            INTEGER,
    width_cm             INTEGER
);
CREATE INDEX ix_dim_product_category_en ON dim_product (category_name_en);

CREATE TABLE dim_seller (
    seller_key        SERIAL PRIMARY KEY,
    seller_id         VARCHAR(32) NOT NULL UNIQUE,
    zip_code_prefix   VARCHAR(5),
    city              VARCHAR(100),
    state             CHAR(2)
);

-- One row per zip prefix, built from deduplicated geolocation data.
-- Not enforced as a foreign key from dim_customer/dim_seller:
-- 157 customer zip prefixes have no geolocation row.
CREATE TABLE dim_location (
    zip_code_prefix   VARCHAR(5) PRIMARY KEY,
    latitude          DOUBLE PRECISION,
    longitude         DOUBLE PRECISION,
    city              VARCHAR(100),
    state             CHAR(2)
);

-- ---------------------------------------------------------------------------
-- Facts
-- ---------------------------------------------------------------------------

CREATE TABLE fact_orders (
    order_id                 VARCHAR(32) PRIMARY KEY,
    customer_key             INTEGER NOT NULL REFERENCES dim_customer (customer_key),
    order_status             VARCHAR(20) NOT NULL CHECK (order_status IN (
                                 'created', 'approved', 'invoiced', 'processing',
                                 'shipped', 'delivered', 'canceled', 'unavailable')),
    purchase_date_key        INTEGER REFERENCES dim_date (date_key),
    purchase_ts              TIMESTAMP NOT NULL,
    approved_ts              TIMESTAMP,
    carrier_ts               TIMESTAMP,
    delivered_ts             TIMESTAMP,
    estimated_delivery_ts    TIMESTAMP,
    is_delivered             BOOLEAN NOT NULL DEFAULT FALSE,   -- customer delivery date present
    delivery_days            NUMERIC(8,2),                     -- purchase to delivery; NULL if not delivered
    is_late                  BOOLEAN,                          -- delivered after estimate; NULL if not delivered
    item_count               INTEGER NOT NULL DEFAULT 0,
    items_total              NUMERIC(12,2) NOT NULL DEFAULT 0,
    freight_total            NUMERIC(12,2) NOT NULL DEFAULT 0,
    payment_total            NUMERIC(12,2),
    review_score_avg         NUMERIC(3,2)
);
CREATE INDEX ix_fact_orders_customer_key ON fact_orders (customer_key);
CREATE INDEX ix_fact_orders_purchase_date ON fact_orders (purchase_date_key);
CREATE INDEX ix_fact_orders_status ON fact_orders (order_status);

CREATE TABLE fact_order_items (
    order_id             VARCHAR(32) NOT NULL REFERENCES fact_orders (order_id),
    order_item_id        INTEGER NOT NULL,
    product_key          INTEGER NOT NULL REFERENCES dim_product (product_key),
    seller_key           INTEGER NOT NULL REFERENCES dim_seller (seller_key),
    shipping_limit_ts    TIMESTAMP,
    price                NUMERIC(10,2) NOT NULL CHECK (price >= 0),
    freight_value        NUMERIC(10,2) NOT NULL CHECK (freight_value >= 0),
    PRIMARY KEY (order_id, order_item_id)
);
CREATE INDEX ix_fact_order_items_product_key ON fact_order_items (product_key);
CREATE INDEX ix_fact_order_items_seller_key ON fact_order_items (seller_key);

CREATE TABLE fact_payments (
    order_id              VARCHAR(32) NOT NULL REFERENCES fact_orders (order_id),
    payment_sequential    INTEGER NOT NULL,
    payment_type          VARCHAR(20) NOT NULL CHECK (payment_type IN (
                              'credit_card', 'boleto', 'voucher', 'debit_card', 'not_defined')),
    payment_installments  INTEGER NOT NULL CHECK (payment_installments >= 0),
    payment_value         NUMERIC(12,2) NOT NULL CHECK (payment_value >= 0),  -- zero values kept and flagged by analysis
    PRIMARY KEY (order_id, payment_sequential)
);

CREATE TABLE fact_reviews (
    review_id            VARCHAR(32) NOT NULL,
    order_id             VARCHAR(32) NOT NULL REFERENCES fact_orders (order_id),
    review_score         SMALLINT NOT NULL CHECK (review_score BETWEEN 1 AND 5),
    comment_title        TEXT,
    comment_message      TEXT,
    created_ts           TIMESTAMP,
    answered_ts          TIMESTAMP,
    PRIMARY KEY (review_id, order_id)
);
CREATE INDEX ix_fact_reviews_order_id ON fact_reviews (order_id);

COMMIT;
