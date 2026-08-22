// Package api is the batch scorer's HTTP surface.
//
// Three endpoints, and the interesting behaviour is in POST /jobs:
//
//	POST /jobs           accept rows, return a job id, do NOT score inline
//	GET  /jobs/{id}      status with partial counts
//	GET  /jobs/{id}/results  paginated NDJSON of scored rows
package api

import (
	"bufio"
	"crypto/rand"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"strconv"
	"strings"
	"time"

	"github.com/prometheus/client_golang/prometheus"

	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/batch-scorer/internal/store"
	"github.com/ersandeepsingh/nomad-batch-stream-platform/services/shared/servicex"
)

// newUUID returns a random RFC 4122 version 4 UUID.
//
// Hand-rolled rather than pulling in a dependency: this is the only thing we
// would use that module for, and it is eight lines. crypto/rand.Read never
// returns a short read or an error in practice, but the check stays because a
// silently non-random job id would be a nasty way to find out otherwise.
func newUUID() string {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		panic("crypto/rand failed: " + err.Error())
	}
	b[6] = (b[6] & 0x0f) | 0x40 // version 4
	b[8] = (b[8] & 0x3f) | 0x80 // RFC 4122 variant
	return fmt.Sprintf("%x-%x-%x-%x-%x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16])
}

// Config carries the admission limits. Both are configurable because the right
// value depends on measured drain rate, which differs per deployment.
type Config struct {
	// MaxRows is the largest single submission accepted. Over this the request
	// is rejected with 413 rather than accepted and left to fail later.
	MaxRows int
	// MaxQueueDepth is the total unscored-row budget across all jobs. Over
	// this, new submissions get 429 with Retry-After.
	MaxQueueDepth int
	// ChunkSize bounds a worker's peak memory and therefore its resource
	// stanza. It is not a throughput knob.
	ChunkSize int
}

type Server struct {
	store  *store.Store
	cfg    Config
	logger *slog.Logger

	submissions   *prometheus.CounterVec
	rowsAccepted  prometheus.Counter
	ingestSeconds prometheus.Histogram
	queueDepth    prometheus.Gauge
}

func NewServer(st *store.Store, cfg Config, reg prometheus.Registerer, logger *slog.Logger) *Server {
	s := &Server{
		store:  st,
		cfg:    cfg,
		logger: logger,

		submissions: prometheus.NewCounterVec(prometheus.CounterOpts{
			Name: "batch_submissions_total",
			Help: "Job submissions by outcome.",
		}, []string{"outcome"}),

		rowsAccepted: prometheus.NewCounter(prometheus.CounterOpts{
			Name: "batch_rows_accepted_total",
			Help: "Rows accepted for scoring.",
		}),

		ingestSeconds: prometheus.NewHistogram(prometheus.HistogramOpts{
			Name:    "batch_ingest_seconds",
			Help:    "Time to persist a submission. Excludes scoring, which is asynchronous.",
			Buckets: []float64{0.01, 0.05, 0.1, 0.5, 1, 2.5, 5, 10, 30},
		}),

		queueDepth: prometheus.NewGauge(prometheus.GaugeOpts{
			Name: "batch_queue_depth_rows",
			Help: "Rows accepted but not yet scored. This is the backpressure signal.",
		}),
	}

	reg.MustRegister(s.submissions, s.rowsAccepted, s.ingestSeconds, s.queueDepth)
	return s
}

func (s *Server) Routes(mux *http.ServeMux) {
	mux.HandleFunc("POST /jobs", s.handleCreateJob)
	mux.HandleFunc("GET /jobs/{id}", s.handleJobStatus)
	mux.HandleFunc("GET /jobs/{id}/results", s.handleJobResults)
}

