"""Train and evaluate a late-delivery model on the warehouse.

Reads v_ml_late_training (see sql/ml_training_view.sql), splits by time
(earliest 80% of orders for training, latest 20% for testing), and compares:
  1. baseline: the estimated delivery window alone (logistic regression)
  2. full model: gradient boosting on all purchase-time features

Usage:
    python scripts/train_late_model.py

Connection settings come from PG* environment variables (see load_olist.py).
Requires: pandas, psycopg2-binary, scikit-learn
"""
import os

import numpy as np
import pandas as pd
import psycopg2
from sklearn.ensemble import HistGradientBoostingClassifier
from sklearn.inspection import permutation_importance
from sklearn.linear_model import LogisticRegression
from sklearn.model_selection import train_test_split
from sklearn.metrics import (average_precision_score, classification_report,
                             roc_auc_score)
from sklearn.pipeline import make_pipeline
from sklearn.preprocessing import StandardScaler

DB = dict(
    host=os.environ.get("PGHOST", "localhost"),
    port=int(os.environ.get("PGPORT", "5432")),
    user=os.environ.get("PGUSER", "postgres"),
    password=os.environ.get("PGPASSWORD") or None,
    dbname=os.environ.get("PGDATABASE", "olist"),
)

NUMERIC = [
    "est_window_days", "purchase_month", "purchase_dow", "purchase_hour",
    "n_items", "total_price", "total_freight", "total_weight_g",
    "max_volume_cm3", "max_photos", "max_description_length", "n_categories",
    "avg_seller_customer_km", "n_payments", "max_installments",
    "any_seller_same_state", "has_boleto",
]
CATEGORICAL = ["customer_state", "main_category"]
FEATURES = NUMERIC + CATEGORICAL


def load():
    with psycopg2.connect(**DB) as conn:
        df = pd.read_sql("SELECT * FROM v_ml_late_training ORDER BY purchase_ts, order_id", conn)
    for col in ["any_seller_same_state", "has_boleto"]:
        df[col] = df[col].astype("float")
    return df


def encode(frame, categories):
    """Numeric features as-is; categoricals as integer codes (NaN for unseen values)."""
    out = frame[FEATURES].copy()
    for c in CATEGORICAL:
        codes = pd.Categorical(out[c], categories=categories[c]).codes.astype(float)
        out[c] = np.where(codes < 0, np.nan, codes)
    return out.astype(float)


def report(name, y_true, scores, threshold=0.5):
    auc = roc_auc_score(y_true, scores)
    ap = average_precision_score(y_true, scores)
    base = y_true.mean()
    # Lift in the top 10% of predicted risk: how much more often flagged orders are late
    top = scores >= np.quantile(scores, 0.9)
    lift = y_true[top].mean() / base
    print(f"\n=== {name} ===")
    print(f"ROC-AUC {auc:.3f} | PR-AUC {ap:.3f} (base rate {base:.3f}) | "
          f"top-10% lift {lift:.1f}x")
    print(classification_report(y_true, scores >= threshold,
                                target_names=["on time", "late"], digits=3, zero_division=0))


def main():
    df = load()
    print(f"Rows: {len(df)} | late rate {df.is_late.mean():.3f} | "
          f"{df.purchase_ts.min()} to {df.purchase_ts.max()}")

    cutoff = df.purchase_ts.quantile(0.8)
    train = df[df.purchase_ts < cutoff].copy()
    test = df[df.purchase_ts >= cutoff].copy()
    print(f"Train: {len(train)} orders before {cutoff} | Test: {len(test)} orders after")
    y_train, y_test = train.is_late.values, test.is_late.values

    # 1. Baseline: estimated delivery window only
    base = make_pipeline(StandardScaler(), LogisticRegression(max_iter=1000, class_weight="balanced"))
    base.fit(train[["est_window_days"]], y_train)
    report("Baseline: estimated window only",
           y_test, base.predict_proba(test[["est_window_days"]])[:, 1])

    # 2. Gradient boosting on all purchase-time features
    categories = {c: pd.Categorical(train[c]).categories for c in CATEGORICAL}
    X_train, X_test = encode(train, categories), encode(test, categories)
    cat_mask = [f in CATEGORICAL for f in FEATURES]

    gbm = HistGradientBoostingClassifier(
        max_depth=3, min_samples_leaf=200, learning_rate=0.05, max_iter=200,
        class_weight="balanced", random_state=42, categorical_features=cat_mask,
    )
    gbm.fit(X_train, y_train)
    scores = gbm.predict_proba(X_test)[:, 1]
    report("Gradient boosting: all purchase-time features", y_test, scores)

    # 3. Same models on a random split, to show how much accuracy depends on the period
    r_train, r_test = train_test_split(df, test_size=0.2, random_state=42, stratify=df.is_late)
    r_cats = {c: pd.Categorical(r_train[c]).categories for c in CATEGORICAL}
    r_base = make_pipeline(StandardScaler(), LogisticRegression(max_iter=1000, class_weight="balanced"))
    r_base.fit(r_train[["est_window_days"]], r_train.is_late)
    report("Random split: estimated window only",
           r_test.is_late.values, r_base.predict_proba(r_test[["est_window_days"]])[:, 1])
    r_gbm = HistGradientBoostingClassifier(
        max_depth=3, min_samples_leaf=200, learning_rate=0.05, max_iter=200,
        class_weight="balanced", random_state=42, categorical_features=cat_mask,
    ).fit(encode(r_train, r_cats), r_train.is_late.values)
    report("Random split: gradient boosting, all features",
           r_test.is_late.values, r_gbm.predict_proba(encode(r_test, r_cats))[:, 1])

    print("\nTop 10 features by permutation importance (test set, PR-AUC):")
    imp = permutation_importance(gbm, X_test, y_test, n_repeats=3, random_state=42,
                                 scoring="average_precision", n_jobs=1)
    for i in np.argsort(imp.importances_mean)[::-1][:10]:
        print(f"  {FEATURES[i]:<26} {imp.importances_mean[i]:.4f}")


if __name__ == "__main__":
    main()
