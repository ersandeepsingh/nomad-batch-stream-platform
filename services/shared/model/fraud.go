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

// Transaction is the event payload the producer emits.
//
// Note what is absent: `is_fraud`. The label is stripped at the producer and
// stored separately, so the consumer structurally cannot see the answer. That
// is not a convention we remember to follow — there is no field here to put it
// in.
type Transaction struct {
	TransNum string `json:"trans_num"`
	UnixTime int64  `json:"unix_time"`
	CCNum    string `json:"cc_num"`

	Amt      float64 `json:"amt"`
	Category string  `json:"category"`
	Merchant string  `json:"merchant"`
	CityPop  int64   `json:"city_pop"`

	// Cardholder and merchant coordinates. The distance between them is the
	// one engineered feature.
	Lat       float64 `json:"lat"`
	Long      float64 `json:"long"`
	MerchLat  float64 `json:"merch_lat"`
	MerchLong float64 `json:"merch_long"`
}

type fraudArtifact struct {
	Model         string  `json:"model"`
	SchemaVersion int     `json:"schema_version"`
	Threshold     float64 `json:"threshold"`

	Features struct {
		Numeric           []string `json:"numeric"`
		Categories        []string `json:"categories"`
		HaversineRadiusKM float64  `json:"haversine_radius_km"`
	} `json:"features"`

	Scaler struct {
		Mean  []float64 `json:"mean"`
		Scale []float64 `json:"scale"`
	} `json:"scaler"`

	Classifier struct {
		Coef      []float64 `json:"coef"`
		Intercept float64   `json:"intercept"`
	} `json:"classifier"`
}

// FraudScorer scores a single transaction. Immutable after Load and safe for
// concurrent use, which is what lets the consumer loop and the synchronous
// /score HTTP handler share one instance — literally the same object, not two
// copies of the same logic.
type FraudScorer struct {
	threshold  float64
	categories map[string]int
	numCats    int
	radiusKM   float64

	mean  []float64
	scale []float64
	coef  []float64
	bias  float64

	version string
}

// FraudPrediction is one scored transaction.
type FraudPrediction struct {
	TransNum string  `json:"trans_num"`
	Score    float64 `json:"score"`
	Flagged  bool    `json:"flagged"`
	// Threshold is echoed so a caller can see what decision boundary produced
	// `flagged` without having to know the deployment's configuration.
	Threshold float64 `json:"threshold"`
}

// LoadFraud reads a fraud artifact and validates the assumptions this
// implementation depends on.
//
// As with the AG News loader, every check here corresponds to a change on the
// Python side that would otherwise produce a service that starts happily and
// scores incorrectly forever.
func LoadFraud(r io.Reader) (*FraudScorer, error) {
	raw, err := io.ReadAll(r)
	if err != nil {
		return nil, fmt.Errorf("read fraud artifact: %w", err)
	}

	var a fraudArtifact
	if err := json.Unmarshal(raw, &a); err != nil {
		return nil, fmt.Errorf("parse fraud artifact: %w", err)
	}

	if a.SchemaVersion != 1 {
		return nil, fmt.Errorf("unsupported fraud artifact schema_version %d", a.SchemaVersion)
	}

	// The numeric block order is a positional contract with the training
	// script: the coefficient vector is indexed by position, so a reordering
	// would apply the wrong weight to every numeric feature.
	wantNumeric := []string{"log_amt", "log_city_pop", "distance_km"}
	if len(a.Features.Numeric) != len(wantNumeric) {
		return nil, fmt.Errorf("artifact has %d numeric features, this build implements %d",
			len(a.Features.Numeric), len(wantNumeric))
	}
	for i, want := range wantNumeric {
		if a.Features.Numeric[i] != want {
			return nil, fmt.Errorf("numeric feature %d is %q, this build implements %q",
				i, a.Features.Numeric[i], want)
		}
	}

	if a.Features.HaversineRadiusKM <= 0 {
		return nil, fmt.Errorf("artifact has a non-positive haversine radius")
	}

	nFeatures := len(wantNumeric) + len(a.Features.Categories)
	if len(a.Classifier.Coef) != nFeatures {
		return nil, fmt.Errorf("artifact has %d coefficients for %d features",
			len(a.Classifier.Coef), nFeatures)
	}
	if len(a.Scaler.Mean) != nFeatures || len(a.Scaler.Scale) != nFeatures {
		return nil, fmt.Errorf("scaler has %d/%d entries for %d features",
			len(a.Scaler.Mean), len(a.Scaler.Scale), nFeatures)
	}
	for i, s := range a.Scaler.Scale {
		if s == 0 {
			return nil, fmt.Errorf("scaler scale[%d] is zero; standardising would divide by zero", i)
		}
	}
	if a.Threshold <= 0 || a.Threshold >= 1 {
		return nil, fmt.Errorf("threshold %v is not a probability strictly between 0 and 1", a.Threshold)
	}

	categories := make(map[string]int, len(a.Features.Categories))
	for i, c := range a.Features.Categories {
		categories[c] = i
	}

	sum := sha256.Sum256(raw)

	return &FraudScorer{
		threshold:  a.Threshold,
		categories: categories,
		numCats:    len(a.Features.Categories),
		radiusKM:   a.Features.HaversineRadiusKM,
		mean:       a.Scaler.Mean,
		scale:      a.Scaler.Scale,
		coef:       a.Classifier.Coef,
		bias:       a.Classifier.Intercept,
		version:    hex.EncodeToString(sum[:]),
	}, nil
}

