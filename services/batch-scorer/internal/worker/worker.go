// Package worker drains the chunk queue.
//
// A long-lived pool, not a dispatched job per chunk. ADR-005 records why: with
// job state, chunk leases and results all in one database, worker death has a
// one-sentence answer (the lease expires, a survivor reclaims) instead of
// needing a distributed protocol.
package worker

import (
	"context"
	"errors"
	"log/slog"
	"runtime"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/batch-scorer/internal/store"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/model"
)

type Config struct {
	// WorkerID identifies this allocation in claimed_by. Derived from
	// NOMAD_ALLOC_ID so a stuck chunk points at a specific allocation.
	WorkerID string

	// LeaseDuration is how long a claim is honoured. It is the upper bound on
	// how long a dead worker's chunk stays stuck, so it trades recovery
	// latency against the risk of declaring a slow-but-alive worker dead.
	LeaseDuration time.Duration

	// MaxAttempts stops a poison chunk from being retried forever.
	MaxAttempts int

	// PollInterval is the idle backoff. Only used when there is no work; a
	// worker that finds a chunk immediately looks for the next one.
	PollInterval time.Duration

	// Concurrency is how many rows are scored in parallel within one chunk.
	Concurrency int
}

type Worker struct {
	store      *store.Store
	classifier *model.Classifier
	cfg        Config
	logger     *slog.Logger

	chunksProcessed *prometheus.CounterVec
	rowsScored      prometheus.Counter
	chunkSeconds    prometheus.Histogram
	reclaimed       prometheus.Gauge
	inFlight        prometheus.Gauge
}

func New(st *store.Store, classifier *model.Classifier, cfg Config, reg prometheus.Registerer, logger *slog.Logger) *Worker {
	if cfg.Concurrency <= 0 {
		cfg.Concurrency = runtime.GOMAXPROCS(0)
	}

	w := &Worker{
		store:      st,
		classifier: classifier,
		cfg:        cfg,
		logger:     logger,

		chunksProcessed: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "batch_chunks_processed_total",
			Help: "Chunks processed by outcome.",
		}, []string{"outcome"}),

		rowsScored: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "batch_rows_scored_total",
			Help: "Rows scored. rate() of this is batch throughput.",
		}),

		chunkSeconds: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name:    "batch_chunk_seconds",
			Help:    "Wall time to claim, score and commit one chunk.",
			Buckets: []float64{0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10, 30},
		}),

		reclaimed: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "batch_expired_leases",
			Help: "Chunks whose lease has expired — work owned by a worker that stopped making progress.",
		}),

		inFlight: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "batch_chunks_in_flight",
			Help: "Chunks currently held by this worker.",
		}),
	}

	reg.MustRegister(w.chunksProcessed, w.rowsScored, w.chunkSeconds, w.reclaimed, w.inFlight)
	return w
}

// Run drains chunks until ctx is cancelled.
//
// Shutdown is graceful by construction: the context is only checked between
// chunks, so a SIGTERM lets the chunk in flight finish and commit rather than
// abandoning it. Nomad's kill_timeout must exceed the worst-case chunk time,
// or the process is killed mid-chunk and the work is redone after the lease
// expires — correct, but slower than it needs to be.
func (w *Worker) Run(ctx context.Context) error {
	w.logger.Info("worker starting",
		"worker_id", w.cfg.WorkerID,
		"lease", w.cfg.LeaseDuration.String(),
		"concurrency", w.cfg.Concurrency,
		"model_version", w.classifier.Version()[:12])

	for {
		if ctx.Err() != nil {
			w.logger.Info("worker stopped", "worker_id", w.cfg.WorkerID)
			return nil
		}

		worked, err := w.processOne(ctx)
		if err != nil {
			// A database blip should back off, not spin. Returning would take
			// the allocation down for something transient.
			w.logger.Error("chunk processing failed", "error", err)
			if !sleepCtx(ctx, w.cfg.PollInterval) {
				return nil
			}
			continue
		}

		if !worked {
			// Idle. Refresh the expired-lease gauge here rather than on a
			// separate timer: it costs one query on a worker that has nothing
			// else to do.
			if n, err := w.store.ExpiredLeases(ctx); err == nil {
				w.reclaimed.Set(float64(n))
			}
			if !sleepCtx(ctx, w.cfg.PollInterval) {
				return nil
			}
		}
	}
}

