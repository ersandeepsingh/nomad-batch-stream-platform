// Command fraud-producer replays card transactions onto a Redis Stream.
//
// The dataset has a real time axis, so this is a replay clock rather than a
// load generator: events are emitted in unix_time order at wall-clock speed,
// at an Nx multiple, or as fast as the consumer will take them.
//
// It reads the label and deliberately does not publish it. That guarantee is
// implemented here, in the one place it can be verified, rather than by
// pre-stripping the column in a data-prep step.
package main

import (
	"context"
	"encoding/csv"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log/slog"
	"os"
	"os/signal"
	"strconv"
	"syscall"
	"time"

	"github.com/redis/go-redis/v9"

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
	var (
		path   = flag.String("file", servicex.Env("REPLAY_FILE", "/data/card_replay.csv"), "replay CSV")
		rate   = flag.String("rate", servicex.Env("REPLAY_RATE", "max"), "wall | <N>x | max")
		limit  = flag.Int("limit", envInt("REPLAY_LIMIT", 0), "stop after N events (0 = all)")
		stream = flag.String("stream", servicex.Env("REDIS_STREAM", "transactions"), "stream key")
		batch  = flag.Int("batch", envInt("REPLAY_BATCH", 500), "events per pipeline flush")
	)
	flag.Parse()

	redisAddr, err := servicex.MustEnv("REDIS_ADDR")
	if err != nil {
		return err
	}

	speed, err := parseRate(*rate)
	if err != nil {
		return err
	}

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	rdb := redis.NewClient(&redis.Options{Addr: redisAddr})
	defer rdb.Close()

	if err := rdb.Ping(ctx).Err(); err != nil {
		return fmt.Errorf("redis unreachable at %s: %w", redisAddr, err)
	}

	f, err := os.Open(*path)
	if err != nil {
		return fmt.Errorf("open replay file: %w", err)
	}
	defer f.Close()

	reader := csv.NewReader(f)
	reader.ReuseRecord = true

	header, err := reader.Read()
	if err != nil {
		return fmt.Errorf("read header: %w", err)
	}
	col := make(map[string]int, len(header))
	for i, name := range header {
		col[name] = i
	}

	// Fail fast on a schema change rather than silently emitting zeros for a
	// column that quietly got renamed.
	for _, required := range []string{
		"trans_num", "unix_time", "cc_num", "amt", "category", "merchant",
		"city_pop", "lat", "long", "merch_lat", "merch_long", "is_fraud",
	} {
		if _, ok := col[required]; !ok {
			return fmt.Errorf("replay file is missing required column %q", required)
		}
	}

	logger.Info("replay starting",
		"file", *path, "stream", *stream, "rate", *rate, "limit", *limit)

	var (
		sent          int
		firstEventSec int64
		startWall     = time.Now()
		pipe          = rdb.Pipeline()
		pending       int
	)

	flush := func() error {
		if pending == 0 {
			return nil
		}
		if _, err := pipe.Exec(ctx); err != nil {
			return fmt.Errorf("XADD pipeline: %w", err)
		}
		pending = 0
		return nil
	}

	for {
		if ctx.Err() != nil {
			logger.Info("interrupted; flushing")
			break
		}

		record, err := reader.Read()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return fmt.Errorf("read replay row: %w", err)
		}

		// THE LABEL IS READ AND DISCARDED.
		//
		// It is never assigned into the event, so there is no field on
		// model.Transaction that could carry it and no code path that could
		// leak it. The consumer structurally cannot see the answer.
		_ = record[col["is_fraud"]]

		event := model.Transaction{
			TransNum:  record[col["trans_num"]],
			UnixTime:  parseInt(record[col["unix_time"]]),
			CCNum:     record[col["cc_num"]],
			Amt:       parseFloat(record[col["amt"]]),
			Category:  record[col["category"]],
			Merchant:  record[col["merchant"]],
			CityPop:   parseInt(record[col["city_pop"]]),
			Lat:       parseFloat(record[col["lat"]]),
			Long:      parseFloat(record[col["long"]]),
			MerchLat:  parseFloat(record[col["merch_lat"]]),
			MerchLong: parseFloat(record[col["merch_long"]]),
		}

		// The replay clock. Event time is compared against elapsed wall time
		// scaled by `speed`, so the emitted stream preserves the dataset's own
		// inter-arrival pattern instead of a synthetic uniform rate.
		if speed > 0 {
			if firstEventSec == 0 {
				firstEventSec = event.UnixTime
			}
			eventOffset := time.Duration(event.UnixTime-firstEventSec) * time.Second
			target := time.Duration(float64(eventOffset) / speed)
			if ahead := target - time.Since(startWall); ahead > 0 {
				if err := flush(); err != nil {
					return err
				}
				select {
				case <-ctx.Done():
					return nil
				case <-time.After(ahead):
				}
			}
		}

		payload, err := json.Marshal(event)
		if err != nil {
			return fmt.Errorf("marshal event: %w", err)
		}

		pipe.XAdd(ctx, &redis.XAddArgs{
			Stream: *stream,
			Values: map[string]any{"event": payload},
		})
		pending++
		sent++

		if pending >= *batch {
			if err := flush(); err != nil {
				return err
			}
		}

		if *limit > 0 && sent >= *limit {
			break
		}

		if sent%100_000 == 0 {
			logger.Info("replay progress", "sent", sent,
				"rate_per_sec", int(float64(sent)/time.Since(startWall).Seconds()))
		}
	}

	if err := flush(); err != nil {
		return err
	}

	elapsed := time.Since(startWall)
	logger.Info("replay complete",
		"sent", sent,
		"seconds", elapsed.Round(time.Millisecond).String(),
		"events_per_sec", int(float64(sent)/elapsed.Seconds()))

	return nil
}

// parseRate turns the --rate flag into a speed multiplier.
//
//	"max"  emit as fast as Redis accepts        -> 0 (no pacing)
//	"wall" replay at the dataset's own pace     -> 1
//	"100x" replay 100 times faster than reality -> 100
func parseRate(s string) (float64, error) {
	switch s {
	case "max", "":
		return 0, nil
	case "wall", "1x":
		return 1, nil
	}
	if len(s) > 1 && (s[len(s)-1] == 'x' || s[len(s)-1] == 'X') {
		v, err := strconv.ParseFloat(s[:len(s)-1], 64)
		if err != nil || v <= 0 {
			return 0, fmt.Errorf("invalid rate %q: want wall, max, or Nx", s)
		}
		return v, nil
	}
	return 0, fmt.Errorf("invalid rate %q: want wall, max, or Nx", s)
}

func parseInt(s string) int64 {
	v, _ := strconv.ParseFloat(s, 64)
	return int64(v)
}

func parseFloat(s string) float64 {
	v, _ := strconv.ParseFloat(s, 64)
	return v
}

func envInt(key string, fallback int) int {
	v, err := servicex.EnvInt(key, fallback)
	if err != nil {
		return fallback
	}
	return v
}