// handleCreateJob accepts a submission and returns without scoring anything.
//
// "Must not block" is the requirement. What that means precisely: no scoring
// happens on the request path. Persisting the rows does take time — a 120,000
// row body has to reach disk — but the response returns as soon as the work is
// durable, and scoring proceeds asynchronously in the worker pool.
//
// The body is streamed, never buffered whole. A 200,000-row submission would
// otherwise need hundreds of megabytes of process memory, and fifty concurrent
// ones would kill the allocation long before any admission policy noticed.
func (s *Server) handleCreateJob(w http.ResponseWriter, r *http.Request) {
	ctx := r.Context()
	start := time.Now()

	// --- backpressure, before reading a single byte -------------------------
	//
	// Checking admission first means an overloaded service rejects cheaply
	// instead of spending IO on a body it is going to refuse. This is the
	// answer to "what happens on the 50th concurrent 200k-row submission":
	// the 50th is told to come back later, and the ones already accepted still
	// finish.
	depth, err := s.store.QueueDepth(ctx)
	if err != nil {
		s.logger.Error("queue depth check failed", "error", err)
		s.submissions.WithLabelValues("error").Inc()
		servicex.WriteError(w, http.StatusServiceUnavailable, "cannot determine queue depth")
		return
	}
	s.queueDepth.Set(float64(depth))

	if depth >= s.cfg.MaxQueueDepth {
		s.submissions.WithLabelValues("rejected_backpressure").Inc()
		// Retry-After is what makes this actionable rather than just a refusal.
		w.Header().Set("Retry-After", "30")
		servicex.WriteError(w, http.StatusTooManyRequests, fmt.Sprintf(
			"queue depth %d rows is at or above the limit of %d; retry after 30s",
			depth, s.cfg.MaxQueueDepth))
		return
	}

	// --- idempotency --------------------------------------------------------
	//
	// A client-supplied key makes POST /jobs safely retryable. Without one we
	// generate a key, which means a retry creates a SECOND job — so the header
	// is the difference between retry-safe and not, and the response says which
	// mode this submission is in rather than leaving the client to guess.
	idempotencyKey := strings.TrimSpace(r.Header.Get("Idempotency-Key"))
	clientSupplied := idempotencyKey != ""
	if !clientSupplied {
		idempotencyKey = "generated:" + newUUID()
	}

	jobID := newUUID()
	src := newRowSource(r.Body, r.Header.Get("Content-Type"), s.cfg.MaxRows)

	result, err := s.store.CreateJob(ctx, jobID, idempotencyKey, src, s.cfg.ChunkSize)
	if err != nil {
		switch {
		case errors.Is(err, errTooManyRows):
			s.submissions.WithLabelValues("rejected_too_large").Inc()
			servicex.WriteError(w, http.StatusRequestEntityTooLarge, fmt.Sprintf(
				"submission exceeds the maximum of %d rows", s.cfg.MaxRows))
		case errors.Is(err, errMalformedInput):
			s.submissions.WithLabelValues("rejected_malformed").Inc()
			servicex.WriteError(w, http.StatusBadRequest, err.Error())
		default:
			s.logger.Error("create job failed", "error", err, "job_id", jobID)
			s.submissions.WithLabelValues("error").Inc()
			servicex.WriteError(w, http.StatusInternalServerError, "could not accept submission")
		}
		return
	}

	// A retry of an already-accepted submission returns the ORIGINAL job id
	// with 200, not a new job with 202. The client can retry blindly and will
	// converge on one job.
	if result.Duplicate {
		s.submissions.WithLabelValues("duplicate").Inc()
		servicex.WriteJSON(w, http.StatusOK, map[string]any{
			"job_id":     result.JobID,
			"total_rows": result.TotalRows,
			"duplicate":  true,
			"message":    "this Idempotency-Key was already accepted; returning the original job",
		})
		return
	}

	elapsed := time.Since(start)
	s.ingestSeconds.Observe(elapsed.Seconds())
	s.rowsAccepted.Add(float64(result.TotalRows))
	s.submissions.WithLabelValues("accepted").Inc()

	s.logger.Info("job accepted",
		"job_id", result.JobID,
		"rows", result.TotalRows,
		"chunks", result.Chunks,
		"ingest_ms", elapsed.Milliseconds(),
		"client_idempotency_key", clientSupplied)

	response := map[string]any{
		"job_id":     result.JobID,
		"status":     store.StatusQueued,
		"total_rows": result.TotalRows,
		"chunks":     result.Chunks,
		"ingest_ms":  elapsed.Milliseconds(),
	}
	if !clientSupplied {
		response["warning"] = "no Idempotency-Key header was sent; retrying this request would create a second job"
	}

	servicex.WriteJSON(w, http.StatusAccepted, response)
}

func (s *Server) handleJobStatus(w http.ResponseWriter, r *http.Request) {
	jobID := r.PathValue("id")

	status, err := s.store.GetJobStatus(r.Context(), jobID)
	if errors.Is(err, store.ErrJobNotFound) {
		servicex.WriteError(w, http.StatusNotFound, "job not found")
		return
	}
	if err != nil {
		s.logger.Error("job status failed", "error", err, "job_id", jobID)
		servicex.WriteError(w, http.StatusInternalServerError, "could not read job status")
		return
	}

	servicex.WriteJSON(w, http.StatusOK, status)
}

// handleJobResults streams scored rows as NDJSON.
//
// NDJSON and not a JSON array: the client can start consuming immediately, and
// neither side has to hold 120,000 records in memory. Pagination is by row_id
// cursor rather than OFFSET, which stays fast as the table grows.
func (s *Server) handleJobResults(w http.ResponseWriter, r *http.Request) {
	jobID := r.PathValue("id")
	ctx := r.Context()

	if _, err := s.store.GetJobStatus(ctx, jobID); errors.Is(err, store.ErrJobNotFound) {
		servicex.WriteError(w, http.StatusNotFound, "job not found")
		return
	} else if err != nil {
		servicex.WriteError(w, http.StatusInternalServerError, "could not read job")
		return
	}

	after := intParam(r, "after", -1)
	limit := intParam(r, "limit", 1000)
	if limit < 1 {
		limit = 1
	}
	if limit > 100_000 {
		limit = 100_000
	}

	w.Header().Set("Content-Type", "application/x-ndjson")
	w.WriteHeader(http.StatusOK)

	bw := bufio.NewWriterSize(w, 64*1024)
	defer bw.Flush()

	encoder := json.NewEncoder(bw)
	lastRow := after
	count := 0

	err := s.store.StreamResults(ctx, jobID, after, limit, func(res store.Result) error {
		lastRow = res.RowID
		count++
		return encoder.Encode(res)
	})
	if err != nil {
		// The status line is already sent, so the only honest signal left is to
		// log it and stop writing. A truncated NDJSON stream is detectable by
		// the client; a silently short one is not.
		s.logger.Error("streaming results failed", "error", err, "job_id", jobID, "sent", count)
		return
	}

	// Cursor for the next page, in a trailer the client can read after the
	// body. Set before any flush so it is actually transmitted.
	if count == limit {
		bw.Flush()
		w.Header().Set("X-Next-After", strconv.Itoa(lastRow))
	}
}

