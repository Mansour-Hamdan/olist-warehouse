# Late-delivery model: results and caveats

Training data: `sql/ml_training_view.sql` (96,476 delivered orders, September 2016 to August 2018).
Features use only information known at purchase time. Approval, handover and delivery timestamps are excluded.
Target: `is_late` (delivered after the estimated delivery date). Overall late rate: 8.1%.

## Results

| Setup | Model | ROC-AUC | PR-AUC |
|---|---|---|---|
| Time split (train on the earliest 80%, test on the latest 20%) | Estimated delivery window only | 0.797 | 0.253 |
| Time split | Gradient boosting, all features | 0.685 | 0.091 |
| Random split (stratified) | Estimated delivery window only | 0.559 | 0.119 |
| Random split (stratified) | Gradient boosting, all features | 0.774 | 0.282 |

The time split is the honest test, because a deployed model only sees orders placed after it was trained.

## What the results show

1. **The estimated delivery window is the most reliable signal.** On the time split it outperforms the full model. Orders with very short estimates are late most often: 37% of orders estimated at 2–5 days were late, falling to 2.5% for estimates over 40 days. The rate is flat at about 5–9% for estimates between 10 and 35 days.
2. **The late rate is not stable over time.** It was 4–5% in most of 2017, rose to 14.6% in Q1 2018, and fell to 5.1% in Q2 2018. The time-split test mostly covers the recovery period, so the full model's extra features, which are learned from the earlier period, don't transfer.
3. **Lagged outcomes do not fix this.** A trailing late rate computed from orders placed 30–60 days earlier has a ROC-AUC of 0.316 on the test period. It points the wrong way during a regime change, so it cannot predict a shift that has already happened.
4. **The full model works within a period.** The random-split results show the other features (product size, customer state, category, payment plan, seller–customer distance) are informative when the training and test data cover the same period.

## Caveats

- Lateness in this dataset appears to depend on operational events, such as the Q1 2018 spike, that are not captured by purchase-time features. Any model will be least accurate during such events.
- The time split has a 2018 cutoff of about 26 May 2018. A new cutoff would give different numbers, so treat the comparison as indicative rather than exact.
- ROC-AUC on the time split is measured on 19,296 orders with 1,021 late. Small changes in the cutoff move the results.

## Recommended next steps

- Retrain regularly on recent data, and monitor the late rate and model accuracy by month.
- Add an operational signal that is known at purchase time, such as the volume of orders placed the same week, to capture regime changes.
- Use the estimated window as the baseline for any production claim, and report the gain over it.