// processOne claims, scores and commits a single chunk. Returns false when
// there was nothing to do.
func (w *Worker) processOne(ctx context.Context) (bool, error) {
	start := time.Now()

	chunk, err := w.store.ClaimChunk(ctx, w.cfg.WorkerID, w.cfg.LeaseDuration, w.cfg.MaxAttempts)
	if errors.Is(err, store.ErrNoWork) {
		return false, nil
	}
	if err != nil {
		return false, err
	}

	w.inFlight.Set(1)
	defer w.inFlight.Set(0)

	// Deliberately NOT ctx: once a chunk is claimed, finishing it is cheaper
	// than letting the lease expire and having another worker redo it. The
	// bound is the lease, so a shutdown cannot hang here indefinitely.
	scoreCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), w.cfg.LeaseDuration)
	defer cancel()

	results := w.scoreRows(chunk.Rows)

	if err := w.store.CompleteChunk(scoreCtx, chunk.JobID, chunk.ChunkIndex, results); err != nil {
		w.chunksProcessed.WithLabelValues("failed").Inc()
		if ferr := w.store.FailChunk(scoreCtx, chunk.JobID, chunk.ChunkIndex, err, w.cfg.MaxAttempts); ferr != nil {
			w.logger.Error("could not record chunk failure", "error", ferr)
		}
		return true, err
	}

	// Best-effort: the derived status in GetJobStatus is the source of truth,
	// so a failure here is cosmetic.
	if err := w.store.SyncJobStatus(scoreCtx, chunk.JobID); err != nil {
		w.logger.Warn("job status sync failed", "error", err, "job_id", chunk.JobID)
	}

	elapsed := time.Since(start)
	w.chunkSeconds.Observe(elapsed.Seconds())
	w.rowsScored.Add(float64(len(results)))
	w.chunksProcessed.WithLabelValues("done").Inc()

	if chunk.Attempts > 1 {
		// A retry means a previous holder died or timed out. Worth a log line:
		// this is the failure-recovery path actually running.
		w.logger.Info("chunk reclaimed after a previous attempt",
			"job_id", chunk.JobID, "chunk", chunk.ChunkIndex, "attempt", chunk.Attempts)
	}

	w.logger.Debug("chunk complete",
		"job_id", chunk.JobID, "chunk", chunk.ChunkIndex,
		"rows", len(results), "ms", elapsed.Milliseconds())

	return true, nil
}

// scoreRows fans the chunk across goroutines.
//
// This is the concurrency model the resource stanza has to reflect: N
// goroutines scoring simultaneously, each holding one document's sparse vector.
// Peak memory is bounded by chunk size, not by job size, which is what makes a
// 200,000-row submission survivable on a 256 MB allocation.
//
// The classifier is immutable after load and shared across all goroutines. No
// copy per worker, no lock.
func (w *Worker) scoreRows(rows []store.InputRow) []store.ScoredRow {
	results := make([]store.ScoredRow, len(rows))

	concurrency := w.cfg.Concurrency
	if concurrency > len(rows) {
		concurrency = len(rows)
	}
	if concurrency <= 1 {
		for i, row := range rows {
			p := w.classifier.Predict(row.Text)
			results[i] = store.ScoredRow{RowID: row.RowID, Label: p.Label, Confidence: p.Confidence}
		}
		return results
	}

	var wg sync.WaitGroup
	work := make(chan int)

	for g := 0; g < concurrency; g++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for i := range work {
				p := w.classifier.Predict(rows[i].Text)
				// Each goroutine writes a distinct index, so no mutex is
				// needed and the output order matches the input.
				results[i] = store.ScoredRow{
					RowID:      rows[i].RowID,
					Label:      p.Label,
					Confidence: p.Confidence,
				}
			}
		}()
	}

	for i := range rows {
		work <- i
	}
	close(work)
	wg.Wait()

	return results
}

// sleepCtx waits for d, or returns false if ctx is cancelled first.
func sleepCtx(ctx context.Context, d time.Duration) bool {
	t := time.NewTimer(d)
	defer t.Stop()
	select {
	case <-ctx.Done():
		return false
	case <-t.C:
		return true
	}
}
