#!/usr/bin/env python3
"""Download the two datasets into ./data. Nothing here is ever committed.

The assignment is explicit: "Pull them with `datasets` / `pandas` in a `make
data` target — do not commit them to the repo." `data/` is git-ignored in full,
and `make validate-layout` would fail if that rule disappeared.

Both datasets are written as Parquet rather than CSV: it is smaller on a disk
that is chronically short here, it preserves dtypes so the training script does
not have to re-infer them, and it reads back an order of magnitude faster.

Idempotent. An existing file is left alone unless --force is passed, because
re-downloading 1.85M rows to re-run a training script is a waste of everyone's
afternoon.
"""

from __future__ import annotations

import argparse
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DATA_DIR = REPO_ROOT / "data"

# Service A: news topic classification. 120,000 train rows is exactly the batch
# demonstration size the brief asks for.
AG_NEWS_REPO = "fancyzhx/ag_news"

# Service B: synthetic card transactions, ~1.85M rows with a real time axis and
# a genuine unique key (trans_num) to dedup on.
CARD_REPO = "pointe77/credit-card-transaction"


def log(msg: str) -> None:
    print(f"[data] {msg}", flush=True)


def already_present(path: Path, force: bool) -> bool:
    if path.exists() and not force:
        size_mb = path.stat().st_size / 1_048_576
        log(f"skip {path.relative_to(REPO_ROOT)} ({size_mb:.1f} MB, already present)")
        return True
    return False


def fetch_ag_news(force: bool) -> None:
    from datasets import load_dataset

    train_path = DATA_DIR / "agnews_train.parquet"
    test_path = DATA_DIR / "agnews_test.parquet"

    if already_present(train_path, force) and already_present(test_path, force):
        return

    log(f"downloading {AG_NEWS_REPO}")
    ds = load_dataset(AG_NEWS_REPO)

    for split, path in (("train", train_path), ("test", test_path)):
        df = ds[split].to_pandas()
        df.to_parquet(path, index=False)
        log(f"wrote {path.relative_to(REPO_ROOT)}: {len(df):,} rows")


def fetch_card_transactions(force: bool) -> None:
    from datasets import load_dataset

    train_path = DATA_DIR / "card_train.parquet"
    test_path = DATA_DIR / "card_test.parquet"

    if already_present(train_path, force) and already_present(test_path, force):
        return

    log(f"downloading {CARD_REPO} (this is the big one, ~1.85M rows)")
    ds = load_dataset(CARD_REPO)

    # The repo's split names are not guaranteed to be train/test; map whatever
    # is there onto the two files we want rather than assuming.
    splits = list(ds.keys())
    log(f"available splits: {splits}")

    mapping = {}
    for name in splits:
        lowered = name.lower()
        if "train" in lowered:
            mapping[train_path] = name
        elif "test" in lowered or "valid" in lowered:
            mapping[test_path] = name

    if not mapping:
        # Single unnamed split: take it as train and leave test absent.
        mapping[train_path] = splits[0]

    for path, split in mapping.items():
        df = ds[split].to_pandas()
        df.to_parquet(path, index=False)
        log(f"wrote {path.relative_to(REPO_ROOT)}: {len(df):,} rows, {len(df.columns)} columns")

    write_replay_csv(force)


def write_replay_csv(force: bool) -> None:
    """Emit the replay file the Go producer reads.

    Go has no convenient Parquet reader, so the columns the producer needs are
    written out as CSV here.

    Note that `is_fraud` IS included. That is deliberate: the brief requires the
    producer itself to strip the label from what it publishes, so the producer
    has to be handed a file that still contains it. Stripping the column here
    would move that responsibility into a Python data-prep step and make the
    guarantee unverifiable from the producer's code.

    Rows are sorted by unix_time because that is the replay clock — the
    producer replays in event order at wall-clock, Nx, or max speed.
    """
    import pandas as pd

    replay_path = DATA_DIR / "card_replay.csv"
    if already_present(replay_path, force):
        return

    columns = [
        "trans_num", "unix_time", "cc_num", "amt", "category", "merchant",
        "city_pop", "lat", "long", "merch_lat", "merch_long", "is_fraud",
    ]

    frames = []
    for name in ("card_train.parquet", "card_test.parquet"):
        p = DATA_DIR / name
        if p.exists():
            frames.append(pd.read_parquet(p, columns=columns))

    if not frames:
        log("no card parquet files present; skipping replay CSV")
        return

    df = pd.concat(frames).sort_values("unix_time", kind="stable")
    df.to_csv(replay_path, index=False)
    log(f"wrote {replay_path.relative_to(REPO_ROOT)}: {len(df):,} rows in unix_time order")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--force", action="store_true", help="re-download even if the file exists"
    )
    parser.add_argument(
        "--only",
        choices=("agnews", "card", "all"),
        default="all",
        help="download only one dataset (default: all)",
    )
    args = parser.parse_args()

    DATA_DIR.mkdir(parents=True, exist_ok=True)

    if args.only in ("agnews", "all"):
        fetch_ag_news(args.force)
    if args.only in ("card", "all"):
        fetch_card_transactions(args.force)

    log("done")
    log(f"data/ is git-ignored; nothing here is committed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
