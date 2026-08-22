package model

import (
	"encoding/json"
	"math"
	"os"
	"path/filepath"
	"testing"
)

// This file exists because the model is implemented twice: fitted by
// scikit-learn in Python, and evaluated by hand in Go. That is a deliberate
// trade recorded in ADR-001, and its entire cost is the risk that the two
// implementations drift apart without anyone noticing — a drift that produces
// confident, wrong predictions rather than an error.
//
// TestParityWithScikitLearn is what makes the trade safe. Delete it and the Go
// forward pass becomes an assertion nobody checked.

const (
	artifactPath = "../../../ml/artifacts/agnews.json"
	fixturePath  = "../../../ml/fixtures/agnews_parity.json"
)

type parityFixture struct {
	Model     string  `json:"model"`
	Tolerance float64 `json:"tolerance"`
	Cases     []struct {
		Text                  string    `json:"text"`
		ExpectedLabel         string    `json:"expected_label"`
		ExpectedProbabilities []float64 `json:"expected_probabilities"`
	} `json:"cases"`
}

func loadClassifier(t *testing.T) *Classifier {
	t.Helper()

	path, err := filepath.Abs(artifactPath)
	if err != nil {
		t.Fatalf("resolve artifact path: %v", err)
	}
	if _, err := os.Stat(path); err != nil {
		t.Fatalf("model artifact not found at %s — run `make train` first: %v", path, err)
	}

	c, err := LoadFile(path)
	if err != nil {
		t.Fatalf("load model: %v", err)
	}
	return c
}

// TestParityWithScikitLearn replays scikit-learn's own predictions for a fixed
// sample and asserts the Go implementation reproduces them.
//
// Probabilities are compared, not just labels. A label can match while the
// transform is subtly wrong — an off-by-one in the IDF lookup, a missing L2
// normalisation, or a tokeniser that splits "café" — because argmax is robust
// to small errors in a way that the distribution is not. Comparing the full
// distribution is what turns this from a smoke test into a real assertion.
func TestParityWithScikitLearn(t *testing.T) {
	classifier := loadClassifier(t)

	raw, err := os.ReadFile(fixturePath)
	if err != nil {
		t.Fatalf("read parity fixture (run `make train`): %v", err)
	}

	var fixture parityFixture
	if err := json.Unmarshal(raw, &fixture); err != nil {
		t.Fatalf("parse parity fixture: %v", err)
	}

	if len(fixture.Cases) == 0 {
		t.Fatal("parity fixture has no cases; it would pass vacuously")
	}

	tolerance := fixture.Tolerance
	if tolerance <= 0 {
		tolerance = 1e-6
	}

	var labelMismatches, probMismatches int
	var worstDelta float64
	worstCase := -1

	for i, tc := range fixture.Cases {
		got := classifier.Predict(tc.Text)

		if got.Label != tc.ExpectedLabel {
			labelMismatches++
			if labelMismatches <= 5 {
				t.Errorf("case %d: label = %q, scikit-learn said %q\n  text: %.120q",
					i, got.Label, tc.ExpectedLabel, tc.Text)
			}
		}

		if len(got.Probabilities) != len(tc.ExpectedProbabilities) {
			t.Fatalf("case %d: got %d probabilities, fixture has %d",
				i, len(got.Probabilities), len(tc.ExpectedProbabilities))
		}

		for k, want := range tc.ExpectedProbabilities {
			delta := math.Abs(got.Probabilities[k] - want)
			if delta > worstDelta {
				worstDelta, worstCase = delta, i
			}
			if delta > tolerance {
				probMismatches++
				if probMismatches <= 5 {
					t.Errorf("case %d class %d: probability = %.12f, scikit-learn said %.12f (delta %.3g > %.3g)\n  text: %.120q",
						i, k, got.Probabilities[k], want, delta, tolerance, tc.Text)
				}
			}
		}
	}

	if labelMismatches > 0 || probMismatches > 0 {
		t.Fatalf("parity FAILED over %d cases: %d label mismatches, %d probability mismatches",
			len(fixture.Cases), labelMismatches, probMismatches)
	}

	t.Logf("parity holds across %d cases; worst probability delta %.3g (case %d, tolerance %.3g)",
		len(fixture.Cases), worstDelta, worstCase, tolerance)
}

