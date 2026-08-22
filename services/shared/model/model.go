// Package model implements the serving side of the AG News topic classifier.
//
// Training happens in Python (ml/train_agnews.py); serving happens here. The
// model crosses that boundary as JSON — a vocabulary, an IDF vector, and a
// coefficient matrix — and this package implements the forward pass by hand.
// ADR-001 records why that route was chosen over ONNX or a Python sidecar.
//
// The cost of the choice is that scikit-learn's TF-IDF transform exists twice,
// in two languages, and the two can drift apart silently. Nothing in this
// package prevents that. What prevents it is the parity test in
// model_test.go, which replays scikit-learn's own predictions for a fixed
// sample and asserts agreement to 1e-6. If that test is deleted, this package
// becomes a guess.
package model

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"math"
	"os"
)

// artifact mirrors the JSON written by ml/train_agnews.py.
type artifact struct {
	Model         string   `json:"model"`
	SchemaVersion int      `json:"schema_version"`
	Classes       []string `json:"classes"`

	Vectorizer struct {
		Lowercase    bool           `json:"lowercase"`
		TokenPattern string         `json:"token_pattern"`
		SublinearTF  bool           `json:"sublinear_tf"`
		SmoothIDF    bool           `json:"smooth_idf"`
		Norm         string         `json:"norm"`
		Vocabulary   map[string]int `json:"vocabulary"`
		IDF          []float64      `json:"idf"`
	} `json:"vectorizer"`

	Classifier struct {
		Coef      [][]float64 `json:"coef"`
		Intercept []float64   `json:"intercept"`
	} `json:"classifier"`
}

// Classifier scores text into one of the model's classes. It is immutable
// after Load and safe for concurrent use, which is what lets a single instance
// be shared across every worker goroutine and every HTTP handler.
type Classifier struct {
	classes    []string
	vocabulary map[string]int
	idf        []float64
	coef       [][]float64
	intercept  []float64

	// version is the SHA-256 of the artifact bytes. It is exported as a
	// metric label so "which model produced this score" is answerable from
	// the dashboard rather than by inspecting an image.
	version string
}

// Prediction is one scored document.
type Prediction struct {
	Label string `json:"label"`
	// Confidence is the probability of the winning class, not a distance from
	// a decision boundary.
	Confidence float64 `json:"confidence"`
	// Probabilities is the full distribution, in Classes() order. Callers
	// comparing against scikit-learn need this: a label can match while the
	// underlying transform is wrong.
	Probabilities []float64 `json:"probabilities,omitempty"`
}

