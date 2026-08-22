package store

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
)

// ErrNoWork means there is nothing claimable right now.
var ErrNoWork = errors.New("no claimable chunk")

// Chunk is a claimed unit of work.
type Chunk struct {
	JobID      string
	ChunkIndex int
	Attempts   int
	Rows       []InputRow
}

type InputRow struct {
	RowID int
	Text  string
}

// ClaimChunk takes ownership of one chunk for leaseFor, and returns its rows.
//
// This is the centre of the design, so the query is worth reading closely:
//
//	FOR UPDATE SKIP LOCKED   two workers polling simultaneously take different
//	                         chunks instead of one blocking on the other. This
//	                         is what makes the pool scale without a coordinator.
//
//	status = 'pending' OR    the second half is the failure story. A worker that
//	lease_expires_at < now() dies holding a chunk leaves it 'claimed' forever;
//	                         once its lease expires the chunk becomes claimable
//	                         again and a survivor picks it up. No reaper process,
//	                         no heartbeat protocol — expiry IS the recovery.
//
// A claim is not a promise that the work happens. It is a promise that nobody
// else will start the same chunk for leaseFor. Correctness when that promise
// is broken (a slow worker whose lease expires while it is still running) comes
// from the result write being idempotent, not from the lease.
func (s *Store) ClaimChunk(ctx context.Context, workerID string, leaseFor time.Duration, maxAttempts int) (*Chunk, error) {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, fmt.Errorf("begin claim: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var c Chunk
	err = tx.QueryRow(ctx, `
		UPDATE batch_chunks SET
			status           = 'claimed',
			claimed_by       = $1,
			claimed_at       = now(),
			lease_expires_at = now() + $2::interval,
			attempts         = attempts + 1
		WHERE (job_id, chunk_index) IN (
			SELECT job_id, chunk_index FROM batch_chunks
			WHERE attempts < $3
			  AND (status = 'pending'
			       OR (status = 'claimed' AND lease_expires_at < now()))
			ORDER BY job_id, chunk_index
			FOR UPDATE SKIP LOCKED
			LIMIT 1
		)
		RETURNING job_id::text, chunk_index, attempts`,
		workerID, leaseFor.String(), maxAttempts,
	).Scan(&c.JobID, &c.ChunkIndex, &c.Attempts)

	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrNoWork
	}
	if err != nil {
		return nil, fmt.Errorf("claim chunk: %w", err)
	}

	rows, err := tx.Query(ctx, `
		SELECT row_id, input_text FROM batch_items
		WHERE job_id = $1 AND chunk_index = $2
		ORDER BY row_id`, c.JobID, c.ChunkIndex)
	if err != nil {
		return nil, fmt.Errorf("load chunk rows: %w", err)
	}
	for rows.Next() {
		var r InputRow
		if err := rows.Scan(&r.RowID, &r.Text); err != nil {
			rows.Close()
			return nil, fmt.Errorf("scan chunk row: %w", err)
		}
		c.Rows = append(c.Rows, r)
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return nil, fmt.Errorf("read chunk rows: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return nil, fmt.Errorf("commit claim: %w", err)
	}
	return &c, nil
}

// ScoredRow is one result to persist.
type ScoredRow struct {
	RowID      int
	Label      string
	Confidence float64
}

// CompleteChunk writes results and releases the chunk, in one transaction.
//
// Atomicity matters: a worker that wrote results but died before marking the
// chunk done would leave the chunk claimable, and the retry would re-score rows
// that already had answers. That is survivable precisely because this write is
// idempotent — the UPDATE targets rows by primary key, so re-scoring overwrites
// rather than appending. Combined with the composite key on batch_items, a
// chunk can be executed any number of times and the table still holds exactly
// one row per (job_id, row_id).
//
// That invariant is what the worker-failure demo asserts:
//
//	SELECT count(*), count(DISTINCT row_id) FROM batch_items WHERE job_id = ...
//
// Results go in with a single UPDATE ... FROM unnest(...) rather than a
// statement per row: 2,000 round trips per chunk would make Postgres the
// bottleneck long before the scoring did.
func (s *Store) CompleteChunk(ctx context.Context, jobID string, chunkIndex int, results []ScoredRow) error {
	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return fmt.Errorf("begin complete: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if len(results) > 0 {
		rowIDs := make([]int32, len(results))
		labels := make([]string, len(results))
		confidences := make([]float32, len(results))
		for i, r := range results {
			rowIDs[i] = int32(r.RowID)
			labels[i] = r.Label
			confidences[i] = float32(r.Confidence)
		}

		if _, err := tx.Exec(ctx, `
			UPDATE batch_items bi SET
				predicted_label = v.label,
				confidence      = v.confidence,
				scored_at       = now()
			FROM (
				SELECT unnest($2::int[])   AS row_id,
				       unnest($3::text[])  AS label,
				       unnest($4::real[])  AS confidence
			) v
			WHERE bi.job_id = $1 AND bi.row_id = v.row_id`,
			jobID, rowIDs, labels, confidences,
		); err != nil {
			return fmt.Errorf("write results: %w", err)
		}
	}

	if _, err := tx.Exec(ctx, `
		UPDATE batch_chunks SET
			status           = 'done',
			claimed_by       = NULL,
			lease_expires_at = NULL,
			last_error       = NULL
		WHERE job_id = $1 AND chunk_index = $2`,
		jobID, chunkIndex,
	); err != nil {
		return fmt.Errorf("mark chunk done: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return fmt.Errorf("commit complete: %w", err)
	}
	return nil
}

// FailChunk records an error and releases the chunk.
//
// It goes back to 'pending' rather than 'failed' so another worker can retry.
// The attempts counter is what eventually stops the retry loop: once a chunk
// reaches maxAttempts the claim query stops selecting it, and MarkExhausted
// turns it into a terminal failure instead of leaving it invisible.
func (s *Store) FailChunk(ctx context.Context, jobID string, chunkIndex int, cause error, maxAttempts int) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE batch_chunks SET
			status           = CASE WHEN attempts >= $4 THEN 'failed' ELSE 'pending' END,
			claimed_by       = NULL,
			lease_expires_at = NULL,
			last_error       = $3
		WHERE job_id = $1 AND chunk_index = $2`,
		jobID, chunkIndex, cause.Error(), maxAttempts)
	if err != nil {
		return fmt.Errorf("fail chunk: %w", err)
	}
	return nil
}

// ReleaseChunk puts a chunk back without counting it as a failure. Used on
// graceful shutdown: the work was not attempted to completion, and making the
// next worker wait out the full lease would be pointless latency.
func (s *Store) ReleaseChunk(ctx context.Context, jobID string, chunkIndex int) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE batch_chunks SET
			status           = 'pending',
			claimed_by       = NULL,
			lease_expires_at = NULL,
			attempts         = GREATEST(attempts - 1, 0)
		WHERE job_id = $1 AND chunk_index = $2 AND status = 'claimed'`,
		jobID, chunkIndex)
	return err
}

// ExpiredLeases counts chunks whose lease has run out — i.e. work that was
// claimed by a worker that is no longer making progress. Exported as a metric
// so worker death is observable rather than merely survivable.
func (s *Store) ExpiredLeases(ctx context.Context) (int, error) {
	var n int
	err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM batch_chunks
		WHERE status = 'claimed' AND lease_expires_at < now()`).Scan(&n)
	return n, err
}

// PendingChunks is the scheduler-facing queue depth, in chunks.
func (s *Store) PendingChunks(ctx context.Context) (int, error) {
	var n int
	err := s.pool.QueryRow(ctx, `
		SELECT count(*) FROM batch_chunks WHERE status IN ('pending','claimed')`).Scan(&n)
	return n, err
}
