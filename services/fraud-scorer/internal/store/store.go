// Package store is the fraud consumer's database access.
//
// The delivery guarantee lives here, not in the consumer loop. ADR-007 states
// it as at-least-once plus database deduplication, and the mechanism is a
// primary key on trans_num with ON CONFLICT DO NOTHING. The consumer's job is
// only to ack after this commits, never before.
package store

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/model"
)

type Store struct{ pool *pgxpool.Pool }

func New(pool *pgxpool.Pool) *Store { return &Store{pool: pool} }

func (s *Store) Ping(ctx context.Context) error { return s.pool.Ping(ctx) }

// Scored pairs an event with its prediction, ready to persist.
type Scored struct {
	Event      model.Transaction
	Prediction model.FraudPrediction
	ConsumerID string
}

// WriteResult reports what a batch write actually did.
type WriteResult struct {
	// Inserted is the number of transactions recorded for the first time.
	Inserted int
	// Suppressed is the number that collided with an existing trans_num —
	// i.e. redeliveries that the unique key absorbed. This is the observable
	// signal that at-least-once is doing what it claims; a permanently zero
	// value under a deploy or a scale-down would mean redelivery is not
	// happening and the guarantee is untested.
	Suppressed int
	// Alerted is the number written to fraud_alerts.
	Alerted int
}

// Persist writes a batch of scored transactions.
//
// One transaction for the whole batch, so a crash leaves either all of it or
// none of it durable. The caller acks only after this returns, which is the
// ordering that makes at-least-once safe:
//
//	commit -> crash -> redelivered -> ON CONFLICT absorbs it       (correct)
//	ack -> crash before commit -> event lost forever               (data loss)
//
// Reversing those two lines is the single most consequential mistake available
// in this whole service, and nothing about it would fail loudly.
func (s *Store) Persist(ctx context.Context, batch []Scored) (WriteResult, error) {
	var res WriteResult
	if len(batch) == 0 {
		return res, nil
	}

	tx, err := s.pool.Begin(ctx)
	if err != nil {
		return res, fmt.Errorf("begin: %w", err)
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Build column-wise arrays for a single multi-row insert. A statement per
	// event would make Postgres the throughput ceiling long before scoring did.
	n := len(batch)
	transNums := make([]string, n)
	scores := make([]float32, n)
	flagged := make([]bool, n)
	eventTimes := make([]time.Time, n)
	consumers := make([]string, n)

	for i, b := range batch {
		transNums[i] = b.Event.TransNum
		scores[i] = float32(b.Prediction.Score)
		flagged[i] = b.Prediction.Flagged
		eventTimes[i] = time.Unix(b.Event.UnixTime, 0).UTC()
		consumers[i] = b.ConsumerID
	}

	// The dedup ledger. ON CONFLICT DO NOTHING means a redelivered event is
	// absorbed silently; the RETURNING count tells us how many were genuinely
	// new, and the difference is the suppression count.
	rows, err := tx.Query(ctx, `
		INSERT INTO processed_transactions
			(trans_num, score, is_flagged, event_time, consumer_id)
		SELECT * FROM unnest($1::text[], $2::real[], $3::bool[], $4::timestamptz[], $5::text[])
		ON CONFLICT (trans_num) DO NOTHING
		RETURNING trans_num`,
		transNums, scores, flagged, eventTimes, consumers)
	if err != nil {
		return res, fmt.Errorf("insert processed: %w", err)
	}

	inserted := make(map[string]struct{}, n)
	for rows.Next() {
		var tn string
		if err := rows.Scan(&tn); err != nil {
			rows.Close()
			return res, fmt.Errorf("scan inserted: %w", err)
		}
		inserted[tn] = struct{}{}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return res, fmt.Errorf("read inserted: %w", err)
	}

	res.Inserted = len(inserted)
	res.Suppressed = n - res.Inserted

	// Alerts, only for genuinely new flagged transactions. Writing alerts for
	// a redelivery would double-count them on the dashboard even though the
	// ledger stayed correct.
	var (
		aNums   []string
		aScores []float32
		aAmts   []float64
		aCats   []string
		aMerch  []string
		aCC     []string
	)
	for _, b := range batch {
		if !b.Prediction.Flagged {
			continue
		}
		if _, isNew := inserted[b.Event.TransNum]; !isNew {
			continue
		}
		aNums = append(aNums, b.Event.TransNum)
		aScores = append(aScores, float32(b.Prediction.Score))
		aAmts = append(aAmts, b.Event.Amt)
		aCats = append(aCats, b.Event.Category)
		aMerch = append(aMerch, b.Event.Merchant)
		aCC = append(aCC, b.Event.CCNum)
	}

	if len(aNums) > 0 {
		if _, err := tx.Exec(ctx, `
			INSERT INTO fraud_alerts (trans_num, score, amt, category, merchant, cc_num)
			SELECT * FROM unnest($1::text[], $2::real[], $3::numeric[], $4::text[], $5::text[], $6::text[])
			ON CONFLICT (trans_num) DO NOTHING`,
			aNums, aScores, aAmts, aCats, aMerch, aCC); err != nil {
			return res, fmt.Errorf("insert alerts: %w", err)
		}
		res.Alerted = len(aNums)
	}

	if err := tx.Commit(ctx); err != nil {
		return res, fmt.Errorf("commit: %w", err)
	}
	return res, nil
}

// Counts is the state used to verify the delivery guarantee after a run.
type Counts struct {
	Processed int64
	Distinct  int64
	Alerts    int64
}

// VerifyCounts runs the invariant query from ADR-007.
//
// Processed and Distinct must be equal. They are equal by construction, which
// is the point — the database enforces the guarantee rather than the
// application remembering to. Running it anyway is what turns "we believe it
// holds" into "we checked".
func (s *Store) VerifyCounts(ctx context.Context) (Counts, error) {
	var c Counts
	err := s.pool.QueryRow(ctx, `
		SELECT
			(SELECT count(*) FROM processed_transactions),
			(SELECT count(DISTINCT trans_num) FROM processed_transactions),
			(SELECT count(*) FROM fraud_alerts)`).Scan(&c.Processed, &c.Distinct, &c.Alerts)
	if err != nil && !errors.Is(err, pgx.ErrNoRows) {
		return c, fmt.Errorf("verify counts: %w", err)
	}
	return c, nil
}