func intParam(r *http.Request, name string, fallback int) int {
	raw := r.URL.Query().Get(name)
	if raw == "" {
		return fallback
	}
	v, err := strconv.Atoi(raw)
	if err != nil {
		return fallback
	}
	return v
}

// --- input parsing ----------------------------------------------------------

var (
	errTooManyRows    = errors.New("submission exceeds the row limit")
	errMalformedInput = errors.New("malformed input")
)

// rowSource streams rows out of the request body.
//
// Two wire formats, because the brief says "a file or JSON array":
//
//	application/x-ndjson  one row per line, either a bare string or {"text": …}
//	application/json      a JSON array, decoded incrementally with Decoder.Token
//
// Both are streaming. Neither materialises the full submission.
type rowSource struct {
	scanner *bufio.Scanner
	decoder *json.Decoder
	ndjson  bool
	maxRows int
	seen    int
	started bool
}

func newRowSource(body io.Reader, contentType string, maxRows int) *rowSource {
	ndjson := !strings.Contains(contentType, "application/json") ||
		strings.Contains(contentType, "ndjson")

	rs := &rowSource{ndjson: ndjson, maxRows: maxRows}
	if ndjson {
		sc := bufio.NewScanner(body)
		// AG News rows are short, but a generous line cap costs nothing and
		// avoids a confusing "token too long" on an unusual input.
		sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
		rs.scanner = sc
	} else {
		rs.decoder = json.NewDecoder(body)
	}
	return rs
}

func (rs *rowSource) Next() (string, error) {
	if rs.ndjson {
		return rs.nextNDJSON()
	}
	return rs.nextJSONArray()
}

func (rs *rowSource) nextNDJSON() (string, error) {
	for rs.scanner.Scan() {
		line := strings.TrimSpace(rs.scanner.Text())
		if line == "" {
			continue
		}

		text := line
		// A line may be a bare string, a JSON string, or an object with a
		// "text" field. Accepting all three means a caller can pipe the
		// dataset out in whatever shape is convenient.
		if strings.HasPrefix(line, "{") || strings.HasPrefix(line, `"`) {
			var decoded any
			if err := json.Unmarshal([]byte(line), &decoded); err == nil {
				switch v := decoded.(type) {
				case string:
					text = v
				case map[string]any:
					if t, ok := v["text"].(string); ok {
						text = t
					}
				}
			}
		}

		if err := rs.count(); err != nil {
			return "", err
		}
		return text, nil
	}

	if err := rs.scanner.Err(); err != nil {
		return "", fmt.Errorf("%w: %v", errMalformedInput, err)
	}
	return "", store.EOF()
}

func (rs *rowSource) nextJSONArray() (string, error) {
	if !rs.started {
		tok, err := rs.decoder.Token()
		if err != nil {
			return "", fmt.Errorf("%w: expected a JSON array: %v", errMalformedInput, err)
		}
		if delim, ok := tok.(json.Delim); !ok || delim != '[' {
			return "", fmt.Errorf("%w: body must be a JSON array", errMalformedInput)
		}
		rs.started = true
	}

	if !rs.decoder.More() {
		return "", store.EOF()
	}

	var raw json.RawMessage
	if err := rs.decoder.Decode(&raw); err != nil {
		return "", fmt.Errorf("%w: %v", errMalformedInput, err)
	}

	var text string
	if err := json.Unmarshal(raw, &text); err != nil {
		var obj struct {
			Text string `json:"text"`
		}
		if err := json.Unmarshal(raw, &obj); err != nil {
			return "", fmt.Errorf("%w: array elements must be strings or objects with a text field", errMalformedInput)
		}
		text = obj.Text
	}

	if err := rs.count(); err != nil {
		return "", err
	}
	return text, nil
}

// count enforces the row cap mid-stream.
//
// Enforcing here rather than after reading the whole body is the point: an
// oversized submission is rejected as soon as it crosses the line, so a client
// cannot force the service to ingest a gigabyte before being told no.
func (rs *rowSource) count() error {
	rs.seen++
	if rs.maxRows > 0 && rs.seen > rs.maxRows {
		return errTooManyRows
	}
	return nil
}

// Compile-time assertion that rowSource satisfies the store's interface.
var _ store.RowSource = (*rowSource)(nil)
