// Package store is every database interaction the batch scorer makes.
//
// All job state lives in PostgreSQL — job rows, chunk leases, and results.
// That is the decision in ADR-005, and it is what gives one-sentence answers
// to the four things the brief probes for in Part 2:
//
//	how work executes      workers claim chunks with FOR UPDATE SKIP LOCKED
//	state on worker death  the lease expires and a survivor reclaims the chunk
//	retry safety           a unique index on the idempotency key
//	backpressure           queue depth is a SELECT, so admission can consult it
package store

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
)

// Job statuses, mirroring the CHECK constraint in 001_batch.sql.
const (
	StatusQueued  = "queued"
	StatusRunning = "running"
	StatusDone    = "done"
	StatusFailed  = "failed"
)

// Chunk statuses.
const (
	ChunkPending = "pending"
	ChunkClaimed = "claimed"
	ChunkDone    = "done"
	ChunkFailed  = "failed"
)

// ErrJobNotFound is returned when a job id does not exist.
var ErrJobNotFound = errors.New("job not found")

// Store owns a connection pool.
type Store struct {
	pool *pgxpool.Pool
}

func New(pool *pgxpool.Pool) *Store { return &Store{pool: pool} }

func (s *Store) Pool() *pgxpool.Pool { return s.pool }

// Ping is the dependency check behind /readyz. It issues a real round trip
// rather than inspecting pool state, because a pool can hold conns to a server
// that has stopped answering.
func (s *Store) Ping(ctx context.Context) error {
	return s.pool.Ping(ctx)
}

// --- job creation -----------------------------------------------------------

// CreateJobResult reports what happened to a submission.
type CreateJobResult struct {
	JobID     string
	TotalRows int
	Chunks    int
	// Duplicate is true when this idempotency key already existed, in which
	// case JobID is the ORIGINAL job and nothing new was written.
	Duplicate bool
}

// RowSource yields input rows one at a time.
//
// An interface rather than a slice on purpose: the API handler streams the
// request body, so a 120,000-row submission never exists in memory all at
// once. Taking []string here would have quietly reintroduced that.
type RowSource interface {
	// Next returns the next row, or io.EOF when exhausted.
	Next() (string, error)
}

