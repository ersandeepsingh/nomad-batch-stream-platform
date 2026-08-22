// Package consumer reads the transaction stream, scores it, and persists the
// results.
//
// Three things here are load-bearing and worth reading closely:
//
//  1. ACK ORDERING. Every event is acked only after its database commit. That
//     single ordering is what makes at-least-once safe (ADR-007).
//
//  2. GRACEFUL DRAIN. On SIGTERM the consumer stops reading new entries,
//     finishes and acks what it already holds, then exits. Nomad's default
//     update strategy assumes a service you can drain connections from; a
//     stream consumer holds claimed-but-unacked entries instead, so the drain
//     has to be built rather than configured (ADR-009).
//
//  3. ORPHAN RECOVERY. A consumer that dies leaves entries in the group's
//     pending list forever. XAUTOCLAIM reassigns them once they are idle past
//     a threshold, which is what makes a hard kill survivable rather than
//     merely unlikely.
package consumer

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/redis/go-redis/v9"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/fraud-scorer/internal/store"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/model"
)

type Config struct {
	Stream     string
	Group      string
	ConsumerID string

	// BatchSize is how many entries are read and committed together. Larger
	// batches amortise the database round trip; they also widen the window of
	// work that must be redone after a crash.
	BatchSize int

	// BlockTimeout bounds how long XREADGROUP waits for new entries. It also
	// bounds how quickly a shutdown is noticed, since the loop only checks for
	// cancellation between reads.
	BlockTimeout time.Duration

	// ClaimMinIdle is how long an entry must sit unacked in another consumer's
	// name before this one may steal it. Too short and a slow-but-alive
	// consumer has its work taken; too long and a dead consumer's entries stay
	// stuck.
	ClaimMinIdle time.Duration
}

type persister interface {
	Persist(ctx context.Context, batch []store.Scored) (store.WriteResult, error)
}

type Consumer struct {
	rdb    *redis.Client
	store  persister
	scorer *model.FraudScorer
	cfg    Config
	logger *slog.Logger

	// ack is extracted so the "never ack before commit" rule can be tested
	// without a Redis. Production wires this to XAck.
	ack func(ctx context.Context, ids ...string) error

	processed  prometheus.Counter
	suppressed prometheus.Counter
	alerts     prometheus.Counter
	reclaimed  prometheus.Counter
	batchSecs  prometheus.Histogram
	lagEntries prometheus.Gauge
	lagSeconds prometheus.Gauge
	draining   prometheus.Gauge
}

func New(rdb *redis.Client, st persister, scorer *model.FraudScorer, cfg Config, reg prometheus.Registerer, logger *slog.Logger) *Consumer {
	c := &Consumer{
		rdb: rdb, store: st, scorer: scorer, cfg: cfg, logger: logger,

		processed: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "fraud_transactions_processed_total",
			Help: "Transactions durably processed by this consumer.",
		}),
		suppressed: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "fraud_duplicates_suppressed_total",
			Help: "Redeliveries absorbed by the trans_num primary key. Non-zero proves at-least-once redelivery is real and being handled.",
		}),
		alerts: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "fraud_alerts_written_total",
			Help: "Transactions scored above the threshold and written to fraud_alerts.",
		}),
		reclaimed: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "fraud_entries_reclaimed_total",
			Help: "Pending entries claimed from a departed consumer via XAUTOCLAIM.",
		}),
		batchSecs: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name:    "fraud_batch_seconds",
			Help:    "Time to score and commit one batch.",
			Buckets: []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5},
		}),
		lagEntries: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "fraud_consumer_lag_entries",
			Help: "Entries added to the stream but not yet delivered to this group.",
		}),
		lagSeconds: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "fraud_consumer_lag_seconds",
			Help: "Event-time lag: wall clock now minus the event time of the last processed transaction.",
		}),
		draining: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "fraud_consumer_draining",
			Help: "1 while the consumer is finishing in-flight work during shutdown.",
		}),
	}

	reg.MustRegister(c.processed, c.suppressed, c.alerts, c.reclaimed,
		c.batchSecs, c.lagEntries, c.lagSeconds, c.draining)

	c.ack = func(ctx context.Context, ids ...string) error {
		return c.rdb.XAck(ctx, c.cfg.Stream, c.cfg.Group, ids...).Err()
	}
	return c
}

// EnsureGroup creates the stream and consumer group if absent.
//
// MKSTREAM matters: the consumer usually starts before the producer, so the
// stream key does not exist yet. Without it the group creation fails and the
// consumer crash-loops until someone happens to publish.
func (c *Consumer) EnsureGroup(ctx context.Context) error {
	err := c.rdb.XGroupCreateMkStream(ctx, c.cfg.Stream, c.cfg.Group, "0").Err()
	if err != nil && !isBusyGroup(err) {
		return fmt.Errorf("create consumer group: %w", err)
	}
	return nil
}

