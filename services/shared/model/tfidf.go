package model

import (
	"math"
	"sort"
	"strings"
	"unicode"
)

// Tokenize reproduces scikit-learn's TfidfVectorizer tokenisation for the
// configuration this project trains with: lowercase=True and the default
// token_pattern r"(?u)\b\w\w+\b".
//
// It is written as a rune scan rather than a regular expression, for two
// reasons.
//
// The correctness one: Go's regexp is RE2, where \b is an ASCII word boundary
// and \w is ASCII-only. Python's (?u)\w matches Unicode alphanumerics, so
// "café" is one token in scikit-learn and would be two under Go's \w. A regexp
// transliteration of the pattern would therefore be subtly wrong on exactly
// the inputs nobody checks.
//
// The equivalence: with \w+ greedy and \b anchoring both ends, the pattern is
// just "every maximal run of word characters, of length two or more". Single
// character runs are dropped entirely rather than split. Verified against
// scikit-learn:
//
//	"AT&T Corp. gains 3.5%" -> [at corp gains]   ("t", "3", "5" are length 1)
//	"Café naïve x9 a b cd"  -> [café naïve x9 cd]
//
// The speed one is a bonus, and it matters at 120,000 rows.
func Tokenize(text string) []string {
	// scikit-learn lowercases the whole document before tokenising. Doing the
	// same, rather than folding rune by rune, keeps the behaviour identical
	// for mappings where case conversion changes length.
	lowered := strings.ToLower(text)

	tokens := make([]string, 0, 32)
	start := -1
	runeCount := 0

	flush := func(end int) {
		if start >= 0 && runeCount >= 2 {
			tokens = append(tokens, lowered[start:end])
		}
		start = -1
		runeCount = 0
	}

	for i, r := range lowered {
		if isWordRune(r) {
			if start < 0 {
				start = i
			}
			runeCount++
			continue
		}
		flush(i)
	}
	flush(len(lowered))

	return tokens
}

// isWordRune matches Python's \w under re.UNICODE: letters, numerics, and
// underscore. Go's unicode.IsNumber covers IsDigit, so both are not needed.
func isWordRune(r rune) bool {
	return r == '_' || unicode.IsLetter(r) || unicode.IsNumber(r)
}

// sparseVector is a document's TF-IDF representation, kept sorted by feature
// index.
//
// Sorted rather than a map on purpose: floating point addition is not
// associative, and Go randomises map iteration order, so summing a dot product
// over a map produces results that differ in the last bits between runs. That
// would make the parity test intermittently fail for reasons unrelated to
// correctness. Sorted order makes scoring bit-for-bit reproducible.
type sparseVector struct {
	indices []int
	values  []float64
}

// transform turns raw text into the L2-normalised TF-IDF vector that the
// classifier expects.
//
// Must match scikit-learn exactly:
//
//	tf       raw count, because sublinear_tf=False
//	idf      taken from the fitted artifact, ln((1+n)/(1+df))+1 with smooth_idf
//	tf-idf   tf * idf
//	norm     L2, applied across the whole row
//
// Out-of-vocabulary tokens are dropped, which is what transform() (as opposed
// to fit_transform()) does.
func (c *Classifier) transform(text string) sparseVector {
	counts := make(map[int]float64, 32)

	for _, token := range Tokenize(text) {
		if idx, ok := c.vocabulary[token]; ok {
			counts[idx]++
		}
	}

	if len(counts) == 0 {
		return sparseVector{}
	}

	indices := make([]int, 0, len(counts))
	for idx := range counts {
		indices = append(indices, idx)
	}
	sort.Ints(indices)

	values := make([]float64, len(indices))
	var sumSquares float64
	for i, idx := range indices {
		v := counts[idx] * c.idf[idx]
		values[i] = v
		sumSquares += v * v
	}

	// An all-zero row stays all zero; scikit-learn does not divide by zero
	// here either.
	if norm := math.Sqrt(sumSquares); norm > 0 {
		for i := range values {
			values[i] /= norm
		}
	}

	return sparseVector{indices: indices, values: values}
}