func LoadFraudFile(path string) (*FraudScorer, error) {
	f, err := os.Open(path)
	if err != nil {
		return nil, fmt.Errorf("open fraud artifact: %w", err)
	}
	defer f.Close()
	return LoadFraud(f)
}

func (s *FraudScorer) Version() string    { return s.version }
func (s *FraudScorer) Threshold() float64 { return s.threshold }
func (s *FraudScorer) CategoryCount() int { return s.numCats }

// Score evaluates one transaction.
//
// Must reproduce the Python pipeline exactly:
//
//	features   [log1p(amt), log1p(city_pop), haversine_km, one-hot(category)]
//	scale      (x - mean) / scale, per feature
//	decision   sigmoid(coef · x + intercept)
//
// The one-hot block is all zeros for an unseen category, matching what the
// training script does. A category that did not exist at training time
// therefore contributes no signal rather than crashing a consumer mid-stream —
// which matters, because a poison event that panics the consumer would stall
// the whole stream.
func (s *FraudScorer) Score(t Transaction) FraudPrediction {
	z := s.bias

	// Numeric block, standardised and weighted in one pass. Written out rather
	// than looped so the positional contract with the artifact is visible.
	numeric := [3]float64{
		math.Log1p(t.Amt),
		math.Log1p(float64(t.CityPop)),
		haversineKM(t.Lat, t.Long, t.MerchLat, t.MerchLong, s.radiusKM),
	}
	for i, v := range numeric {
		z += s.coef[i] * ((v - s.mean[i]) / s.scale[i])
	}

	// One-hot block. Only the matching column is 1, but every column still
	// contributes: a zero is standardised to (0 - mean)/scale, which is not
	// zero. Skipping the non-matching columns would be a subtle and completely
	// silent scoring bug.
	base := len(numeric)
	for i := 0; i < s.numCats; i++ {
		x := 0.0
		if idx, ok := s.categories[t.Category]; ok && idx == i {
			x = 1.0
		}
		z += s.coef[base+i] * ((x - s.mean[base+i]) / s.scale[base+i])
	}

	score := sigmoid(z)

	return FraudPrediction{
		TransNum:  t.TransNum,
		Score:     score,
		Flagged:   score >= s.threshold,
		Threshold: s.threshold,
	}
}

// haversineKM is the great-circle distance between two points.
//
// The full haversine, not an equirectangular approximation: the training
// script uses this formula and this radius, and a cheaper approximation would
// diverge in exactly the long-distance cases that carry the fraud signal.
func haversineKM(lat1, lon1, lat2, lon2, radiusKM float64) float64 {
	p1 := lat1 * math.Pi / 180
	p2 := lat2 * math.Pi / 180
	dPhi := (lat2 - lat1) * math.Pi / 180
	dLambda := (lon2 - lon1) * math.Pi / 180

	sinPhi := math.Sin(dPhi / 2)
	sinLambda := math.Sin(dLambda / 2)

	a := sinPhi*sinPhi + math.Cos(p1)*math.Cos(p2)*sinLambda*sinLambda
	return 2 * radiusKM * math.Asin(math.Sqrt(a))
}

// sigmoid is written in the numerically stable two-branch form. The naive
// 1/(1+exp(-z)) overflows for large negative z; at this class imbalance the
// scores sit far into the negative tail, so that is a real input, not a
// theoretical one.
func sigmoid(z float64) float64 {
	if z >= 0 {
		return 1 / (1 + math.Exp(-z))
	}
	e := math.Exp(z)
	return e / (1 + e)
}
