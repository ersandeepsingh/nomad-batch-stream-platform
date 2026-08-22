package model

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"
)

// TestTransactionTypeHasNoLabelField pins the hold-out at the type system.
// Adding an IsFraud field later would compile and would be the easiest way
// to accidentally put the answer back on the wire.
func TestTransactionTypeHasNoLabelField(t *testing.T) {
	rt := reflect.TypeOf(Transaction{})
	for i := 0; i < rt.NumField(); i++ {
		name := rt.Field(i).Name
		tag := rt.Field(i).Tag.Get("json")
		if strings.Contains(strings.ToLower(name), "fraud") || strings.Contains(tag, "fraud") {
			t.Fatalf("Transaction has field %s (%s); the label must not exist on the event type", name, tag)
		}
	}
}

func TestScoreEndpointAndConsumerSharePredictionShape(t *testing.T) {
	scorer := loadFraudScorer(t)
	tx := Transaction{
		TransNum: "shared-path", Amt: 42.5, Category: "gas_transport", CityPop: 10000,
		Lat: 40.0, Long: -74.0, MerchLat: 40.1, MerchLong: -74.1,
	}
	a := scorer.Score(tx)
	b := scorer.Score(tx)
	if a != b {
		t.Fatalf("same scorer produced different predictions: %#v vs %#v", a, b)
	}
	raw, err := json.Marshal(a)
	if err != nil {
		t.Fatal(err)
	}
	var round FraudPrediction
	if err := json.Unmarshal(raw, &round); err != nil {
		t.Fatal(err)
	}
	if round.TransNum != a.TransNum || round.Flagged != a.Flagged {
		t.Fatalf("prediction did not survive JSON: %#v", round)
	}
}
