// Command batch-api is the HTTP front end of the batch scorer.
//
// It accepts submissions and reports on them. It does not score anything —
// scoring belongs to the worker pool, and keeping that boundary sharp is what
// makes "POST /jobs must not block" true rather than aspirational.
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

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/batch-scorer/internal/api"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/batch-scorer/internal/store"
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
	// SIGTERM is what Nomad sends first. Trapping it is what turns a
	// deployment into a drain rather than a kill.
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	databaseURL, err := servicex.MustEnv("DATABASE_URL")
	if err != nil {
		return err
	}

	maxRows, err := servicex.EnvInt("BATCH_MAX_ROWS", 200_000)
	if err != nil {
		return err
	}
	maxQueueDepth, err := servicex.EnvInt("BATCH_MAX_QUEUE_ROWS", 500_000)
	if err != nil {
		return err
	}
	chunkSize, err := servicex.EnvInt("BATCH_CHUNK_SIZE", 2_000)
	if err != nil {
		return err
	}

	addr := servicex.Env("LISTEN_ADDR", ":8080")

	poolCfg, err := pgxpool.ParseConfig(databaseURL)
	if err != nil {
		return err
	}
	// The API is IO-bound and short-lived per request. A modest pool is
	// plenty, and keeping it small leaves connection headroom for the workers,
	// which are the ones that actually need it.
	poolCfg.MaxConns = 8
	poolCfg.MinConns = 2
	poolCfg.MaxConnLifetime = 30 * time.Minute
	poolCfg.MaxConnIdleTime = 5 * time.Minute

	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		return err
	}
	defer pool.Close()

	st := store.New(pool)

	// The API serves no model, so model_info carries an explicit "none" rather
	// than a misleading empty label.
	registry := servicex.NewRegistry("batch-api", "none")

	health := servicex.NewHealth(registry, servicex.Check{
		Name: "postgres",
		Func: st.Ping,
	})

	server := api.NewServer(st, api.Config{
		MaxRows:       maxRows,
		MaxQueueDepth: maxQueueDepth,
		ChunkSize:     chunkSize,
	}, registry, logger)

	mux := http.NewServeMux()
	health.Handler(mux)
	server.Routes(mux)

	// Readiness is asserted only after the database answers. Starting ready
	// and discovering otherwise would send traffic to a service that cannot
	// serve it.
	pingCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	if err := waitForDatabase(pingCtx, st, logger); err != nil {
		return err
	}
	health.SetReady(true)

	logger.Info("batch-api listening",
		"addr", addr,
		"max_rows", maxRows,
		"max_queue_rows", maxQueueDepth,
		"chunk_size", chunkSize)

	// The grace period must exceed the time to finish an in-flight
	// 120,000-row ingest, or a deploy would sever a submission mid-stream.
	if err := servicex.Serve(ctx, addr, mux, 30*time.Second); err != nil {
		return err
	}

	logger.Info("batch-api stopped cleanly")
	return nil
}

func waitForDatabase(ctx context.Context, st *store.Store, logger *slog.Logger) error {
	for attempt := 1; ; attempt++ {
		if err := st.Ping(ctx); err == nil {
			return nil
		} else if ctx.Err() != nil {
			return errors.New("database did not become reachable before startup deadline")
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