func isBusyGroup(err error) bool {
	return err != nil && len(err.Error()) >= 9 && err.Error()[:9] == "BUSYGROUP"
}

func isNoGroup(err error) bool {
	return err != nil && len(err.Error()) >= 7 && err.Error()[:7] == "NOGROUP"
}

// Run consumes until ctx is cancelled, then drains.
func (c *Consumer) Run(ctx context.Context) error {
	c.logger.Info("consumer starting",
		"consumer_id", c.cfg.ConsumerID,
		"group", c.cfg.Group,
		"stream", c.cfg.Stream,
		"model_version", c.scorer.Version()[:12],
		"threshold", c.scorer.Threshold())

	lagTicker := time.NewTicker(2 * time.Second)
	defer lagTicker.Stop()

	claimTicker := time.NewTicker(10 * time.Second)
	defer claimTicker.Stop()

	for {
		select {
		case <-ctx.Done():
			return c.drain()
		case <-lagTicker.C:
			c.refreshLag(ctx)
			continue
		case <-claimTicker.C:
			c.reclaimOrphans(ctx)
			continue
		default:
		}

		entries, err := c.readNew(ctx)
		if err != nil {
			if ctx.Err() != nil {
				return c.drain()
			}
			// A reset that DELs the stream also deletes the group. Recreate
			// it rather than crash-looping on NOGROUP until someone restarts
			// the allocation.
			if isNoGroup(err) {
				c.logger.Warn("consumer group missing; recreating")
				if gerr := c.EnsureGroup(ctx); gerr != nil {
					c.logger.Error("recreate group failed", "error", gerr)
				}
			} else {
				c.logger.Error("read failed", "error", err)
			}
			select {
			case <-ctx.Done():
				return c.drain()
			case <-time.After(time.Second):
			}
			continue
		}

		if len(entries) == 0 {
			continue
		}

		if err := c.processBatch(ctx, entries); err != nil {
			if ctx.Err() != nil {
				return c.drain()
			}
			c.logger.Error("batch failed", "error", err, "entries", len(entries))
			// Deliberately not acked. The entries stay in the pending list and
			// are redelivered — which is the whole point of at-least-once.
			time.Sleep(time.Second)
		}
	}
}

// drain finishes in-flight work after a shutdown signal.
//
// "In flight" here means entries already delivered to this consumer but not yet
// acked. Reading them with ID "0" returns exactly this consumer's pending
// entries — not new ones — so the drain terminates instead of consuming the
// whole stream on the way out.
func (c *Consumer) drain() error {
	c.draining.Set(1)
	defer c.draining.Set(0)

	// A fresh context: the one that triggered shutdown is already cancelled,
	// and the drain still needs to talk to Redis and Postgres. Bounded so a
	// hung dependency cannot hold the deployment open indefinitely.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	c.logger.Info("draining in-flight entries", "consumer_id", c.cfg.ConsumerID)

	total := 0
	for {
		res, err := c.rdb.XReadGroup(ctx, &redis.XReadGroupArgs{
			Group:    c.cfg.Group,
			Consumer: c.cfg.ConsumerID,
			Streams:  []string{c.cfg.Stream, "0"},
			Count:    int64(c.cfg.BatchSize),
		}).Result()
		if err != nil || len(res) == 0 || len(res[0].Messages) == 0 {
			break
		}

		if err := c.processBatch(ctx, res[0].Messages); err != nil {
			// Give up rather than loop: XAUTOCLAIM on a survivor will recover
			// these, and blocking a deploy on a database that is refusing
			// writes helps nobody.
			c.logger.Warn("drain batch failed; leaving entries pending for XAUTOCLAIM",
				"error", err, "entries", len(res[0].Messages))
			break
		}
		total += len(res[0].Messages)
	}

	c.logger.Info("drain complete", "entries", total, "consumer_id", c.cfg.ConsumerID)
	return nil
}

func (c *Consumer) readNew(ctx context.Context) ([]redis.XMessage, error) {
	res, err := c.rdb.XReadGroup(ctx, &redis.XReadGroupArgs{
		Group:    c.cfg.Group,
		Consumer: c.cfg.ConsumerID,
		// ">" means undelivered entries only. Redis distributes these across
		// the group's consumers, which is what makes scaling 1 -> 3 -> 1 work
		// with no coordination on our side.
		Streams: []string{c.cfg.Stream, ">"},
		Count:   int64(c.cfg.BatchSize),
		Block:   c.cfg.BlockTimeout,
	}).Result()

	if errors.Is(err, redis.Nil) {
		return nil, nil // block timeout with nothing new
	}
	if err != nil {
		return nil, err
	}
	if len(res) == 0 {
		return nil, nil
	}
	return res[0].Messages, nil
}