// CreateJob ingests a submission and leaves it queued.
//
// Everything happens in one transaction: the job row, all chunk rows, and all
// item rows. A submission is therefore all-or-nothing — there is no state where
// a job exists with half its rows, which would otherwise show up much later as
// a job that completes with the wrong count.
//
// Rows stream in and are flushed to PostgreSQL with CopyFrom every chunkSize
// rows, so peak memory is bounded by chunkSize and not by the size of the
// submission. That bound is what makes a 200,000-row request survivable.
//
// The idempotency key carries the retry story. A second submission with the
// same key hits the unique index, and we return the original job id instead of
// creating a duplicate.
func (s *Store) CreateJob(ctx context.Context, jobID, idempotencyKey string, src RowSource, chunkSize int) (*CreateJobResult, error) {
	if chunkSize <= 0 {
		return nil, fmt.Errorf("chunkSize must be positive, got %d", chunkSize)
	}

	// Check for an existing key before doing any ingest work. This is an
	// optimisation, not the correctness mechanism — two concurrent retries can
	// both miss here, and the unique index below is what actually decides.
	if existing, total, err := s.jobByIdempotencyKey(ctx, idempotencyKey); err == nil {
		return &CreateJobResult{JobID: existing, TotalRows: total, Duplicate: true}, nil
	} else if !errors.Is(err, ErrJobNotFound) {
		return nil, err
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return nil, fmt.Errorf("begin: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if _, err := tx.Exec(ctx,
		`INSERT INTO batch_jobs (id, idempotency_key, status, total_rows)
		 VALUES ($1, $2, $3, 0)`,
		jobID, idempotencyKey, StatusQueued,
	); err != nil {
		// Lost the race with a concurrent identical submission. The unique
		// index did its job; return the winner rather than an error.
		var pgErr *pgconn.PgError
		if errors.As(err, &pgErr) && pgErr.Code == "23505" {
			existing, total, lookupErr := s.jobByIdempotencyKey(ctx, idempotencyKey)
			if lookupErr != nil {
				return nil, fmt.Errorf("duplicate key but original job not found: %w", lookupErr)
			}
			return &CreateJobResult{JobID: existing, TotalRows: total, Duplicate: true}, nil
		}
		return nil, fmt.Errorf("insert job: %w", err)
	}

	total, chunks, err := copyRows(ctx, tx, jobID, src, chunkSize)
	if err != nil {
		return nil, err
	}

	if total == 0 {
		return nil, fmt.Errorf("submission contained no rows")
	}

	if _, err := tx.Exec(ctx,
		`UPDATE batch_jobs SET total_rows = $2, updated_at = now() WHERE id = $1`,
		jobID, total,
	); err != nil {
		return nil, fmt.Errorf("set total_rows: %w", err)
	}

	if err := tx.Commit(ctx); err != nil {
		return nil, fmt.Errorf("commit: %w", err)
	}

	return &CreateJobResult{JobID: jobID, TotalRows: total, Chunks: chunks}, nil
}

// copyRows streams the source into batch_items and batch_chunks.
func copyRows(ctx context.Context, tx pgx.Tx, jobID string, src RowSource, chunkSize int) (int, int, error) {
	type item struct {
		rowID      int
		chunkIndex int
		text       string
	}

	buf := make([]item, 0, chunkSize)
	total := 0
	chunkIndex := 0

	flush := func() error {
		if len(buf) == 0 {
			return nil
		}
		rows := buf
		_, err := tx.CopyFrom(ctx,
			pgx.Identifier{"batch_items"},
			[]string{"job_id", "row_id", "chunk_index", "input_text"},
			pgx.CopyFromSlice(len(rows), func(i int) ([]any, error) {
				return []any{jobID, rows[i].rowID, rows[i].chunkIndex, rows[i].text}, nil
			}),
		)
		if err != nil {
			return fmt.Errorf("copy items: %w", err)
		}
		buf = buf[:0]
		return nil
	}

	for {
		text, err := src.Next()
		if err != nil {
			if errors.Is(err, errEOF) {
				break
			}
			return 0, 0, err
		}

		buf = append(buf, item{rowID: total, chunkIndex: chunkIndex, text: text})
		total++

		if len(buf) == chunkSize {
			if err := flush(); err != nil {
				return 0, 0, err
			}
			chunkIndex++
		}
	}
	if err := flush(); err != nil {
		return 0, 0, err
	}

	// chunkIndex counts completed chunks; a partial trailing chunk still needs
	// a row.
	chunkCount := chunkIndex
	if total > chunkIndex*chunkSize {
		chunkCount = chunkIndex + 1
	}

	if chunkCount > 0 {
		if _, err := tx.CopyFrom(ctx,
			pgx.Identifier{"batch_chunks"},
			[]string{"job_id", "chunk_index", "status"},
			pgx.CopyFromSlice(chunkCount, func(i int) ([]any, error) {
				return []any{jobID, i, ChunkPending}, nil
			}),
		); err != nil {
			return 0, 0, fmt.Errorf("copy chunks: %w", err)
		}
	}

	return total, chunkCount, nil
}

// errEOF lets RowSource signal exhaustion without importing io everywhere.
var errEOF = errors.New("end of rows")

// EOF is the sentinel a RowSource returns when it has no more rows.
func EOF() error { return errEOF }

func (s *Store) jobByIdempotencyKey(ctx context.Context, key string) (string, int, error) {
	var id string
	var total int
	err := s.pool.QueryRow(ctx,
		`SELECT id::text, total_rows FROM batch_jobs WHERE idempotency_key = $1`, key,
	).Scan(&id, &total)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", 0, ErrJobNotFound
	}
	if err != nil {
		return "", 0, fmt.Errorf("lookup idempotency key: %w", err)
	}
	return id, total, nil
}

// --- job status -------------------------------------------------------------

// JobStatus is what GET /jobs/{id} reports.
type JobStatus struct {
	JobID     string     `json:"job_id"`
	Status    string     `json:"status"`
	TotalRows int        `json:"total_rows"`
	Scored    int        `json:"scored_rows"`
	Pending   int        `json:"pending_rows"`
	Chunks    ChunkCount `json:"chunks"`
	CreatedAt time.Time  `json:"created_at"`
	UpdatedAt time.Time  `json:"updated_at"`
}

type ChunkCount struct {
	Total   int `json:"total"`
	Pending int `json:"pending"`
	Claimed int `json:"claimed"`
	Done    int `json:"done"`
	Failed  int `json:"failed"`
}

