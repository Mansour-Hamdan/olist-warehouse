-- Training data for the late-delivery model (PostgreSQL).
-- One row per delivered order. Features use only information known at purchase time:
-- items, products, sellers, customer location, payment plan and the estimated delivery date.
-- Excluded on purpose: approval, handover and delivery timestamps, reviews and delivery_days,
-- because they reveal the outcome.

BEGIN;

CREATE OR REPLACE VIEW v_ml_late_training AS
WITH item_feat AS (
    SELECT i.order_id,
           count(*)                                              AS n_items,
           sum(i.price)                                          AS total_price,
           sum(i.freight_value)                                  AS total_freight,
           sum(p.weight_g)                                       AS total_weight_g,
           max(p.length_cm * p.height_cm * p.width_cm)           AS max_volume_cm3,
           max(p.photos_qty)                                     AS max_photos,
           max(p.description_length)                             AS max_description_length,
           count(DISTINCT p.category_name_en)                    AS n_categories,
           (array_agg(p.category_name_en ORDER BY i.price DESC))[1] AS main_category,
           bool_or(s.state = c.state)                            AS any_seller_same_state,
           avg(2 * 6371 * asin(sqrt(
               power(sin(radians(sl.latitude - cl.latitude) / 2), 2)
               + cos(radians(sl.latitude)) * cos(radians(cl.latitude))
                 * power(sin(radians(sl.longitude - cl.longitude) / 2), 2)
           )))                                                   AS avg_seller_customer_km
    FROM fact_order_items i
    JOIN fact_orders o       ON o.order_id = i.order_id
    JOIN dim_product p       ON p.product_key = i.product_key
    JOIN dim_seller s        ON s.seller_key = i.seller_key
    JOIN dim_customer c      ON c.customer_key = o.customer_key
    LEFT JOIN dim_location sl ON sl.zip_code_prefix = s.zip_code_prefix
    LEFT JOIN dim_location cl ON cl.zip_code_prefix = c.zip_code_prefix
    GROUP BY i.order_id
),
payment_feat AS (
    SELECT order_id,
           count(*)                                              AS n_payments,
           max(payment_installments)                             AS max_installments,
           bool_or(payment_type = 'boleto')                      AS has_boleto
    FROM fact_payments
    GROUP BY order_id
)
SELECT o.order_id,
       o.purchase_ts,
       o.is_late::int                                            AS is_late,
       round(extract(epoch FROM (o.estimated_delivery_ts - o.purchase_ts)) / 86400, 2)
                                                                 AS est_window_days,
       extract(month FROM o.purchase_ts)::int                    AS purchase_month,
       extract(isodow FROM o.purchase_ts)::int                   AS purchase_dow,
       extract(hour FROM o.purchase_ts)::int                     AS purchase_hour,
       c.state                                                   AS customer_state,
       f.n_items, f.total_price, f.total_freight, f.total_weight_g,
       f.max_volume_cm3, f.max_photos, f.max_description_length,
       f.n_categories, f.main_category, f.any_seller_same_state,
       round(f.avg_seller_customer_km::numeric, 1)               AS avg_seller_customer_km,
       pf.n_payments, pf.max_installments, pf.has_boleto
FROM fact_orders o
JOIN item_feat f           ON f.order_id = o.order_id
JOIN dim_customer c        ON c.customer_key = o.customer_key
LEFT JOIN payment_feat pf  ON pf.order_id = o.order_id
WHERE o.is_delivered
  AND o.is_late IS NOT NULL
  AND o.estimated_delivery_ts IS NOT NULL;

COMMIT;
