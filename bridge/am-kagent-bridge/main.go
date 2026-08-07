// am-kagent-bridge: translates Alertmanager v2 webhook payloads into A2A 1.0
// JSON-RPC SendMessage calls against the sre-reactive-agent.
//
// HTTP endpoints:
//   POST /alert   — Alertmanager webhook receiver
//   GET  /healthz — liveness / readiness probe
//   GET  /metrics — Prometheus metrics (alert_received_total, a2a_send_total,
//                   a2a_send_errors_total, a2a_send_duration_seconds)
//
// A2A 1.0 wire format (kagent 1.0, A2A protocol 1.0.0):
//   - URL path selects the Agent: POST /agents/{namespace}/{name}
//   - method: "SendMessage" (JSON-RPC binding, PascalCase)
//   - role: "ROLE_USER" (proto enum values)
//   - parts: [{"text": ...}] — the 0.x "kind" discriminator is removed
//   - A2A-Version: 1.0 header is mandatory on every request
//
// All A2A calls are fire-and-forget: params.configuration.returnImmediately
// makes the server return the task at creation, so Alertmanager never waits
// for agent completion and does not trigger its retry loop. A 30 s timeout
// covers task acceptance.

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/google/uuid"
)

// ── Alertmanager webhook payload ─────────────────────────────────────────────

type amPayload struct {
	Receiver string   `json:"receiver"`
	Status   string   `json:"status"`
	Alerts   []amAlert `json:"alerts"`
}

type amAlert struct {
	Status      string            `json:"status"`
	Labels      map[string]string `json:"labels"`
	Annotations map[string]string `json:"annotations"`
	StartsAt    time.Time         `json:"startsAt"`
	Fingerprint string            `json:"fingerprint"`
	GeneratorURL string           `json:"generatorURL"`
}

// ── A2A 1.0 JSON-RPC payload ─────────────────────────────────────────────────

type a2aRequest struct {
	JSONRPC string     `json:"jsonrpc"`
	ID      string     `json:"id"`
	Method  string     `json:"method"` // "SendMessage" in the A2A 1.0 JSON-RPC binding
	Params  a2aParams  `json:"params"`
}

type a2aParams struct {
	Message      a2aMessage  `json:"message"`
	Configuration *a2aConfig  `json:"configuration,omitempty"`
}

// a2aConfig carries SendMessageConfiguration. returnImmediately=true makes
// the server respond as soon as the task is created instead of blocking for
// the full agent run (A2A 1.0 spec §3.2.2: operations are blocking by
// default, and a reactive-agent run takes minutes).
type a2aConfig struct {
	ReturnImmediately bool `json:"returnImmediately,omitempty"`
}

type a2aMessage struct {
	MessageID string    `json:"messageId"`
	Role      string    `json:"role"` // "ROLE_USER" — proto enum value
	Parts     []a2aPart `json:"parts"`
}

// A2A 1.0 removed the Part "kind" discriminator: the JSON member itself
// ("text") identifies the part type.
type a2aPart struct {
	Text string `json:"text"`
}

// a2aResponse models just the JSON-RPC envelope member we care about: a
// successful call returns "result", a failed one returns "error".
type a2aResponse struct {
	Result json.RawMessage `json:"result"`
	Error  *struct {
		Code    int             `json:"code"`
		Message string          `json:"message"`
		Data    json.RawMessage `json:"data"`
	} `json:"error"`
}

// ── Metrics (manual, stdlib-only) ────────────────────────────────────────────

var (
	metricAlertsReceived  atomic.Uint64
	metricA2ASent         atomic.Uint64
	metricA2AErrors       atomic.Uint64
	// histogram approximated as sum + count (Prometheus text format)
	metricA2ADurationSum  atomic.Uint64 // nanoseconds
	metricA2ADurationCount atomic.Uint64
)