// Load reads a JSON artifact and validates that its assumptions match what
// this implementation actually does.
//
// The validation is the point. Every field checked here is one where a change
// on the Python side would produce a model this code scores confidently and
// incorrectly, with no error anywhere. Refusing to load is the only way that
// failure becomes visible.
func Load(r io.Reader) (*Classifier, error) {
	raw, err := io.ReadAll(r)
	if err != nil {
		return nil, fmt.Errorf("read model artifact: %w", err)
	}

	var a artifact
	if err := json.Unmarshal(raw, &a); err != nil {
		return nil, fmt.Errorf("parse model artifact: %w", err)
	}

	if a.SchemaVersion != 1 {
		return nil, fmt.Errorf("unsupported artifact schema_version %d (this build understands 1)", a.SchemaVersion)
	}

	// Each of these corresponds to a branch this code does not implement.
	// Silently ignoring them would mean scoring with the wrong maths.
	if !a.Vectorizer.Lowercase {
		return nil, fmt.Errorf("artifact has lowercase=false; Tokenize always lowercases")
	}
	if a.Vectorizer.SublinearTF {
		return nil, fmt.Errorf("artifact has sublinear_tf=true; transform uses raw term counts")
	}
	if a.Vectorizer.Norm != "l2" {
		return nil, fmt.Errorf("artifact has norm=%q; transform only implements l2", a.Vectorizer.Norm)
	}
	if want := `(?u)\b\w\w+\b`; a.Vectorizer.TokenPattern != want {
		return nil, fmt.Errorf("artifact token_pattern is %q, but Tokenize implements %q", a.Vectorizer.TokenPattern, want)
	}

	if len(a.Classes) == 0 {
		return nil, fmt.Errorf("artifact has no classes")
	}
	if len(a.Classifier.Coef) != len(a.Classes) {
		return nil, fmt.Errorf("artifact has %d coefficient rows for %d classes", len(a.Classifier.Coef), len(a.Classes))
	}
	if len(a.Classifier.Intercept) != len(a.Classes) {
		return nil, fmt.Errorf("artifact has %d intercepts for %d classes", len(a.Classifier.Intercept), len(a.Classes))
	}
	if len(a.Vectorizer.Vocabulary) == 0 {
		return nil, fmt.Errorf("artifact has an empty vocabulary")
	}
	if len(a.Vectorizer.IDF) != len(a.Vectorizer.Vocabulary) {
		return nil, fmt.Errorf("artifact has %d idf weights for %d vocabulary terms",
			len(a.Vectorizer.IDF), len(a.Vectorizer.Vocabulary))
	}
	for i, row := range a.Classifier.Coef {
		if len(row) != len(a.Vectorizer.IDF) {
			return nil, fmt.Errorf("coefficient row %d has %d features, expected %d", i, len(row), len(a.Vectorizer.IDF))
		}
	}

	sum := sha256.Sum256(raw)

	return &Classifier{
		classes:    a.Classes,
		vocabulary: a.Vectorizer.Vocabulary,
		idf:        a.Vectorizer.IDF,
		coef:       a.Classifier.Coef,
		intercept:  a.Classifier.Intercept,
		version:    hex.EncodeToString(sum[:]),
	}, nil
}

// LoadFile reads an artifact from disk.
func LoadFile(path string) (*Classifier, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("open model artifact: %w", err)
	}
	defer f.Close()
	return Load(f)
}

// Version is the SHA-256 of the artifact bytes, used as the model version
// label in metrics.
func (c *Classifier) Version() string { return c.version }

// Classes returns the label names, in the order probabilities are reported.
func (c *Classifier) Classes() []string { return c.classes }

// VocabularySize is exported for the readiness endpoint, so /readyz can report
// that a real model is loaded rather than merely that a pointer is non-nil.
func (c *Classifier) VocabularySize() int { return len(c.vocabulary) }

// Predict scores a single document.
//
// Safe for concurrent use: nothing here mutates the Classifier.
func (c *Classifier) Predict(text string) Prediction {
	vec := c.transform(text)

	// Decision function: W·x + b, one row per class.
	scores := make([]float64, len(c.classes))
	for class := range c.classes {
		s := c.intercept[class]
		row := c.coef[class]
		for i, idx := range vec.indices {
			s += row[idx] * vec.values[i]
		}
		scores[class] = s
	}

	probabilities := softmax(scores)

	best := 0
	for i := 1; i < len(probabilities); i++ {
		if probabilities[i] > probabilities[best] {
			best = i
		}
	}

	return Prediction{
		Label:         c.classes[best],
		Confidence:    probabilities[best],
		Probabilities: probabilities,
	}
}

// softmax matches scikit-learn's multinomial LogisticRegression, which is what
// the lbfgs solver fits for a multiclass problem.
//
// The maximum is subtracted before exponentiating. That is not defensive
// boilerplate: without it a large positive score overflows to +Inf and the
// whole distribution becomes NaN.
func softmax(scores []float64) []float64 {
	max := scores[0]
	for _, s := range scores[1:] {
		if s > max {
			max = s
		}
	}

	out := make([]float64, len(scores))
	var total float64
	for i, s := range scores {
		e := math.Exp(s - max)
		out[i] = e
		total += e
	}
	for i := range out {
		out[i] /= total
	}
	return out
}
