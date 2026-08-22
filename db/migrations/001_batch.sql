-- 001_batch.sql — batch scoring queue, chunk leases and results.
--
-- Migrations are forward-only and immutable: once applied, a file is never
-- edited. The runner records a checksum per migration and refuses to proceed
-- if a previously applied file has changed, because silently diverging schema
-- between environments is worse than a failed deploy.
--
-- This schema is the durable half of ADR-005: all batch job state lives in
-- PostgreSQL, so a worker dying loses nothing that was committed.

-- Submitted jobs. One row per accepted POST /jobs.
CREATE TABLE IF NOT EXISTS batch_jobs (
    id               uuid        PRIMARY KEY,

    -- Client-supplied Idempotency-Key. The unique constraint is what makes a
    -- retried POST /jobs return the original job instead of creating a second
    -- one; this is the whole mechanism behind acceptance row A7.
    idempotency_key  text        NOT NULL UNIQUE,

    status           text        NOT NULL
                                 CHECK (status IN ('queued','running','done','failed')),
    total_rows       integer     NOT NULL CHECK (total_rows >= 0),
    created_at       timestamptz NOT NULL DEFAULT now(),
    updated_at       timestamptz NOT NULL DEFAULT now()
);

-- Unit of work. Workers claim a chunk, not a job, so a single large submission
-- is drained in parallel across allocations.
CREATE TABLE IF NOT EXISTS batch_chunks (
    job_id            uuid        NOT NULL REFERENCES batch_jobs(id) ON DELETE CASCADE,
    chunk_index       integer     NOT NULL,

    status            text        NOT NULL DEFAULT 'pending'
                                  CHECK (status IN ('pending','claimed','done','failed')),

    -- Lease fields. A claim is only valid until lease_expires_at; a reaper (or
    -- the claim query itself) reclaims anything past its deadline, which is how
    -- a killed worker's chunk gets picked up by a survivor without a human.
    claimed_by        text,
    claimed_at        timestamptz,
    lease_expires_at  timestamptz,

    attempts          integer     NOT NULL DEFAULT 0,
    last_error        text,

    PRIMARY KEY (job_id, chunk_index)
);

-- The claim query is `... WHERE status = 'pending' OR lease_expires_at < now()
-- ORDER BY ... FOR UPDATE SKIP LOCKED`. This partial index keeps that query off
-- a full scan once the table holds several completed 120k-row jobs.
CREATE INDEX IF NOT EXISTS batch_chunks_claimable_idx
    ON batch_chunks (lease_expires_at)
    WHERE status IN ('pending','claimed');

-- Input rows and their scores, in one table.
--
-- The composite primary key is deliberate: re-scoring a chunk after a worker
-- died overwrites exactly the same rows rather than appending duplicates. That
-- is what makes at-least-once chunk execution safe, and it is the invariant the
-- worker-failure demo asserts with
--   SELECT count(*), count(DISTINCT (job_id, row_id)) FROM batch_items.
CREATE TABLE IF NOT EXISTS batch_items (
    job_id           uuid    NOT NULL REFERENCES batch_jobs(id) ON DELETE CASCADE,
    row_id           integer NOT NULL,
    chunk_index      integer NOT NULL,

    input_text       text    NOT NULL,

    -- NULL until scored.
    predicted_label  text,
    confidence       real,
    scored_at        timestamptz,

    PRIMARY KEY (job_id, row_id)
);

-- Serving GET /jobs/{id}/results pages by row_id within a job, and the status
-- endpoint counts scored versus unscored rows.
CREATE INDEX IF NOT EXISTS batch_items_unscored_idx
    ON batch_items (job_id, chunk_index)
    WHERE predicted_label IS NULL;