func metricsHandler(w http.ResponseWriter, _ *http.Request) {
	recv  := metricAlertsReceived.Load()
	sent  := metricA2ASent.Load()
	errs  := metricA2AErrors.Load()
	dsum  := metricA2ADurationSum.Load()
	dcnt  := metricA2ADurationCount.Load()

	var dSumSec float64
	if dcnt > 0 {
		dSumSec = float64(dsum) / 1e9
	}

	fmt.Fprintf(w,
		"# HELP alert_received_total Total Alertmanager alerts received.\n"+
		"# TYPE alert_received_total counter\n"+
		"alert_received_total %d\n"+
		"# HELP a2a_send_total Total A2A SendMessage calls attempted.\n"+
		"# TYPE a2a_send_total counter\n"+
		"a2a_send_total %d\n"+
		"# HELP a2a_send_errors_total Total A2A calls that failed.\n"+
		"# TYPE a2a_send_errors_total counter\n"+
		"a2a_send_errors_total %d\n"+
		"# HELP a2a_send_duration_seconds_sum Sum of A2A call durations.\n"+
		"# TYPE a2a_send_duration_seconds_sum untyped\n"+
		"a2a_send_duration_seconds_sum %f\n"+
		"# HELP a2a_send_duration_seconds_count Count of A2A calls measured.\n"+
		"# TYPE a2a_send_duration_seconds_count untyped\n"+
		"a2a_send_duration_seconds_count %d\n",
		recv, sent, errs, dSumSec, dcnt,
	)
}

// ── Bridge core ──────────────────────────────────────────────────────────────

type bridge struct {
	a2aEndpoint string // e.g. http://kagent-controller.kagent.svc:8083/agents/kagent/sre-reactive-agent
	client      *http.Client
	log         *slog.Logger
}

func (b *bridge) buildPrompt(alert amAlert) string {
	var sb strings.Builder
	sb.WriteString("ALERTMANAGER ALERT (autonomous handling requested)\n")
	sb.WriteString("---\n")
	write := func(k, v string) {
		if v != "" {
			fmt.Fprintf(&sb, "%-14s %s\n", k+":", v)
		}
	}
	write("alertname", alert.Labels["alertname"])
	write("severity", alert.Labels["severity"])
	write("namespace", alert.Labels["namespace"])
	write("pod", alert.Labels["pod"])
	write("deployment", alert.Labels["deployment"])
	write("container", alert.Labels["container"])
	write("starts_at", alert.StartsAt.UTC().Format(time.RFC3339))
	write("summary", alert.Annotations["summary"])
	write("playbook", alert.Annotations["kagent_action"])
	write("generatorURL", alert.GeneratorURL)
	sb.WriteString("---\n")
	sb.WriteString("Follow the playbook. Scale the Deployment horizontally when the root cause\n")
	sb.WriteString("is transient and scaling helps — scaling is autonomous. A pod restart is\n")
	sb.WriteString("approval-gated: submit it through the gated delete tool and pause for the\n")
	sb.WriteString("operator. If the root cause is structural, draft the fix as a manifest patch\n")
	sb.WriteString("and call the appropriate HITL-gated tool — do not apply structural changes\n")
	sb.WriteString("without operator approval. Never act on system or infrastructure namespaces.\n")
	return sb.String()
}

