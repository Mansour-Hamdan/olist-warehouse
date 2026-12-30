-- Analysis views for the Olist star schema (PostgreSQL).
-- Run after schema.sql and load_olist.py. Revenue views exclude canceled and unavailable orders.
-- Example: SELECT * FROM v_seller_performance ORDER BY late_pct DESC LIMIT 20;

BEGIN;

-- 1. Monthly sales
CREATE OR REPLACE VIEW v_monthly_sales AS
SELECT d.year,
       d.month,
       to_char(make_date(d.year, d.month, 1), 'YYYY-MM') AS year_month,
       count(*)                       AS orders,
       round(sum(o.items_total), 2)   AS items_revenue,
       round(sum(o.freight_total), 2) AS freight_revenue,
       round(sum(o.payment_total), 2) AS payments_total
FROM fact_orders o
JOIN dim_date d ON d.date_key = o.purchase_date_key
WHERE o.order_status NOT IN ('canceled', 'unavailable')
GROUP BY d.year, d.month
ORDER BY d.year, d.month;

-- 2. Category performance: sales, price and satisfaction per English category
CREATE OR REPLACE VIEW v_category_performance AS
SELECT p.category_name_en                  AS category,
       count(*)                            AS items_sold,
       count(DISTINCT i.order_id)          AS orders,
       round(sum(i.price), 2)              AS revenue,
       round(avg(i.price), 2)              AS avg_price,
       round(avg(o.review_score_avg), 2)   AS avg_review_score
FROM fact_order_items i
JOIN fact_orders o  ON o.order_id = i.order_id
JOIN dim_product p  ON p.product_key = i.product_key
WHERE o.order_status NOT IN ('canceled', 'unavailable')
GROUP BY p.category_name_en
ORDER BY revenue DESC;

-- 3. Seller performance: volume, delivery speed, lateness and reviews
--    Counted per distinct seller-order pair, so multi-item orders are not double-counted.
CREATE OR REPLACE VIEW v_seller_performance AS
WITH seller_orders AS (
    SELECT DISTINCT seller_key, order_id
    FROM fact_order_items
)
SELECT s.seller_id,
       s.city,
       s.state,
       count(*)                                                           AS orders,
       count(*) FILTER (WHERE o.is_delivered)                             AS delivered_orders,
       round(avg(o.delivery_days), 1)                                     AS avg_delivery_days,
       round(100.0 * avg(CASE WHEN o.is_late THEN 1 ELSE 0 END)
             FILTER (WHERE o.is_delivered), 1)                            AS late_pct,
       round(avg(o.review_score_avg), 2)                                  AS avg_review_score
FROM seller_orders so
JOIN fact_orders o  ON o.order_id = so.order_id
JOIN dim_seller s   ON s.seller_key = so.seller_key
WHERE o.order_status NOT IN ('canceled', 'unavailable')
GROUP BY s.seller_id, s.city, s.state;

-- 4. Does late delivery hurt reviews?
CREATE OR REPLACE VIEW v_late_delivery_impact AS
SELECT CASE WHEN is_late THEN 'late' ELSE 'on time' END           AS delivery_status,
       count(*)                                                    AS orders,
       round(avg(review_score_avg), 2)                             AS avg_review_score,
       round(100.0 * avg(CASE WHEN review_score_avg <= 2 THEN 1 ELSE 0 END), 1)
                                                                   AS low_review_pct
FROM fact_orders
WHERE is_delivered AND review_score_avg IS NOT NULL
GROUP BY is_late;

-- 5. Delivery performance by customer state
CREATE OR REPLACE VIEW v_state_delivery AS
SELECT c.state,
       count(*)                                                    AS delivered_orders,
       round(avg(o.delivery_days), 1)                              AS avg_delivery_days,
       round(100.0 * avg(CASE WHEN o.is_late THEN 1 ELSE 0 END), 1) AS late_pct
FROM fact_orders o
JOIN dim_customer c ON c.customer_key = o.customer_key
WHERE o.is_delivered
GROUP BY c.state
ORDER BY avg_delivery_days DESC;

-- 6. Payment mix: how customers pay, by share of value
CREATE OR REPLACE VIEW v_payment_mix AS
SELECT p.payment_type,
       count(DISTINCT p.order_id)                                  AS orders,
       round(sum(p.payment_value), 2)                              AS total_value,
       round(100.0 * sum(p.payment_value) / sum(sum(p.payment_value)) OVER (), 1)
                                                                   AS value_pct,
       round(avg(p.payment_installments), 1)                       AS avg_installments
FROM fact_payments p
JOIN fact_orders o ON o.order_id = p.order_id
WHERE o.order_status NOT IN ('canceled', 'unavailable')
GROUP BY p.payment_type
ORDER BY total_value DESC;

-- 7. Order status breakdown, including cancellations
CREATE OR REPLACE VIEW v_order_status AS
SELECT order_status,
       count(*)                                                    AS orders,
       round(100.0 * count(*) / sum(count(*)) OVER (), 2)          AS pct
FROM fact_orders
GROUP BY order_status
ORDER BY orders DESC;

COMMIT;
