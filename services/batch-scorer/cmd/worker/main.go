// Command batch-worker drains the chunk queue.
//
// Runs with count > 1, spread across the compute nodes. Workers coordinate
// only through PostgreSQL — there is no leader, no membership, and no direct
// communication between them. FOR UPDATE SKIP LOCKED is the entire protocol.
package main

import (
	"context"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/batch-scorer/internal/store"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/batch-scorer/internal/worker"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/model"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/servicex"
)

func main() {
	logger := slog.New(slog.NewJSONHandler(os.Stdout, &slog.HandlerOptions{Level: slog.LevelInfo}))

	if err := run(logger); err != nil {
		logger.Error("fatal", "error", err)
		os.Exit(1)
	}
}

func run(logger *slog.Logger) error {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	databaseURL, err := servicex.MustEnv("DATABASE_URL")
	if err != nil {
		return err
	}

	modelPath := servicex.Env("MODEL_PATH", "/app/models/agnews.json")

	leaseDuration, err := servicex.EnvDuration("BATCH_LEASE", 60*time.Second)
	if err != nil {
		return err
	}
	pollInterval, err := servicex.EnvDuration("BATCH_POLL_INTERVAL", 500*time.Millisecond)
	if err != nil {
		return err
	}
	maxAttempts, err := servicex.EnvInt("BATCH_MAX_ATTEMPTS", 5)
	if err != nil {
		return err
	}
	concurrency, err := servicex.EnvInt("BATCH_CONCURRENCY", 0)
	if err != nil {
		return err
	}

	addr := servicex.Env("LISTEN_ADDR", ":8080")

	// Load the model before anything else. A worker that cannot score is
	// useless, and finding that out at startup is far better than discovering
	// it on the first claimed chunk — which would burn an attempt and leave
	// the chunk looking poisoned.
	classifier, err := model.LoadFile(modelPath)
	if err != nil {
		return err
	}
	logger.Info("model loaded",
		"path", modelPath,
		"version", classifier.Version()[:12],
		"classes", classifier.Classes(),
		"vocabulary", classifier.VocabularySize())

	poolCfg, err := pgxpool.ParseConfig(databaseURL)
	if err != nil {
		return err
	}
	// Small on purpose. A worker holds at most one chunk at a time, so it
	// needs one connection for the claim transaction and one for the commit.
	// Three allocations times a large pool would exhaust Postgres's
	// max_connections for no benefit.
	poolCfg.MaxConns = 4
	poolCfg.MinConns = 1
	poolCfg.MaxConnLifetime = 30 * time.Minute

	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		return err
	}
	defer pool.Close()

	st := store.New(pool)

	workerID := servicex.AllocID("worker")
	registry := servicex.NewRegistry("batch-worker", classifier.Version())

	health := servicex.NewHealth(registry,
		servicex.Check{Name: "postgres", Func: st.Ping},
		servicex.Check{
			Name: "model",
			Func: func(context.Context) error {
				// Not a nil check. Scoring a known string proves the forward
				// pass actually runs — a /readyz that only checked a pointer
				// would be exactly the unconditional-200 the brief warns about.
				if p := classifier.Predict("readiness probe"); p.Label == "" {
					return errors.New("classifier returned an empty label")
				}
				return nil
			},
		},
	)

	w := worker.New(st, classifier, worker.Config{
		WorkerID:      workerID,
		LeaseDuration: leaseDuration,
		MaxAttempts:   maxAttempts,
		PollInterval:  pollInterval,
		Concurrency:   concurrency,
	}, registry, logger)

	// Health and metrics on their own listener. The worker serves no traffic,
	// but it still has to be observable — the brief requires metrics from both
	// services and a health check that means something.
	mux := http.NewServeMux()
	health.Handler(mux)

	pingCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := waitForDatabase(pingCtx, st, logger); err != nil {
		return err
	}
	health.SetReady(true)

	errCh := make(chan error, 2)

	go func() { errCh <- servicex.Serve(ctx, addr, mux, 10*time.Second) }()
	go func() { errCh <- w.Run(ctx) }()

	// Wait for both to finish. The worker only returns between chunks, so this
	// is what lets an in-flight chunk commit before the process exits.
	var firstErr error
	for i := 0; i < 2; i++ {
		if err := <-errCh; err != nil && firstErr == nil {
			firstErr = err
		}
	}

	logger.Info("batch-worker stopped cleanly", "worker_id", workerID)
	return firstErr
}

func waitForDatabase(ctx context.Context, st *store.Store, logger *slog.Logger) error {
	for attempt := 1; ; attempt++ {
		if err := st.Ping(ctx); err == nil {
			return nil
		} else if attempt%5 == 0 {
			logger.Warn("waiting for database", "attempt", attempt, "error", err)
		}

		select {
		case <-ctx.Done():
			return errors.New("database did not become reachable before startup deadline")
		case <-time.After(time.Second):
		}
	}
}
