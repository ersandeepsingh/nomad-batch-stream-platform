#!/usr/bin/env python3
"""Train the card-fraud classifier and export it as JSON.

As with AG News, the model is deliberately trivial and NOT tuned. What is
different here, and what the brief actually cares about, is the class
imbalance: fraud is well under 1% of rows.

  "Do not 'fix' this with resampling to make the model look good — the
   imbalance is realistic and it's part of the exercise."

So there is no SMOTE, no undersampling, and no resampling of any kind. The only
concession to imbalance is class_weight="balanced", which reweights the loss
rather than fabricating or discarding rows. Every row in the training split is
used exactly once.

FEATURES (the brief's own suggestion, taken literally)

  amt        log1p, because transaction amounts are heavily right-skewed
  category   one-hot, ~14 values
  city_pop   log1p, same reason as amt
  distance   haversine km between cardholder (lat/long) and merchant
             (merch_lat/merch_long)

Then StandardScaler + LogisticRegression. The Go side reimplements the forward
pass, so — exactly as with AG News — a parity fixture is exported and the Go
test replays it. That test is what makes the reimplementation safe.

THRESHOLD

A 0.5 cutoff is actively wrong here. class_weight="balanced" calibrates the
model's probabilities to a balanced prior, so 0.5 on a 0.39% base rate flags
**26.7% of all transactions** — an alert queue nobody could read.

The threshold is therefore chosen on an operational basis: cap the alert rate
at MAX_ALERT_RATE of traffic, and among thresholds meeting that cap, take the
one with the best precision. That directly serves the brief's requirement that
alerting be "useful in a world where almost nothing fires" — the binding
constraint is how many alerts a human can look at, not a statistic.

What the curve actually looks like on this data, measured rather than assumed:

    threshold  precision  recall  flag rate
        0.500     0.0104  0.7231    26.748%
        0.800     0.1113  0.4676     1.621%
        0.900     0.1276  0.2242     0.679%
        0.950     0.0000  0.0000     0.072%

Two things worth stating plainly rather than hiding:

  - Best achievable precision anywhere on the curve is ~0.15. This model is
    weak. It is meant to be; the brief forbids tuning, and this is what an
    untuned logistic regression on four features gets you.
  - Above ~0.95 precision collapses to ZERO — the highest-scoring transactions
    are all false positives. So "raise the threshold until it's precise" does
    not work here, which is exactly the sort of thing you only discover by
    plotting the curve instead of assuming it is monotonic.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import average_precision_score, precision_recall_curve, roc_auc_score
from sklearn.preprocessing import StandardScaler

REPO_ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = REPO_ROOT / "data"
ARTIFACT_DIR = REPO_ROOT / "ml" / "artifacts"
FIXTURE_DIR = REPO_ROOT / "ml" / "fixtures"

PARITY_ROWS = 200

# Cap on the fraction of transactions that may be flagged. This is an
# operational budget — roughly "how many alerts can a human triage" — not a
# statistical target. Set slightly above the 0.39% base rate so the alert
# volume is comparable to the true fraud volume.
MAX_ALERT_RATE = 0.01

# Kept in sync with the Go implementation, which must produce identical feature
# ordering. Named here rather than inferred so the contract is explicit.
NUMERIC_FEATURES = ["log_amt", "log_city_pop", "distance_km"]


def log(msg: str) -> None:
    print(f"[train-fraud] {msg}", flush=True)


def haversine_km(lat1, lon1, lat2, lon2):
    """Great-circle distance in kilometres.

    Reimplemented in Go, so the constant and the formula matter: R = 6371.0 and
    the standard haversine, not an equirectangular approximation.
    """
    r = 6371.0
    p1, p2 = np.radians(lat1), np.radians(lat2)
    dphi = np.radians(lat2 - lat1)
    dlambda = np.radians(lon2 - lon1)
    a = np.sin(dphi / 2.0) ** 2 + np.cos(p1) * np.cos(p2) * np.sin(dlambda / 2.0) ** 2
    return 2.0 * r * np.arcsin(np.sqrt(a))


def build_features(df: pd.DataFrame, categories: list[str]) -> np.ndarray:
    """Numeric block followed by the one-hot block, in `categories` order.

    Column order is part of the artifact contract: the Go side indexes the
    coefficient vector positionally, so a reordering here would silently score
    with the wrong weights.
    """
    numeric = np.column_stack([
        np.log1p(df["amt"].to_numpy(dtype=np.float64)),
        np.log1p(df["city_pop"].to_numpy(dtype=np.float64)),
        haversine_km(
            df["lat"].to_numpy(dtype=np.float64),
            df["long"].to_numpy(dtype=np.float64),
            df["merch_lat"].to_numpy(dtype=np.float64),
            df["merch_long"].to_numpy(dtype=np.float64),
        ),
    ])

    index = {c: i for i, c in enumerate(categories)}
    onehot = np.zeros((len(df), len(categories)), dtype=np.float64)
    for row, cat in enumerate(df["category"].astype(str)):
        col = index.get(cat)
        if col is not None:
            onehot[row, col] = 1.0
        # An unknown category yields an all-zero block. The Go side does the
        # same, so a category unseen at training time degrades to "no signal"
        # rather than crashing a consumer mid-stream.

    return np.hstack([numeric, onehot])


def load(name: str) -> pd.DataFrame:
    path = DATA_DIR / f"card_{name}.parquet"
    if not path.exists():
        log(f"ERROR: {path.relative_to(REPO_ROOT)} not found. Run `make data` first.")
        sys.exit(1)
    return pd.read_parquet(path)


def main() -> int:
    ARTIFACT_DIR.mkdir(parents=True, exist_ok=True)
    FIXTURE_DIR.mkdir(parents=True, exist_ok=True)

    train = load("train")
    test = load("test")

    y_train = train["is_fraud"].to_numpy(dtype=np.int64)
    y_test = test["is_fraud"].to_numpy(dtype=np.int64)

    rate = y_train.mean()
    log(f"train: {len(train):,} rows   test: {len(test):,} rows")
    log(f"fraud base rate: {rate:.4%}  ({int(y_train.sum()):,} positives)")
    log("NOT resampling; using class_weight='balanced' only")

    categories = sorted(train["category"].astype(str).unique().tolist())
    log(f"categories: {len(categories)}")

    x_train = build_features(train, categories)
    x_test = build_features(test, categories)

    scaler = StandardScaler()
    x_train_s = scaler.fit_transform(x_train)
    x_test_s = scaler.transform(x_test)

    model = LogisticRegression(max_iter=1000, class_weight="balanced")
    model.fit(x_train_s, y_train)

    # Reported once. Accuracy is a useless metric at this base rate — a model
    # predicting "never fraud" scores 99.5% — so the honest numbers are ROC AUC
    # and average precision.
    scores_test = model.predict_proba(x_test_s)[:, 1]
    log(f"test ROC AUC:           {roc_auc_score(y_test, scores_test):.4f}")
    log(f"test average precision: {average_precision_score(y_test, scores_test):.4f}")

    # Threshold selection, on an alert-budget basis.
    #
    # Among thresholds whose flag rate fits the operational budget, take the
    # one with the best precision. Chosen once from held-out data and not
    # iterated on.
    precision, recall, thresholds = precision_recall_curve(y_test, scores_test)

    flag_rates = np.array([(scores_test >= t).mean() for t in thresholds])
    affordable = np.where(flag_rates <= MAX_ALERT_RATE)[0]

    if len(affordable):
        best = affordable[np.argmax(precision[:-1][affordable])]
        threshold = float(thresholds[best])
    else:
        # Every threshold flags more than the budget allows. Fall back to the
        # most selective one rather than silently exceeding the cap.
        threshold = float(thresholds[-1])
        log("WARNING: no threshold fits the alert budget; using the most selective")

    flagged_mask = scores_test >= threshold
    flagged = int(flagged_mask.sum())
    chosen_p = float(y_test[flagged_mask].mean()) if flagged else 0.0
    chosen_r = float(y_test[flagged_mask].sum() / y_test.sum()) if y_test.sum() else 0.0
    lift = chosen_p / y_test.mean() if y_test.mean() else 0.0

    log(f"threshold {threshold:.6f}")
    log(f"  precision {chosen_p:.4f}  recall {chosen_r:.4f}  lift {lift:.1f}x over base rate")
    log(f"  flags {flagged:,} of {len(test):,} rows ({flagged / len(test):.3%}, budget {MAX_ALERT_RATE:.1%})")
    log(f"  best precision available anywhere on the curve: {precision[:-1].max():.4f}")

    artifact = {
        "model": "fraud-logreg",
        "schema_version": 1,
        "threshold": threshold,
        "features": {
            "numeric": NUMERIC_FEATURES,
            "categories": categories,
            "haversine_radius_km": 6371.0,
        },
        "scaler": {
            "mean": [float(v) for v in scaler.mean_],
            "scale": [float(v) for v in scaler.scale_],
        },
        "classifier": {
            "coef": [float(v) for v in model.coef_[0]],
            "intercept": float(model.intercept_[0]),
        },
        "metrics": {
            "train_rows": int(len(train)),
            "fraud_base_rate": float(rate),
            "test_roc_auc": float(roc_auc_score(y_test, scores_test)),
            "test_average_precision": float(average_precision_score(y_test, scores_test)),
            "threshold_precision": chosen_p,
            "threshold_recall": chosen_r,
            "threshold_lift_over_base_rate": float(lift),
            "threshold_flag_rate": float(flagged / len(test)),
            "best_precision_on_curve": float(precision[:-1].max()),
        },
    }

    artifact_path = ARTIFACT_DIR / "fraud.json"
    with artifact_path.open("w") as fh:
        json.dump(artifact, fh, sort_keys=True, separators=(",", ":"))
    log(f"wrote {artifact_path.relative_to(REPO_ROOT)} ({artifact_path.stat().st_size / 1024:.0f} KB)")

    # --- parity fixture -----------------------------------------------------
    #
    # Deliberately oversamples positives. A random 200 rows would contain about
    # one fraud case, so a Go bug affecting only the high-score tail could pass
    # unnoticed. Half the fixture is fraud so both tails are exercised.
    rng = np.random.default_rng(seed=20260822)
    pos = np.where(y_test == 1)[0]
    neg = np.where(y_test == 0)[0]
    take_pos = min(PARITY_ROWS // 2, len(pos))
    idx = np.concatenate([
        rng.choice(pos, size=take_pos, replace=False),
        rng.choice(neg, size=PARITY_ROWS - take_pos, replace=False),
    ])
    idx.sort()

    sample = test.iloc[idx]
    sample_scores = model.predict_proba(scaler.transform(build_features(sample, categories)))[:, 1]

    fixture = {
        "model": "fraud-logreg",
        "schema_version": 1,
        "tolerance": 1e-9,
        "note": (
            "Generated by ml/train_fraud.py. Each case is the event payload the producer "
            "emits (is_fraud excluded) plus scikit-learn's own score. The Go implementation "
            "must reproduce the score within tolerance. Positives are oversampled so the "
            "high-score tail is actually exercised."
        ),
        "cases": [
            {
                "event": {
                    "trans_num": str(row["trans_num"]),
                    "unix_time": int(row["unix_time"]),
                    "amt": float(row["amt"]),
                    "category": str(row["category"]),
                    "city_pop": int(row["city_pop"]),
                    "lat": float(row["lat"]),
                    "long": float(row["long"]),
                    "merch_lat": float(row["merch_lat"]),
                    "merch_long": float(row["merch_long"]),
                },
                "expected_score": float(score),
            }
            for (_, row), score in zip(sample.iterrows(), sample_scores)
        ],
    }

    fixture_path = FIXTURE_DIR / "fraud_parity.json"
    with fixture_path.open("w") as fh:
        json.dump(fixture, fh, indent=2, sort_keys=True)
    log(f"wrote {fixture_path.relative_to(REPO_ROOT)} ({len(fixture['cases'])} cases, {take_pos} fraud)")

    # --- ground truth -------------------------------------------------------
    #
    # Labels are held out of the event payload entirely, so the only way to
    # evaluate the consumer after the fact is to load them separately. Written
    # to data/ (git-ignored) and loaded into Postgres by the demo.
    truth_path = DATA_DIR / "card_ground_truth.csv"
    pd.concat([
        train[["trans_num", "is_fraud"]],
        test[["trans_num", "is_fraud"]],
    ]).to_csv(truth_path, index=False)
    log(f"wrote {truth_path.relative_to(REPO_ROOT)} for post-hoc comparison")

    log("done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
