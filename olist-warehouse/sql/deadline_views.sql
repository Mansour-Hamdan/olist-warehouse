-- Shipping-deadline views for the Olist star schema (PostgreSQL).
-- Requires stage_views.sql (uses v_order_stages).
-- The deadline window is the time from order approval to the seller's shipping deadline.

BEGIN;

-- 1. Deadline window per order (only orders with both an approval and a deadline)
CREATE OR REPLACE VIEW v_order_deadlines AS
SELECT st.order_id,
       st.seller_handling_days,
       st.handed_over_late,
       st.carrier_ts,
       round(extract(epoch FROM (st.shipping_limit_ts - st.approved_ts)) / 86400, 2) AS deadline_window_days
FROM v_order_stages st
WHERE st.approved_ts IS NOT NULL
  AND st.shipping_limit_ts IS NOT NULL;

-- 2. Does a tight deadline explain late handovers? Grouped by deadline window.
CREATE OR REPLACE VIEW v_deadline_window_impact AS
SELECT CASE
           WHEN deadline_window_days <= 2 THEN '0-2 days'
           WHEN deadline_window_days <= 4 THEN '2-4 days'
           WHEN deadline_window_days <= 7 THEN '4-7 days'
           ELSE 'over 7 days'
       END                                                            AS deadline_window,
       count(*) FILTER (WHERE carrier_ts IS NOT NULL)                 AS shipped_orders,
       round(avg(seller_handling_days), 2)                            AS avg_handling_days,
       round(100.0 * avg(CASE WHEN handed_over_late THEN 1 ELSE 0 END)
             FILTER (WHERE carrier_ts IS NOT NULL), 1)                AS handed_over_late_pct
FROM v_order_deadlines
GROUP BY 1
ORDER BY min(deadline_window_days);

-- 3. Each seller's typical deadline window, so you can see which sellers get tight deadlines
CREATE OR REPLACE VIEW v_seller_deadlines AS
WITH seller_orders AS (
    SELECT DISTINCT i.seller_key, i.order_id
    FROM fact_order_items i
)
SELECT s.seller_id,
       s.city,
       s.state,
       count(*)                                                       AS orders,
       round(avg(d.deadline_window_days), 2)                          AS avg_deadline_days,
       round(percentile_cont(0.5) WITHIN GROUP (ORDER BY d.deadline_window_days)::numeric, 2)
                                                                      AS median_deadline_days,
       round(100.0 * avg(CASE WHEN d.deadline_window_days <= 2 THEN 1 ELSE 0 END), 1)
                                                                      AS tight_deadline_pct,
       round(100.0 * avg(CASE WHEN d.handed_over_late THEN 1 ELSE 0 END)
             FILTER (WHERE d.carrier_ts IS NOT NULL), 1)              AS handed_over_late_pct
FROM seller_orders so
JOIN v_order_deadlines d ON d.order_id = so.order_id
JOIN dim_seller s ON s.seller_key = so.seller_key
GROUP BY s.seller_id, s.city, s.state;

COMMIT;
