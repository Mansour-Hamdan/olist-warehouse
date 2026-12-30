"""Feature check for the late-delivery model.

Question: does removing any feature improve out-of-time performance?

Method (avoids tuning on the test set):
  1. Time split as in train_late_model.py: earliest 80% = training, latest 20% = test.
  2. Inside the training period, hold out its latest 20% as a validation slice.
  3. Drop each feature in turn and measure PR-AUC on the validation slice.
  4. Drop only features whose removal improves validation PR-AUC by more than 0.005.
  5. Evaluate the full and reduced feature sets on the test set, once.

Usage:
    python scripts/feature_check.py

Connection settings come from PG* environment variables (see load_olist.py).
"""
import numpy as np
import pandas as pd
from sklearn.ensemble import HistGradientBoostingClassifier
from sklearn.metrics import average_precision_score, roc_auc_score

from train_late_model import CATEGORICAL, FEATURES, load

MIN_GAIN = 0.005


def fit_eval(feats, fit_df, eval_df):
    """Train on fit_df, return (PR-AUC, ROC-AUC) on eval_df."""
    cats = {c: pd.Categorical(fit_df[c]).categories for c in CATEGORICAL if c in feats}

    def encode(frame):
        out = frame[feats].copy()
        for c in CATEGORICAL:
            if c in feats:
                codes = pd.Categorical(out[c], categories=cats[c]).codes.astype(float)
                out[c] = np.where(codes < 0, np.nan, codes)
        return out.astype(float)

    model = HistGradientBoostingClassifier(
        max_depth=3, min_samples_leaf=200, learning_rate=0.05, max_iter=200,
        class_weight="balanced", random_state=42,
        categorical_features=[f in CATEGORICAL for f in feats],
    )
    model.fit(encode(fit_df), fit_df.is_late)
    scores = model.predict_proba(encode(eval_df))[:, 1]
    return (average_precision_score(eval_df.is_late, scores),
            roc_auc_score(eval_df.is_late, scores))


def main():
    df = load()
    cutoff = df.purchase_ts.quantile(0.8)
    train = df[df.purchase_ts < cutoff].copy()
    test = df[df.purchase_ts >= cutoff].copy()

    val_cut = train.purchase_ts.quantile(0.8)
    fit_part = train[train.purchase_ts < val_cut].copy()
    val_part = train[train.purchase_ts >= val_cut].copy()
    print(f"Fit: {len(fit_part)} | Validation: {len(val_part)} | Test: {len(test)}")

    # Step 1: validation ablation (test set not used here)
    full_val, _ = fit_eval(FEATURES, fit_part, val_part)
    print(f"\nAll features, validation PR-AUC: {full_val:.3f}")
    rows = []
    for f in FEATURES:
        pr, _ = fit_eval([x for x in FEATURES if x != f], fit_part, val_part)
        rows.append((f, pr, pr - full_val))
    abl = pd.DataFrame(rows, columns=["dropped_feature", "val_PR_AUC", "change_vs_all"])
    print(abl.sort_values("change_vs_all", ascending=False).round(4).to_string(index=False))

    # Step 2: apply the rule and evaluate on test once
    drop = abl.loc[abl.change_vs_all > MIN_GAIN, "dropped_feature"].tolist()
    reduced = [f for f in FEATURES if f not in drop]
    print(f"\nDropped by validation rule: {drop if drop else 'none'}")

    for name, feats in [("all features", FEATURES), ("reduced", reduced)]:
        pr, roc = fit_eval(feats, train, test)
        print(f"TEST {name}: PR-AUC {pr:.3f} ROC-AUC {roc:.3f}")


if __name__ == "__main__":
    main()
