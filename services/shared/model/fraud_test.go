package model

import (
	"encoding/json"
	"math"
	"os"
	"testing"
)

const (
	fraudArtifactPath = "../../../ml/artifacts/fraud.json"
	fraudFixturePath  = "../../../ml/fixtures/fraud_parity.json"
)

type fraudParityFixture struct {
	Tolerance float64 `json:"tolerance"`
	Cases     []struct {
		Event         Transaction `json:"event"`
		ExpectedScore float64     `json:"expected_score"`
	} `json:"cases"`
}

func loadFraudScorer(t *testing.T) *FraudScorer {
	t.Helper()
	if _, err := os.Stat(fraudArtifactPath); err != nil {
		t.Fatalf("fraud artifact not found — run `make data && make train`: %v", err)
	}
	s, err := LoadFraudFile(fraudArtifactPath)
	if err != nil {
		t.Fatalf("load fraud model: %v", err)
	}
	return s
}

// TestFraudParityWithScikitLearn is the fraud model's equivalent of the AG News
// parity test, and exists for the same reason: the feature pipeline is
// implemented twice, in two languages, and drift between them produces
// confidently wrong fraud scores rather than an error.
//
// The fixture deliberately oversamples positives. A random sample at a 0.39%
// base rate would contain roughly one fraud case, so a bug affecting only the
// high-score tail — precisely where the alerting decision is made — could pass
// unnoticed. Half the cases are fraud.
func TestFraudParityWithScikitLearn(t *testing.T) {
	scorer := loadFraudScorer(t)

	raw, err := os.ReadFile(fraudFixturePath)
	if err != nil {
		t.Fatalf("read fraud parity fixture (run `make train`): %v", err)
	}

	var fixture fraudParityFixture
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatalf("parse fraud parity fixture: %v", err)
	}
	if len(fixture.Cases) == 0 {
		t.Fatal("fraud parity fixture has no cases; it would pass vacuously")
	}

	tolerance := fixture.Tolerance
	if tolerance <= 0 {
		tolerance = 1e-9
	}

	var mismatches int
	var worst float64
	worstIdx := -1

	for i, tc := range fixture.Cases {
		got := scorer.Score(tc.Event)

		delta := math.Abs(got.Score - tc.ExpectedScore)
		if delta > worst {
			worst, worstIdx = delta, i
		}
		if delta > tolerance {
			mismatches++
			if mismatches <= 5 {
				t.Errorf("case %d (%s): score = %.15f, scikit-learn said %.15f (delta %.3g > %.3g)",
					i, tc.Event.TransNum, got.Score, tc.ExpectedScore, delta, tolerance)
			}
		}

		// The flag decision must follow from the score and the artifact's own
		// threshold. A mismatch here would mean the alerting boundary differs
		// between training and serving.
		if want := tc.ExpectedScore >= scorer.Threshold(); got.Flagged != want {
			t.Errorf("case %d: Flagged = %v, but score %.6f against threshold %.6f implies %v",
				i, got.Flagged, tc.ExpectedScore, scorer.Threshold(), want)
		}
	}

	if mismatches > 0 {
		t.Fatalf("fraud parity FAILED: %d of %d cases outside tolerance", mismatches, len(fixture.Cases))
	}

	t.Logf("fraud parity holds across %d cases; worst delta %.3g (case %d, tolerance %.3g)",
		len(fixture.Cases), worst, worstIdx, tolerance)
}

// TestHaversineAgainstKnownDistances pins the distance feature against
// independently known values.
//
// The parity test above would catch a broken haversine, but only as a score
// mismatch several layers downstream. These cases fail with a distance, which
// says what actually broke. The 0.5% tolerance accommodates the spherical-Earth
// approximation against real-world reference figures.
func TestHaversineAgainstKnownDistances(t *testing.T) {
	const r = 6371.0

	cases := []struct {
		name                           string
		lat1, lon1, lat2, lon2, wantKM float64
	}{
		{"identical points", 40.7128, -74.0060, 40.7128, -74.0060, 0},
		{"New York to London", 40.7128, -74.0060, 51.5074, -0.1278, 5570},
		{"London to Paris", 51.5074, -0.1278, 48.8566, 2.3522, 344},
		{"equator quarter circumference", 0, 0, 0, 90, 10007},
		{"pole to pole", 90, 0, -90, 0, 20015},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := haversineKM(tc.lat1, tc.lon1, tc.lat2, tc.lon2, r)
			tolerance := math.Max(tc.wantKM*0.005, 1.0)
			if math.Abs(got-tc.wantKM) > tolerance {
				t.Fatalf("haversine = %.1f km, want %.1f km (+/- %.1f)", got, tc.wantKM, tolerance)
			}
		})
	}
}