// GetJobStatus derives progress from chunk state rather than maintaining a
// counter.
//
// A counter would need incrementing on every chunk completion, and a worker
// that died between writing results and bumping the counter would leave the
// number permanently wrong. Counting chunks means the reported status is
// always consistent with what is actually in the table.
func (s *Store) GetJobStatus(ctx context.Context, jobID string) (*JobStatus, error) {
	var st JobStatus
	err := s.pool.QueryRow(ctx, `
		SELECT j.id::text, j.status, j.total_rows, j.created_at, j.updated_at,
		       COALESCE(c.total, 0), COALESCE(c.pending, 0), COALESCE(c.claimed, 0),
		       COALESCE(c.done, 0), COALESCE(c.failed, 0),
		       COALESCE(i.scored, 0)
		FROM batch_jobs j
		LEFT JOIN (
			SELECT job_id,
			       count(*)                                    AS total,
			       count(*) FILTER (WHERE status = 'pending')  AS pending,
			       count(*) FILTER (WHERE status = 'claimed')  AS claimed,
			       count(*) FILTER (WHERE status = 'done')     AS done,
			       count(*) FILTER (WHERE status = 'failed')   AS failed
			FROM batch_chunks WHERE job_id = $1 GROUP BY job_id
		) c ON c.job_id = j.id
		LEFT JOIN (
			SELECT job_id, count(*) FILTER (WHERE predicted_label IS NOT NULL) AS scored
			FROM batch_items WHERE job_id = $1 GROUP BY job_id
		) i ON i.job_id = j.id
		WHERE j.id = $1`, jobID,
	).Scan(&st.JobID, &st.Status, &st.TotalRows, &st.CreatedAt, &st.UpdatedAt,
		&st.Chunks.Total, &st.Chunks.Pending, &st.Chunks.Claimed,
		&st.Chunks.Done, &st.Chunks.Failed, &st.Scored)

	if errors.Is(err, pgx.ErrNoRows) {
		return nil, ErrJobNotFound
	}
	if err != nil {
		return nil, fmt.Errorf("job status: %w", err)
	}

	st.Pending = st.TotalRows - st.Scored

	// Derive the reported status from chunk state. The stored column is a
	// cache; chunk counts are the truth.
	switch {
	case st.Chunks.Failed > 0 && st.Chunks.Pending == 0 && st.Chunks.Claimed == 0:
		st.Status = StatusFailed
	case st.Chunks.Total > 0 && st.Chunks.Done == st.Chunks.Total:
		st.Status = StatusDone
	case st.Chunks.Claimed > 0 || st.Chunks.Done > 0:
		st.Status = StatusRunning
	default:
		st.Status = StatusQueued
	}

	return &st, nil
}

// SyncJobStatus writes the derived status back to batch_jobs so that queries
// which do not aggregate chunks still see something sane.
func (s *Store) SyncJobStatus(ctx context.Context, jobID string) error {
	_, err := s.pool.Exec(ctx, `
		UPDATE batch_jobs j SET status = d.status, updated_at = now()
		FROM (
			SELECT CASE
				WHEN count(*) FILTER (WHERE status = 'failed') > 0
				     AND count(*) FILTER (WHERE status IN ('pending','claimed')) = 0 THEN 'failed'
				WHEN count(*) > 0 AND count(*) FILTER (WHERE status = 'done') = count(*) THEN 'done'
				WHEN count(*) FILTER (WHERE status IN ('claimed','done')) > 0 THEN 'running'
				ELSE 'queued'
			END AS status
			FROM batch_chunks WHERE job_id = $1
		) d
		WHERE j.id = $1 AND j.status IS DISTINCT FROM d.status`, jobID)
	return err
}

// --- results ----------------------------------------------------------------

// Result is one scored row.
type Result struct {
	RowID      int     `json:"row_id"`
	Label      string  `json:"label"`
	Confidence float64 `json:"confidence"`
}

// StreamResults sends scored rows to fn in row_id order, starting after
// `after`. The caller writes each one out immediately, so a 120,000-row result
// set is never assembled in memory.
func (s *Store) StreamResults(ctx context.Context, jobID string, after, limit int, fn func(Result) error) error {
	rows, err := s.pool.Query(ctx, `
		SELECT row_id, predicted_label, confidence
		FROM batch_items
		WHERE job_id = $1 AND row_id > $2 AND predicted_label IS NOT NULL
		ORDER BY row_id
		LIMIT $3`, jobID, after, limit)
	if err != nil {
		return fmt.Errorf("query results: %w", err)
	}
	defer rows.Close()

	for rows.Next() {
		var r Result
		var conf float32
		if err := rows.Scan(&r.RowID, &r.Label, &conf); err != nil {
			return fmt.Errorf("scan result: %w", err)
		}
		r.Confidence = float64(conf)
		if err := fn(r); err != nil {
			return err
		}
	}
	return rows.Err()
}

// --- backpressure -----------------------------------------------------------

// QueueDepth is the number of rows accepted but not yet scored, across all
// jobs. This is the admission signal behind the 429: it measures how much work
// the cluster already owes, which is the thing that actually degrades under
// the brief's "50 concurrent 200k-row submissions" scenario.
func (s *Store) QueueDepth(ctx context.Context) (int, error) {
	var depth int
	err := s.pool.QueryRow(ctx, `
		SELECT COALESCE(sum(c.rows), 0)::bigint FROM (
			SELECT count(*) AS rows
			FROM batch_items bi
			JOIN batch_chunks bc ON bc.job_id = bi.job_id AND bc.chunk_index = bi.chunk_index
			WHERE bc.status IN ('pending','claimed')
			GROUP BY bi.job_id
		) c`).Scan(&depth)
	if err != nil {
		return 0, fmt.Errorf("queue depth: %w", err)
	}
	return depth, nil
}