// processBatch scores a batch, persists it, and only then acks.
func (c *Consumer) processBatch(ctx context.Context, messages []redis.XMessage) error {
	start := time.Now()

	scored := make([]store.Scored, 0, len(messages))
	ackIDs := make([]string, 0, len(messages))
	var latestEvent int64

	for _, m := range messages {
		raw, ok := m.Values["event"].(string)
		if !ok {
			// Malformed entry. Ack it: leaving it pending would have it
			// redelivered forever and eventually wedge the group behind a
			// single bad row.
			c.logger.Warn("entry has no event field; acking to avoid a poison loop", "id", m.ID)
			ackIDs = append(ackIDs, m.ID)
			continue
		}

		var event model.Transaction
		if err := json.Unmarshal([]byte(raw), &event); err != nil {
			c.logger.Warn("undecodable event; acking to avoid a poison loop", "id", m.ID, "error", err)
			ackIDs = append(ackIDs, m.ID)
			continue
		}

		scored = append(scored, store.Scored{
			Event:      event,
			Prediction: c.scorer.Score(event),
			ConsumerID: c.cfg.ConsumerID,
		})
		ackIDs = append(ackIDs, m.ID)

		if event.UnixTime > latestEvent {
			latestEvent = event.UnixTime
		}
	}

	res, err := c.store.Persist(ctx, scored)
	if err != nil {
		return err // NOT acked; Redis will redeliver
	}

	// Ack only now. Everything above is durable.
	if len(ackIDs) > 0 {
		if err := c.ack(ctx, ackIDs...); err != nil {
			// The commit already happened, so nothing is lost — these entries
			// are simply redelivered and absorbed by ON CONFLICT. Worth a log
			// line because it should be rare.
			c.logger.Warn("ack failed after commit; entries will be redelivered and deduped", "error", err)
		}
	}

	c.processed.Add(float64(res.Inserted))
	c.suppressed.Add(float64(res.Suppressed))
	c.alerts.Add(float64(res.Alerted))
	c.batchSecs.Observe(time.Since(start).Seconds())

	if latestEvent > 0 {
		// Event-time lag. The dataset is from 2019-2020, so against real wall
		// clock this is years; what matters is the SHAPE during a replay —
		// whether it climbs (falling behind) or falls (catching up).
		c.lagSeconds.Set(time.Since(time.Unix(latestEvent, 0)).Seconds())
	}

	return nil
}

// refreshLag publishes the group's backlog as a gauge.
//
// This is the "consumer lag as a first-class number" the brief asks for. It
// comes from XINFO GROUPS' own lag field, which is Redis's count of entries
// added but not yet delivered to the group — not something we approximate by
// subtracting IDs.
func (c *Consumer) refreshLag(ctx context.Context) {
	groups, err := c.rdb.XInfoGroups(ctx, c.cfg.Stream).Result()
	if err != nil {
		return
	}
	for _, g := range groups {
		if g.Name == c.cfg.Group {
			c.lagEntries.Set(float64(g.Lag))
			return
		}
	}
}

// reclaimOrphans steals entries left pending by a consumer that went away.
//
// Without this, a hard-killed consumer's in-flight entries sit in the pending
// list forever: they were delivered, so no other consumer will ever receive
// them via ">", and they were never acked, so they are never done. This is the
// backstop that makes a SIGKILL survivable rather than a silent data gap.
func (c *Consumer) reclaimOrphans(ctx context.Context) {
	messages, _, err := c.rdb.XAutoClaim(ctx, &redis.XAutoClaimArgs{
		Stream:   c.cfg.Stream,
		Group:    c.cfg.Group,
		Consumer: c.cfg.ConsumerID,
		MinIdle:  c.cfg.ClaimMinIdle,
		Start:    "0",
		Count:    int64(c.cfg.BatchSize),
	}).Result()
	if err != nil || len(messages) == 0 {
		return
	}

	c.logger.Info("reclaimed orphaned entries",
		"count", len(messages), "consumer_id", c.cfg.ConsumerID)
	c.reclaimed.Add(float64(len(messages)))

	if err := c.processBatch(ctx, messages); err != nil {
		c.logger.Error("reclaimed batch failed", "error", err)
	}
}
