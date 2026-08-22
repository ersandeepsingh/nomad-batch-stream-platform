// Package servicex holds the operational surface every service in this
// platform exposes: liveness, readiness, metrics, and a shutdown that actually
// waits.
//
// It exists so that "health checks that mean something" is implemented once
// rather than approximated three times. The brief is explicit that a /health
// returning 200 unconditionally is worse than no health check, and that it
// will be read.
package servicex

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"sync/atomic"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
)

// Check is one named dependency probe. It must do real work — a round trip to
// the dependency — not report a cached flag.
type Check struct {
	Name string
	Func func(context.Context) error
}

// Health serves /healthz, /readyz and /metrics.
//
// The split is deliberate and the two endpoints answer different questions:
//
//	/healthz  is this process alive and not wedged?
//	          Nomad restarts the allocation when this fails.
//
//	/readyz   can this process actually serve?
//	          Dependencies are probed for real. Traefik and Nomad use this to
//	          decide whether to send work here.
//
// Conflating them is how you get an allocation that gets restarted because its
// database is down, which fixes nothing and loses whatever was in flight.
type Health struct {
	checks    []Check
	registry  *prometheus.Registry
	ready     atomic.Bool
	startedAt time.Time

	// timeout bounds each readiness probe. Without it a hung dependency makes
	// /readyz hang too, and the health check times out with no useful message.
	timeout time.Duration
}

func NewHealth(registry *prometheus.Registry, checks ...Check) *Health {
	return &Health{
		checks:    checks,
		registry:  registry,
		startedAt: time.Now(),
		timeout:   3 * time.Second,
	}
}

// SetReady gates readiness on startup work (loading a model, warming a pool)
// that must finish before traffic arrives.
func (h *Health) SetReady(ready bool) { h.ready.Store(ready) }

// Handler wires the operational endpoints onto a mux.
func (h *Health) Handler(mux *http.ServeMux) {
	mux.HandleFunc("/healthz", h.handleLive)
	mux.HandleFunc("/readyz", h.handleReady)
	mux.Handle("/metrics", promhttp.HandlerFor(h.registry, promhttp.HandlerOpts{}))
}

// handleLive answers whether the process is running. It deliberately does NOT
// consult dependencies: a database outage should not cause Nomad to kill and
// restart every service that uses it.
func (h *Health) handleLive(w http.ResponseWriter, r *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"status": "alive",
		"uptime": time.Since(h.startedAt).Round(time.Second).String(),
	})
}

// handleReady probes every dependency for real and reports which ones failed.
//
// Returning the individual results, not just a status code, is the difference
// between a check that tells you something and one that only tells you that
// something is wrong.
func (h *Health) handleReady(w http.ResponseWriter, r *http.Request) {
	if !h.ready.Load() {
		writeJSON(w, http.StatusServiceUnavailable, map[string]any{
			"status": "not ready",
			"reason": "startup has not completed",
		})
		return
	}

	results := make(map[string]string, len(h.checks))
	healthy := true

	for _, c := range h.checks {
		ctx, cancel := context.WithTimeout(r.Context(), h.timeout)
		err := c.Func(ctx)
		cancel()

		if err != nil {
			results[c.Name] = "error: " + err.Error()
			healthy = false
			continue
		}
		results[c.Name] = "ok"
	}

	status := http.StatusOK
	label := "ready"
	if !healthy {
		status = http.StatusServiceUnavailable
		label = "not ready"
	}

	writeJSON(w, status, map[string]any{
		"status": label,
		"checks": results,
	})
}

func writeJSON(w http.ResponseWriter, status int, body any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(body)
}

// WriteJSON is the shared JSON responder for service handlers.
func WriteJSON(w http.ResponseWriter, status int, body any) { writeJSON(w, status, body) }

// WriteError emits a consistently shaped error body.
func WriteError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]any{"error": msg})
}

// NewRegistry returns a registry carrying a model_info gauge.
//
// The model version is a content hash of the artifact, exposed as a label so
// "which model produced this score" is answerable from the dashboard rather
// than by inspecting an image. That is the observable half of the artifact
// distribution story in ADR-008.
func NewRegistry(service, modelVersion string) *prometheus.Registry {
	reg := prometheus.NewRegistry()

	info := prometheus.NewGaugeVec(prometheus.GaugeOpts{
		Name: "model_info",
		Help: "Loaded model artifact, labelled with its content hash.",
	}, []string{"service", "version"})
	info.WithLabelValues(service, modelVersion).Set(1)

	reg.MustRegister(info)
	return reg
}

// Serve runs an HTTP server and shuts it down cleanly when ctx is cancelled.
func Serve(ctx context.Context, addr string, handler http.Handler, gracePeriod time.Duration) error {
	srv := &http.Server{
		Addr:              addr,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		// No WriteTimeout: POST /jobs streams a 120,000-row body and
		// GET /jobs/{id}/results streams a large response. A blanket write
		// deadline would sever exactly the requests this service exists for.
	}

	errCh := make(chan error, 1)
	go func() {
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			errCh <- err
			return
		}
		errCh <- nil
	}()

	select {
	case err := <-errCh:
		return err
	case <-ctx.Done():
		shutdownCtx, cancel := context.WithTimeout(context.Background(), gracePeriod)
		defer cancel()
		if err := srv.Shutdown(shutdownCtx); err != nil {
			return fmt.Errorf("graceful shutdown: %w", err)
		}
		return nil
	}
}
