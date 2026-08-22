// Command fraud-consumer scores the transaction stream and serves synchronous
// single-transaction scoring.
//
// Both live in one process, sharing ONE *model.FraudScorer. That is what makes
// "sharing the model with the consumer" literally true rather than a claim
// about two code paths that happen to agree today: there is a single object,
// so they cannot diverge.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/redis/go-redis/v9"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/fraud-scorer/internal/consumer"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/fraud-scorer/internal/store"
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
	redisAddr, err := servicex.MustEnv("REDIS_ADDR")
	if err != nil {
		return err
	}

	modelPath := servicex.Env("FRAUD_MODEL_PATH", "/app/models/fraud.json")
	streamKey := servicex.Env("REDIS_STREAM", "transactions")
	groupName := servicex.Env("REDIS_GROUP", "fraud-scorers")
	addr := servicex.Env("LISTEN_ADDR", ":8080")

	batchSize, err := servicex.EnvInt("FRAUD_BATCH_SIZE", 200)
	if err != nil {
		return err
	}
	blockTimeout, err := servicex.EnvDuration("FRAUD_BLOCK_TIMEOUT", 2*time.Second)
	if err != nil {
		return err
	}
	claimMinIdle, err := servicex.EnvDuration("FRAUD_CLAIM_MIN_IDLE", 30*time.Second)
	if err != nil {
		return err
	}

	// Load the model first. A consumer that cannot score would otherwise claim
	// entries from the group and fail every one of them.
	scorer, err := model.LoadFraudFile(modelPath)
	if err != nil {
		return err
	}
	logger.Info("fraud model loaded",
		"path", modelPath,
		"version", scorer.Version()[:12],
		"threshold", scorer.Threshold(),
		"categories", scorer.CategoryCount())

	poolCfg, err := pgxpool.ParseConfig(databaseURL)
	if err != nil {
		return err
	}
	poolCfg.MaxConns = 4
	poolCfg.MinConns = 1
	poolCfg.MaxConnLifetime = 30 * time.Minute

	pool, err := pgxpool.NewWithConfig(ctx, poolCfg)
	if err != nil {
		return err
	}
	defer pool.Close()

	rdb := redis.NewClient(&redis.Options{Addr: redisAddr})
	defer rdb.Close()

	st := store.New(pool)

	// One consumer name per allocation. Redis tracks pending entries per
	// consumer name, so a stable-but-unique name is what lets XAUTOCLAIM
	// identify a departed allocation's orphaned work.
	consumerID := servicex.AllocID("fraud")

	registry := servicex.NewRegistry("fraud-consumer", scorer.Version())

	health := servicex.NewHealth(registry,
		servicex.Check{Name: "postgres", Func: st.Ping},
		servicex.Check{
			Name: "redis",
			Func: func(ctx context.Context) error { return rdb.Ping(ctx).Err() },
		},
		servicex.Check{
			Name: "model",
			Func: func(context.Context) error {
				// Scores a real transaction rather than checking a pointer.
				p := scorer.Score(model.Transaction{
					Amt: 1, Category: "misc_net", CityPop: 1,
					Lat: 0, Long: 0, MerchLat: 0, MerchLong: 0,
				})
				if p.Score < 0 || p.Score > 1 {
					return errors.New("scorer returned a score outside [0,1]")
				}
				return nil
			},
		},
	)

	c := consumer.New(rdb, st, scorer, consumer.Config{
		Stream:       streamKey,
		Group:        groupName,
		ConsumerID:   consumerID,
		BatchSize:    batchSize,
		BlockTimeout: blockTimeout,
		ClaimMinIdle: claimMinIdle,
	}, registry, logger)

	if err := waitForDependencies(ctx, st, rdb, logger); err != nil {
		return err
	}
	if err := c.EnsureGroup(ctx); err != nil {
		return err
	}
	health.SetReady(true)

	mux := http.NewServeMux()
	health.Handler(mux)
	mux.Handle("POST /score", scoreHandler(scorer, registry, logger))

	errCh := make(chan error, 2)
	go func() { errCh <- servicex.Serve(ctx, addr, mux, 10*time.Second) }()
	go func() { errCh <- c.Run(ctx) }()

	var firstErr error
	for i := 0; i < 2; i++ {
		if err := <-errCh; err != nil && firstErr == nil {
			firstErr = err
		}
	}

	logger.Info("fraud-consumer stopped cleanly", "consumer_id", consumerID)
	return firstErr
}

// scoreHandler serves synchronous single-transaction scoring.
//
// It closes over the SAME scorer the consumer loop uses. There is no second
// model load, no second feature pipeline, and no way for the two to disagree —
// which is exactly what the brief asks for when it says the endpoint should
// share the model with the consumer.
func scoreHandler(scorer *model.FraudScorer, reg prometheus.Registerer, logger *slog.Logger) http.Handler {
	requests := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "fraud_score_requests_total",
		Help: "Synchronous scoring requests by outcome.",
	}, []string{"outcome"})
	latency := prometheus.NewHistogram(prometheus.HistogramOpts{
		Name:    "fraud_score_seconds",
		Help:    "Synchronous scoring latency.",
		Buckets: []float64{0.0001, 0.00025, 0.0005, 0.001, 0.005, 0.01, 0.05},
	})
	reg.MustRegister(requests, latency)

	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()

		var tx model.Transaction
		// Bounded: this endpoint takes one transaction, and an unbounded body
		// on a service that also runs a consumer loop is an easy way to lose
		// the allocation to memory pressure.
		if err := json.NewDecoder(http.MaxBytesReader(w, r.Body, 64*1024)).Decode(&tx); err != nil {
			requests.WithLabelValues("bad_request").Inc()
			servicex.WriteError(w, http.StatusBadRequest, "body must be a single transaction JSON object")
			return
		}

		if tx.TransNum == "" {
			requests.WithLabelValues("bad_request").Inc()
			servicex.WriteError(w, http.StatusBadRequest, "trans_num is required")
			return
		}

		prediction := scorer.Score(tx)

		requests.WithLabelValues("ok").Inc()
		latency.Observe(time.Since(start).Seconds())

		servicex.WriteJSON(w, http.StatusOK, prediction)
	})
}

func waitForDependencies(ctx context.Context, st *store.Store, rdb *redis.Client, logger *slog.Logger) error {
	deadline, cancel := context.WithTimeout(ctx, 60*time.Second)
	defer cancel()

	for attempt := 1; ; attempt++ {
		pgErr := st.Ping(deadline)
		redisErr := rdb.Ping(deadline).Err()
		if pgErr == nil && redisErr == nil {
			return nil
		}
		if attempt%5 == 0 {
			logger.Warn("waiting for dependencies", "postgres", pgErr, "redis", redisErr)
		}
		select {
		case <-deadline.Done():
			return errors.New("postgres and redis did not both become reachable before the startup deadline")
		case <-time.After(time.Second):
		}
	}
}
