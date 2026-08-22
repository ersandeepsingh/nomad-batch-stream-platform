package consumer

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"os"
	"testing"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/redis/go-redis/v9"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/fraud-scorer/internal/store"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/model"
)

type fakeStore struct {
	err   error
	calls int
	last  []store.Scored
}

func (f *fakeStore) Persist(_ context.Context, batch []store.Scored) (store.WriteResult, error) {
	f.calls++
	f.last = batch
	if f.err != nil {
		return store.WriteResult{}, f.err
	}
	return store.WriteResult{Inserted: len(batch)}, nil
}

func testScorer(t *testing.T) *model.FraudScorer {
	t.Helper()
	s, err := model.LoadFraudFile("../../../../ml/artifacts/fraud.json")
	if err != nil {
		t.Fatalf("load fraud model: %v", err)
	}
	return s
}

func testConsumer(t *testing.T, st persister) (*Consumer, *[][]string) {
	t.Helper()
	c := New(nil, st, testScorer(t), Config{
		Stream: "transactions",
		Group:  "fraud-scorers",
	}, prometheus.NewRegistry(), slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{Level: slog.LevelError})))

	var acked [][]string
	c.ack = func(_ context.Context, ids ...string) error {
		cp := append([]string(nil), ids...)
		acked = append(acked, cp)
		return nil
	}
	return c, &acked
}

func eventMessage(t *testing.T, id string, tx model.Transaction) redis.XMessage {
	t.Helper()
	raw, err := json.Marshal(tx)
	if err != nil {
		t.Fatal(err)
	}
	return redis.XMessage{ID: id, Values: map[string]any{"event": string(raw)}}
}

func sampleTx(id string) model.Transaction {
	return model.Transaction{
		TransNum: id, UnixTime: 1_325_376_018, CCNum: "2703186189652095",
		Amt: 4.97, Category: "misc_net", Merchant: "fraud_Rippin, Kub and Mann",
		CityPop: 3495, Lat: 36.0, Long: -82.0, MerchLat: 36.01, MerchLong: -82.05,
	}
}

// TestProcessBatchDoesNotAckWhenPersistFails is the delivery-semantics test.
//
// Ack-before-commit is the single most consequential bug available in this
// service: a crash between those two lines loses the event forever. This test
// is what makes "we never reverse them" a checked property rather than a
// comment.
func TestProcessBatchDoesNotAckWhenPersistFails(t *testing.T) {
	st := &fakeStore{err: errors.New("postgres is down")}
	c, acked := testConsumer(t, st)

	err := c.processBatch(context.Background(), []redis.XMessage{
		eventMessage(t, "1-0", sampleTx("aaa")),
		eventMessage(t, "1-1", sampleTx("bbb")),
	})
	if err == nil {
		t.Fatal("expected persist error to surface")
	}
	if st.calls != 1 {
		t.Fatalf("Persist called %d times, want 1", st.calls)
	}
	if len(*acked) != 0 {
		t.Fatalf("acked %v after a failed persist; those events would be lost on a crash", *acked)
	}
}

func TestProcessBatchAcksOnlyAfterSuccessfulPersist(t *testing.T) {
	st := &fakeStore{}
	c, acked := testConsumer(t, st)

	err := c.processBatch(context.Background(), []redis.XMessage{
		eventMessage(t, "1-0", sampleTx("aaa")),
		eventMessage(t, "1-1", sampleTx("bbb")),
	})
	if err != nil {
		t.Fatalf("processBatch: %v", err)
	}
	if st.calls != 1 {
		t.Fatalf("Persist called %d times, want 1", st.calls)
	}
	if len(st.last) != 2 {
		t.Fatalf("persisted %d events, want 2", len(st.last))
	}
	if len(*acked) != 1 || len((*acked)[0]) != 2 {
		t.Fatalf("acked %v, want [1-0 1-1]", *acked)
	}
}

func TestProcessBatchAcksMalformedEntriesWithoutPersistingThem(t *testing.T) {
	st := &fakeStore{}
	c, acked := testConsumer(t, st)

	err := c.processBatch(context.Background(), []redis.XMessage{
		{ID: "poison-1", Values: map[string]any{"nope": "x"}},
		{ID: "poison-2", Values: map[string]any{"event": "not-json"}},
		eventMessage(t, "1-0", sampleTx("ok")),
	})
	if err != nil {
		t.Fatalf("processBatch: %v", err)
	}
	if len(st.last) != 1 || st.last[0].Event.TransNum != "ok" {
		t.Fatalf("persisted %#v, want only the valid event", st.last)
	}
	if len(*acked) != 1 || len((*acked)[0]) != 3 {
		t.Fatalf("acked %v, want all three ids so a poison row cannot stall the group", *acked)
	}
}

func TestBusyGroupIsRecognised(t *testing.T) {
	if !isBusyGroup(errors.New("BUSYGROUP Consumer Group name already exists")) {
		t.Fatal("BUSYGROUP should be treated as success")
	}
	if isBusyGroup(errors.New("NOGROUP No such key")) {
		t.Fatal("NOGROUP is a real error")
	}
	if isBusyGroup(nil) {
		t.Fatal("nil is not BUSYGROUP")
	}
}

func TestNoGroupIsRecognised(t *testing.T) {
	if !isNoGroup(errors.New("NOGROUP No such key 'transactions'")) {
		t.Fatal("NOGROUP should be recognised so the group can be recreated")
	}
	if isNoGroup(errors.New("BUSYGROUP already exists")) {
		t.Fatal("BUSYGROUP is not NOGROUP")
	}
}
