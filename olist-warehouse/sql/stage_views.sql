-- Stage-level delivery views for the Olist star schema (PostgreSQL).
-- Run after analysis_views.sql (or on its own; it has no dependencies on it).
-- Splits each order's journey into seller handling and carrier transit.

BEGIN;

-- 1. Per-order stage timings (excludes canceled and unavailable orders)
CREATE OR REPLACE VIEW v_order_stages AS
WITH order_limit AS (
    SELECT order_id, max(shipping_limit_ts) AS shipping_limit_ts
    FROM fact_order_items
    GROUP BY order_id
)
SELECT o.order_id,
       o.order_status,
       o.is_delivered,
       o.is_late,
       o.purchase_ts,
       o.approved_ts,
       o.carrier_ts,
       o.delivered_ts,
       o.estimated_delivery_ts,
       l.shipping_limit_ts,
       round(extract(epoch FROM (o.carrier_ts - o.approved_ts)) / 86400, 2)   AS seller_handling_days,
       round(extract(epoch FROM (o.delivered_ts - o.carrier_ts)) / 86400, 2)  AS carrier_transit_days,
       (o.carrier_ts > l.shipping_limit_ts)                                   AS handed_over_late
FROM fact_orders o
LEFT JOIN order_limit l ON l.order_id = o.order_id
WHERE o.order_status NOT IN ('canceled', 'unavailable');

-- 2. Seller handling: how fast each seller hands packages to the carrier.
--    handed_over_late_pct compares the handover date with the seller's own shipping deadline.
CREATE OR REPLACE VIEW v_seller_handling AS
WITH seller_orders AS (
    SELECT seller_key, order_id, max(shipping_limit_ts) AS seller_limit_ts
    FROM fact_order_items
    GROUP BY seller_key, order_id
)
SELECT s.seller_id,
       s.city,
       s.state,
       count(*) FILTER (WHERE st.carrier_ts IS NOT NULL)                     AS shipped_orders,
       round(avg(st.seller_handling_days), 2)                                AS avg_handling_days,
       round(100.0 * avg(CASE WHEN st.carrier_ts > so.seller_limit_ts THEN 1 ELSE 0 END)
             FILTER (WHERE st.carrier_ts IS NOT NULL), 1)                    AS handed_over_late_pct,
       round(avg(st.carrier_transit_days), 2)                                AS avg_transit_days
FROM seller_orders so
JOIN v_order_stages st ON st.order_id = so.order_id
JOIN dim_seller s ON s.seller_key = so.seller_key
GROUP BY s.seller_id, s.city, s.state;

-- 3. Root cause of late deliveries: seller-side or carrier-side?
CREATE OR REPLACE VIEW v_late_root_cause AS
SELECT CASE
           WHEN st.handed_over_late THEN 'seller handed over after deadline'
           WHEN st.carrier_ts IS NULL THEN 'no handover date recorded'
           ELSE 'shipped on time, arrived late'
       END                                                            AS cause,
       count(*)                                                       AS orders,
       round(100.0 * count(*) / sum(count(*)) OVER (), 1)             AS pct
FROM v_order_stages st
WHERE st.is_late
GROUP BY 1
ORDER BY orders DESC;

COMMIT;