// TestTokenizerMatchesScikitLearn pins the tokeniser against outputs captured
// from Python directly. The parity test above would catch most tokenizer bugs,
// but only as a probability mismatch several layers downstream. These cases
// name the behaviour explicitly, so a failure says what broke.
//
// Every expectation was produced by running the equivalent regex in Python:
//
//	re.compile(r"(?u)\b\w\w+\b").findall(text.lower())
func TestTokenizerMatchesScikitLearn(t *testing.T) {
	cases := []struct {
		name string
		in   string
		want []string
	}{
		{
			name: "punctuation and casing",
			in:   "Wall St. Bears Claw Back Into the Black (Reuters)",
			want: []string{"wall", "st", "bears", "claw", "back", "into", "the", "black", "reuters"},
		},
		{
			// "AT&T" yields "at" but not "t": a single-character run is
			// dropped, not kept. Likewise the digits in "3.5%".
			name: "single character runs are dropped",
			in:   "AT&T Corp. gains 3.5% -- shares up!",
			want: []string{"at", "corp", "gains", "shares", "up"},
		},
		{
			// The case a naive Go regexp gets wrong: RE2's \w is ASCII, so
			// "café" would tokenise as "caf". Python's (?u)\w does not.
			name: "unicode letters stay in one token",
			in:   "Café naïve résumé x9 a b cd",
			want: []string{"café", "naïve", "résumé", "x9", "cd"},
		},
		{
			name: "digits and underscores are word characters",
			in:   "model_v2 scored 99 percent",
			want: []string{"model_v2", "scored", "99", "percent"},
		},
		{
			name: "empty input",
			in:   "",
			want: []string{},
		},
		{
			name: "no tokens of length two or more",
			in:   "a b 1 !",
			want: []string{},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := Tokenize(tc.in)
			if len(got) != len(tc.want) {
				t.Fatalf("Tokenize(%q) = %q, want %q", tc.in, got, tc.want)
			}
			for i := range got {
				if got[i] != tc.want[i] {
					t.Fatalf("Tokenize(%q) = %q, want %q", tc.in, got, tc.want)
				}
			}
		})
	}
}

// TestLoadRejectsIncompatibleArtifact asserts that Load refuses configurations
// this implementation does not actually support.
//
// This matters more than it looks. If someone enables sublinear_tf in the
// training script, every field still parses and the service starts happily —
// it just scores with the wrong maths, forever, with no error. The only place
// that can be caught is at load time.
func TestLoadRejectsIncompatibleArtifact(t *testing.T) {
	base := map[string]any{
		"model":          "test",
		"schema_version": 1,
		"classes":        []string{"A", "B"},
		"vectorizer": map[string]any{
			"lowercase":     true,
			"token_pattern": `(?u)\b\w\w+\b`,
			"sublinear_tf":  false,
			"smooth_idf":    true,
			"norm":          "l2",
			"vocabulary":    map[string]int{"alpha": 0, "beta": 1},
			"idf":           []float64{1.0, 2.0},
		},
		"classifier": map[string]any{
			"coef":      [][]float64{{0.1, 0.2}, {0.3, 0.4}},
			"intercept": []float64{0.0, 0.0},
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

	cases := []struct {
		name string
		fn   func(m map[string]any)
	}{
		{"sublinear_tf enabled", func(m map[string]any) {
			m["vectorizer"].(map[string]any)["sublinear_tf"] = true
		}},
		{"lowercase disabled", func(m map[string]any) {
			m["vectorizer"].(map[string]any)["lowercase"] = false
		}},
		{"unsupported norm", func(m map[string]any) {
			m["vectorizer"].(map[string]any)["norm"] = "l1"
		}},
		{"different token pattern", func(m map[string]any) {
			m["vectorizer"].(map[string]any)["token_pattern"] = `\S+`
		}},
		{"future schema version", func(m map[string]any) {
			m["schema_version"] = 2
		}},
		{"coefficient rows do not match classes", func(m map[string]any) {
			m["classifier"].(map[string]any)["coef"] = [][]float64{{0.1, 0.2}}
		}},
		{"idf length does not match vocabulary", func(m map[string]any) {
			m["vectorizer"].(map[string]any)["idf"] = []float64{1.0}
		}},
	}

	// Sanity: the unmutated artifact must load, or every case below passes
	// for the wrong reason.
	if _, err := Load(bytesReader(mutate(func(map[string]any) {}))); err != nil {
		t.Fatalf("baseline artifact should load, got: %v", err)
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := Load(bytesReader(mutate(tc.fn))); err == nil {
				t.Fatalf("Load accepted an artifact with %s; it should have been rejected", tc.name)
			}
		})
	}
}

func TestPredictIsDeterministic(t *testing.T) {
	classifier := loadClassifier(t)

	const text = "Stocks rallied on Wednesday as technology shares led broad market gains."
	first := classifier.Predict(text)

	// Scoring sums over a sparse vector. If that iteration ever became
	// map-ordered, floating point non-associativity would make results differ
	// between runs in the last bits — enough to make the parity test flaky.
	for i := 0; i < 50; i++ {
		got := classifier.Predict(text)
		if got.Label != first.Label {
			t.Fatalf("run %d: label changed from %q to %q", i, first.Label, got.Label)
		}
		for k := range got.Probabilities {
			if got.Probabilities[k] != first.Probabilities[k] {
				t.Fatalf("run %d class %d: probability changed from %.17g to %.17g (bit-level non-determinism)",
					i, k, first.Probabilities[k], got.Probabilities[k])
			}
		}
	}
}

func TestEmptyAndUnknownTextDoesNotPanic(t *testing.T) {
	classifier := loadClassifier(t)

	for _, text := range []string{"", "   ", "!!! ??? ...", "zzzzqqqxxx unknowable"} {
		got := classifier.Predict(text)
		if got.Label == "" {
			t.Fatalf("Predict(%q) returned an empty label", text)
		}
		var total float64
		for _, p := range got.Probabilities {
			if math.IsNaN(p) || math.IsInf(p, 0) {
				t.Fatalf("Predict(%q) produced a non-finite probability: %v", text, got.Probabilities)
			}
			total += p
		}
		if math.Abs(total-1.0) > 1e-9 {
			t.Fatalf("Predict(%q) probabilities sum to %v, want 1", text, total)
		}
	}
}
