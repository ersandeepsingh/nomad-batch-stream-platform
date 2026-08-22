package main

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/model"
)

func TestParseRate(t *testing.T) {
	cases := []struct {
		in      string
		want    float64
		wantErr bool
	}{
		{"max", 0, false},
		{"", 0, false},
		{"wall", 1, false},
		{"1x", 1, false},
		{"100x", 100, false},
		{"2.5x", 2.5, false},
		{"0x", 0, true},
		{"fast", 0, true},
		{"-3x", 0, true},
	}
	for _, tc := range cases {
		got, err := parseRate(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("parseRate(%q) succeeded with %v, want error", tc.in, got)
			}
			continue
		}
		if err != nil {
			t.Errorf("parseRate(%q): %v", tc.in, err)
			continue
		}
		if got != tc.want {
			t.Errorf("parseRate(%q) = %v, want %v", tc.in, got, tc.want)
		}
	}
}

// TestEmittedPayloadHasNoLabel is the hold-out guarantee, checked at the
// type boundary rather than by inspecting a file. model.Transaction has no
// is_fraud field, so a marshal cannot leak the label even if a future edit
// to the producer forgets to discard the column.
func TestEmittedPayloadHasNoLabel(t *testing.T) {
	raw, err := json.Marshal(model.Transaction{
		TransNum: "abc", UnixTime: 1, CCNum: "1",
		Amt: 4.97, Category: "misc_net", Merchant: "x",
		CityPop: 10, Lat: 1, Long: 2, MerchLat: 3, MerchLong: 4,
	})
	if err != nil {
		t.Fatal(err)
	}
	if strings.Contains(strings.ToLower(string(raw)), "fraud") {
		t.Fatalf("emitted payload contains a fraud-related field: %s", raw)
	}

	var m map[string]any
	if err := json.Unmarshal(raw, &m); err != nil {
		t.Fatal(err)
	}
	if _, ok := m["is_fraud"]; ok {
		t.Fatal("payload has is_fraud; the consumer would be able to see the answer")
	}
}
