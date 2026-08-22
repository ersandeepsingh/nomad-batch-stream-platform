#!/usr/bin/env python3
"""Train the AG News topic classifier and export it as JSON.

The model is deliberately trivial and is NOT tuned. The brief is explicit:
"We are not evaluating model quality, feature engineering, or accuracy. Do not
tune anything." Accuracy is reported once, here, and never optimised.

WHAT THIS EXPORTS AND WHY

Serving happens in Go (ADR-001), so the model has to cross a language boundary.
The brief offers three routes and endorses this one: dump the vocabulary and
coefficients to JSON and implement the forward pass by hand. No ONNX, no native
runtime in the image, no Python sidecar.

The cost of that choice is that scikit-learn's TF-IDF transform gets
reimplemented in Go, and the two can silently drift. Everything below is
arranged to make drift detectable:

  1. The vectorizer is configured with explicit values rather than defaults, so
     the Go side has a written contract instead of having to know scikit-learn's
     defaults by heart.
  2. A parity fixture is exported alongside the model: fixed input rows with
     scikit-learn's own predictions. The Go test replays it and asserts
     agreement. That test is the whole reason this approach is safe.

TF-IDF DETAILS THE GO SIDE MUST MATCH EXACTLY

  - lowercase, then tokenize with r"(?u)\\b\\w\\w+\\b"  (2+ word chars)
  - term frequency is a raw count (sublinear_tf=False)
  - idf = ln((1 + n) / (1 + df)) + 1                    (smooth_idf=True)
  - tf-idf = tf * idf, then L2-normalise the row
  - decision = argmax(W @ x + b), probabilities via softmax (multinomial)
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np
import pandas as pd
from sklearn.feature_extraction.text import TfidfVectorizer
from sklearn.linear_model import LogisticRegression
from sklearn.metrics import accuracy_score

REPO_ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = REPO_ROOT / "data"
ARTIFACT_DIR = REPO_ROOT / "ml" / "artifacts"
FIXTURE_DIR = REPO_ROOT / "ml" / "fixtures"

# AG News label order is fixed by the dataset.
CLASS_NAMES = ["World", "Sports", "Business", "Sci/Tech"]

# Capping the vocabulary is a serving decision, not an accuracy one: the
# vocabulary ships inside the service image, so an uncapped vocabulary would
# bloat every image and every allocation's memory. 50k keeps the artifact a few
# megabytes.
MAX_FEATURES = 50_000

# Number of rows exported for the Go parity test.
PARITY_ROWS = 200

TOKEN_PATTERN = r"(?u)\b\w\w+\b"


def log(msg: str) -> None:
    print(f"[train] {msg}", flush=True)


def load_split(name: str) -> pd.DataFrame:
    path = DATA_DIR / f"agnews_{name}.parquet"
    if not path.exists():
        log(f"ERROR: {path.relative_to(REPO_ROOT)} not found. Run `make data` first.")
        sys.exit(1)
    return pd.read_parquet(path)


def main() -> int:
    ARTIFACT_DIR.mkdir(parents=True, exist_ok=True)
    FIXTURE_DIR.mkdir(parents=True, exist_ok=True)

    train = load_split("train")
    test = load_split("test")
    log(f"train: {len(train):,} rows   test: {len(test):,} rows")

    # Every parameter that affects the transform is stated explicitly, even
    # where it matches the scikit-learn default. The Go implementation is
    # written against this block; leaving a default implicit here would mean
    # the Go side has to infer it.
    vectorizer = TfidfVectorizer(
        lowercase=True,
        token_pattern=TOKEN_PATTERN,
        ngram_range=(1, 1),
        max_features=MAX_FEATURES,
        sublinear_tf=False,
        smooth_idf=True,
        norm="l2",
        dtype=np.float64,
    )

    log("fitting TF-IDF")
    x_train = vectorizer.fit_transform(train["text"])
    log(f"vocabulary: {len(vectorizer.vocabulary_):,} terms")

    log("fitting logistic regression (defaults; not tuned)")
    model = LogisticRegression(max_iter=1000)
    model.fit(x_train, train["label"])

    # Reported once, for the record. Not optimised, not iterated on.
    x_test = vectorizer.transform(test["text"])
    accuracy = accuracy_score(test["label"], model.predict(x_test))
    log(f"test accuracy: {accuracy:.4f}  (reported, not tuned)")

    # --- artifact ----------------------------------------------------------
    #
    # Written with sorted keys and a stable float repr so that retraining on
    # unchanged data produces a byte-identical file. That makes the artifact's
    # content hash meaningful as a model version.

    vocabulary = {term: int(idx) for term, idx in vectorizer.vocabulary_.items()}

    artifact = {
        "model": "agnews-tfidf-logreg",
        "schema_version": 1,
        "classes": CLASS_NAMES,
        "vectorizer": {
            "lowercase": True,
            "token_pattern": TOKEN_PATTERN,
            "sublinear_tf": False,
            "smooth_idf": True,
            "norm": "l2",
            "vocabulary": vocabulary,
            "idf": [float(v) for v in vectorizer.idf_],
        },
        "classifier": {
            "coef": [[float(v) for v in row] for row in model.coef_],
            "intercept": [float(v) for v in model.intercept_],
        },
        "metrics": {
            "test_accuracy": float(accuracy),
            "train_rows": int(len(train)),
            "vocabulary_size": len(vocabulary),
        },
    }

    artifact_path = ARTIFACT_DIR / "agnews.json"
    with artifact_path.open("w") as fh:
        json.dump(artifact, fh, sort_keys=True, separators=(",", ":"))
    size_mb = artifact_path.stat().st_size / 1_048_576
    log(f"wrote {artifact_path.relative_to(REPO_ROOT)} ({size_mb:.1f} MB)")

    # --- parity fixture ----------------------------------------------------
    #
    # The single highest-value test in this repository. It pins scikit-learn's
    # own output for a fixed sample so the hand-written Go forward pass can be
    # asserted against it. Without this, "the Go implementation matches" is a
    # hope rather than a fact.
    #
    # Rows are taken deterministically (a fixed seed) so the fixture is stable
    # across runs, and probabilities are exported in full rather than just the
    # argmax — a label can match by luck while the maths is subtly wrong.

    rng = np.random.default_rng(seed=20260821)
    sample_idx = rng.choice(len(test), size=PARITY_ROWS, replace=False)
    sample = test.iloc[sorted(sample_idx)]

    probabilities = model.predict_proba(vectorizer.transform(sample["text"]))
    predictions = probabilities.argmax(axis=1)

    fixture = {
        "model": "agnews-tfidf-logreg",
        "schema_version": 1,
        "tolerance": 1e-6,
        "note": (
            "Generated by ml/train_agnews.py. Each case records scikit-learn's own "
            "output for the given text. The Go implementation must reproduce these "
            "probabilities within tolerance; matching only the label is not enough, "
            "because a label can be right while the transform is subtly wrong."
        ),
        "cases": [
            {
                "text": str(text),
                "expected_label": CLASS_NAMES[int(pred)],
                "expected_probabilities": [float(p) for p in probs],
            }
            for text, pred, probs in zip(sample["text"], predictions, probabilities)
        ],
    }

    fixture_path = FIXTURE_DIR / "agnews_parity.json"
    with fixture_path.open("w") as fh:
        json.dump(fixture, fh, indent=2, sort_keys=True)
    log(f"wrote {fixture_path.relative_to(REPO_ROOT)} ({len(fixture['cases'])} cases)")

    log("done")
    return 0


if __name__ == "__main__":
    sys.exit(main())
