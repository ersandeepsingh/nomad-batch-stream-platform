-- 002_fraud.sql — streaming fraud scoring: dedup ledger, alerts, ground truth.
--
-- This schema is the concrete half of ADR-007. The delivery guarantee is
-- at-least-once, and the thing that makes at-least-once safe is that every
-- write is keyed on trans_num, which the dataset already guarantees unique.

-- Every transaction the consumer has durably processed.
--
-- trans_num is the primary key, so a redelivered event collides instead of
-- being counted twice. The consumer writes with
--   INSERT ... ON CONFLICT (trans_num) DO NOTHING
-- and only XACKs after this commit. A crash between commit and ack causes a
-- redelivery, which this table absorbs.
--
-- The invariant that proves it held:
--   SELECT count(*), count(DISTINCT trans_num) FROM processed_transactions;
-- The two must be equal. They are equal by construction here, which is the
-- point: the database enforces the guarantee rather than the application
-- remembering to.
CREATE TABLE IF NOT EXISTS processed_transactions (
    trans_num     text        PRIMARY KEY,

    score         real        NOT NULL,
    is_flagged    boolean     NOT NULL,

    -- Event time from the source record, distinct from processing time. The
    -- difference between the two is consumer lag in seconds, which is a
    -- first-class observable per acceptance row B6.
    event_time    timestamptz NOT NULL,
    processed_at  timestamptz NOT NULL DEFAULT now(),

    -- Which allocation processed it. Useful when reasoning about consumer
    -- group rebalances during the 1 -> 3 -> 1 scaling demo.
    consumer_id   text
);

-- Lag and throughput queries are time-ordered.
CREATE INDEX IF NOT EXISTS processed_transactions_event_time_idx
    ON processed_transactions (event_time);

-- Flagged transactions only. Kept separate from the ledger above because the
-- dataset is under 1% fraud: alerting and dashboards read this table, and
-- keeping it small means they stay fast even as the ledger grows to millions.
CREATE TABLE IF NOT EXISTS fraud_alerts (
    trans_num   text        PRIMARY KEY
                            REFERENCES processed_transactions(trans_num) ON DELETE CASCADE,

    score       real        NOT NULL,
    amt         numeric(12,2) NOT NULL,
    category    text        NOT NULL,
    merchant    text        NOT NULL,
    cc_num      text        NOT NULL,

    created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS fraud_alerts_created_at_idx
    ON fraud_alerts (created_at);

-- Held-out labels.
--
-- The producer strips is_fraud from every emitted event, so the consumer can
-- never see the answer. Labels are loaded here separately, which is what makes
-- an honest after-the-fact comparison possible. Nothing on the serving path
-- reads this table.
CREATE TABLE IF NOT EXISTS ground_truth (
    trans_num  text    PRIMARY KEY,
    is_fraud   boolean NOT NULL
);