// TestSigmoidIsNumericallyStable guards the two-branch implementation.
//
// The naive 1/(1+exp(-z)) overflows to NaN for large negative z. At a 0.39%
// base rate the model spends most of its time deep in the negative tail, so
// this is a real input rather than a theoretical one — a NaN score would flow
// straight into the flagging decision.
func TestSigmoidIsNumericallyStable(t *testing.T) {
	for _, z := range []float64{-800, -100, -1, 0, 1, 100, 800} {
		got := sigmoid(z)
		if math.IsNaN(got) || math.IsInf(got, 0) {
			t.Fatalf("sigmoid(%v) = %v, want a finite probability", z, got)
		}
		if got < 0 || got > 1 {
			t.Fatalf("sigmoid(%v) = %v, outside [0,1]", z, got)
		}
	}
	if got := sigmoid(0); math.Abs(got-0.5) > 1e-12 {
		t.Fatalf("sigmoid(0) = %v, want 0.5", got)
	}
}

// TestUnknownCategoryDoesNotBreakScoring asserts that an unseen category
// degrades to "no signal" instead of panicking.
//
// This matters operationally, not theoretically: the consumer processes a
// stream. A panic on one malformed event would take down the consumer and
// stall every partition behind it, turning a single bad row into an outage.
func TestUnknownCategoryDoesNotBreakScoring(t *testing.T) {
	scorer := loadFraudScorer(t)

	base := Transaction{
		TransNum: "probe", Amt: 42.5, Category: "gas_transport", CityPop: 10000,
		Lat: 40.0, Long: -74.0, MerchLat: 40.1, MerchLong: -74.1,
	}

	known := scorer.Score(base)

	unknown := base
	unknown.Category = "category_that_did_not_exist_at_training_time"
	got := scorer.Score(unknown)

	if math.IsNaN(got.Score) || math.IsInf(got.Score, 0) {
		t.Fatalf("unknown category produced a non-finite score: %v", got.Score)
	}
	if got.Score < 0 || got.Score > 1 {
		t.Fatalf("unknown category produced %v, outside [0,1]", got.Score)
	}
	// The two must differ: an unknown category zeroes the one-hot block, which
	// is a genuinely different feature vector. If they matched, the one-hot
	// block would not be contributing at all.
	if got.Score == known.Score {
		t.Fatal("unknown and known categories scored identically; the one-hot block is not contributing")
	}
}

// TestLoadFraudRejectsIncompatibleArtifact asserts the loader refuses
// artifacts this implementation cannot faithfully score, rather than starting
// and producing wrong numbers indefinitely.
func TestLoadFraudRejectsIncompatibleArtifact(t *testing.T) {
	base := map[string]any{
		"model": "t", "schema_version": 1, "threshold": 0.5,
		"features": map[string]any{
			"numeric":             []string{"log_amt", "log_city_pop", "distance_km"},
			"categories":          []string{"a", "b"},
			"haversine_radius_km": 6371.0,
		},
		"scaler": map[string]any{
			"mean":  []float64{0, 0, 0, 0, 0},
			"scale": []float64{1, 1, 1, 1, 1},
		},
		"classifier": map[string]any{
			"coef":      []float64{0.1, 0.1, 0.1, 0.1, 0.1},
			"intercept": 0.0,
		},
	}

	mutate := func(fn func(m map[string]any)) []byte {
		raw, _ := json.Marshal(base)
		var m map[string]any
		_ = json.Unmarshal(raw, &m)
		fn(m)
		out, _ := json.Marshal(m)
		return out
	}

	if _, err := LoadFraud(bytesReader(mutate(func(map[string]any) {}))); err != nil {
		t.Fatalf("baseline fraud artifact should load, got: %v", err)
	}

	cases := []struct {
		name string
		fn   func(m map[string]any)
	}{
		{"reordered numeric features", func(m map[string]any) {
			m["features"].(map[string]any)["numeric"] = []string{"distance_km", "log_amt", "log_city_pop"}
		}},
		{"extra numeric feature", func(m map[string]any) {
			m["features"].(map[string]any)["numeric"] = []string{"log_amt", "log_city_pop", "distance_km", "hour"}
		}},
		{"coefficient count mismatch", func(m map[string]any) {
			m["classifier"].(map[string]any)["coef"] = []float64{0.1, 0.2}
		}},
		{"zero in scaler scale", func(m map[string]any) {
			m["scaler"].(map[string]any)["scale"] = []float64{1, 0, 1, 1, 1}
		}},
		{"threshold outside (0,1)", func(m map[string]any) {
			m["threshold"] = 1.5
		}},
		{"future schema version", func(m map[string]any) {
			m["schema_version"] = 2
		}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := LoadFraud(bytesReader(mutate(tc.fn))); err == nil {
				t.Fatalf("LoadFraud accepted an artifact with %s; it should have been rejected", tc.name)
			}
		})
	}
}