func (b *bridge) sendA2A(ctx context.Context, alert amAlert) error {
	payload := a2aRequest{
		JSONRPC: "2.0",
		ID:      alert.Fingerprint,
		Method:  "SendMessage",
		Params: a2aParams{
			Message: a2aMessage{
				MessageID: uuid.NewString(),
				Role:      "ROLE_USER",
				Parts: []a2aPart{
					{Text: b.buildPrompt(alert)},
				},
			},
			// Fire-and-forget at the protocol level: the server returns the
			// task in a non-terminal state immediately instead of blocking
			// for the full (minutes-long) agent run.
			Configuration: &a2aConfig{ReturnImmediately: true},
		},
	}

	body, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("marshal: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, b.a2aEndpoint, bytes.NewReader(body))
	if err != nil {
		return fmt.Errorf("build request: %w", err)
	}
	req.Header.Set("Content-Type", "application/json")
	// Mandatory in A2A 1.0: without the version header the controller rejects
	// the call ("this version is not supported: requested \"0.3\", served \"1.0\"").
	req.Header.Set("A2A-Version", "1.0")
	// Request the HITL extension. Without this header, a tool-approval pause
	// (requireApproval) produces a task at INPUT_REQUIRED with no answerable
	// payload attached: kagent never attaches the tool_approval_request, so no
	// client can approve or reject the pending call (kagent docs: "a pause that
	// no one can answer"). Re-reading the task with the header later does not
	// recover the payload.
	req.Header.Set("A2A-Extensions", "https://kagent.dev/extensions/hitl/v1")

	start := time.Now()
	resp, err := b.client.Do(req)
	elapsed := time.Since(start)

	metricA2ADurationSum.Add(uint64(elapsed.Nanoseconds()))
	metricA2ADurationCount.Add(1)

	if err != nil {
		return fmt.Errorf("http: %w", err)
	}
	defer resp.Body.Close()

	// Read the body instead of draining it: a JSON-RPC error travels as
	// {"error": {...}} with HTTP 200, so the status code alone is not enough.
	respBody, err := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	if err != nil {
		return fmt.Errorf("read body: %w", err)
	}

	if resp.StatusCode >= 400 {
		return fmt.Errorf("a2a returned HTTP %d: %s", resp.StatusCode, truncate(respBody, 200))
	}

	var decoded a2aResponse
	if err := json.Unmarshal(respBody, &decoded); err != nil {
		return fmt.Errorf("decode response: %w", err)
	}
	if decoded.Error != nil {
		return fmt.Errorf("a2a JSON-RPC error %d: %s", decoded.Error.Code, decoded.Error.Message)
	}
	return nil
}

func truncate(b []byte, n int) string {
	if len(b) <= n {
		return string(b)
	}
	return string(b[:n]) + "..."
}

func (b *bridge) alertHandler(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}

	var payload amPayload
	if err := json.NewDecoder(r.Body).Decode(&payload); err != nil {
		b.log.Error("decode payload", "err", err)
		http.Error(w, "bad request", http.StatusBadRequest)
		return
	}

	// Respond to Alertmanager immediately — agent execution is async.
	w.WriteHeader(http.StatusAccepted)

	for _, alert := range payload.Alerts {
		if alert.Status != "firing" {
			continue
		}
		metricAlertsReceived.Add(1)
		metricA2ASent.Add(1)

		go func(a amAlert) {
			ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			defer cancel()

			if err := b.sendA2A(ctx, a); err != nil {
				metricA2AErrors.Add(1)
				b.log.Error("a2a send failed",
					"fingerprint", a.Fingerprint,
					"alertname", a.Labels["alertname"],
					"namespace", a.Labels["namespace"],
					"pod", a.Labels["pod"],
					"err", err,
				)
				return
			}
			b.log.Info("a2a task dispatched",
				"fingerprint", a.Fingerprint,
				"alertname", a.Labels["alertname"],
				"namespace", a.Labels["namespace"],
				"pod", a.Labels["pod"],
			)
		}(alert)
	}
}

// ── Main ──────────────────────────────────────────────────────────────────────

func main() {
	log := slog.New(slog.NewJSONHandler(os.Stdout, nil))

	endpoint := os.Getenv("KAGENT_A2A_ENDPOINT")
	if endpoint == "" {
		endpoint = "http://kagent-controller.kagent.svc.cluster.local:8083/agents/kagent/sre-reactive-agent"
	}

	port := os.Getenv("PORT")
	if port == "" {
		port = "8080"
	}
	if _, err := strconv.Atoi(port); err != nil {
		log.Error("invalid PORT", "port", port)
		os.Exit(1)
	}

	b := &bridge{
		a2aEndpoint: endpoint,
		log:         log,
		client: &http.Client{
			Timeout: 35 * time.Second, // slightly above the context timeout
		},
	}

	mux := http.NewServeMux()
	mux.HandleFunc("/alert", b.alertHandler)
	mux.HandleFunc("/healthz", func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.Write([]byte("ok"))
	})
	mux.HandleFunc("/metrics", metricsHandler)

	addr := ":" + port
	log.Info("am-kagent-bridge starting", "addr", addr, "a2a_endpoint", endpoint)

	srv := &http.Server{
		Addr:         addr,
		Handler:      mux,
		ReadTimeout:  10 * time.Second,
		WriteTimeout: 10 * time.Second,
		IdleTimeout:  60 * time.Second,
	}

	if err := srv.ListenAndServe(); err != nil {
		log.Error("server error", "err", err)
		os.Exit(1)
	}
}
