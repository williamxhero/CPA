// Run from CPA-Core-ex:
// go test -overlay ../ops/tests/issue224_overlay.json -run TestIssue224 -v ./internal/api
package api

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/ojson"
	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/registry"
	runtimeexecutor "github.com/router-for-me/CLIProxyAPI/v8/internal/runtime/executor"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api/handlers"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api/handlers/openai"
	coreauth "github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/executor"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/resource"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/httptransport"
)

const issue224Model = "issue224-local-model"

type issue224Transport func(*http.Request) (*http.Response, error)

func (f issue224Transport) RoundTrip(r *http.Request) (*http.Response, error) {
	return f(r)
}

type issue224Clock struct {
	mu      sync.Mutex
	now     time.Time
	waits   []time.Duration
	waiting chan time.Duration
}

func (c *issue224Clock) Now() time.Time {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *issue224Clock) Wait(ctx context.Context, d time.Duration) error {
	c.mu.Lock()
	c.waits = append(c.waits, d)
	c.mu.Unlock()
	if c.waiting != nil {
		c.waiting <- d
		<-ctx.Done()
		return ctx.Err()
	}
	c.advance(d)
	return ctx.Err()
}

func (c *issue224Clock) advance(d time.Duration) {
	c.mu.Lock()
	c.now = c.now.Add(d)
	c.mu.Unlock()
}

type issue224Case struct {
	name         string
	keys         string
	faults       []int
	wantSends    []string
	wantStatus   int
	wantTerminal int
	wantStop     string
	wantWait     time.Duration
	retryAfter   string
	heartbeat    bool
	timeout      bool
	reset        bool
	cancel       bool
	deadline     bool
	disabled     bool
	tool         bool
	concurrent   bool
}

func TestIssue224(t *testing.T) {
	gin.SetMode(gin.TestMode)
	cases := []issue224Case{
		{name: "heartbeat_first_attempt_timeout", keys: "A", wantSends: []string{"A", "A"}, wantStatus: 200, wantWait: 3 * time.Second, heartbeat: true, timeout: true},
		{name: "heartbeat_connection_reset", keys: "A", wantSends: []string{"A", "A"}, wantStatus: 200, wantWait: 3 * time.Second, heartbeat: true, reset: true},
		{name: "heartbeat_switch_after_two_503", keys: "AB", faults: []int{503, 503}, wantSends: []string{"A", "A", "B"}, wantStatus: 200, wantWait: 3 * time.Second, heartbeat: true},
		{name: "retry_after_overrides_cooldown", keys: "A", faults: []int{503}, wantSends: []string{"A", "A"}, wantStatus: 200, wantWait: 5 * time.Second, retryAfter: "5"},
		{name: "long_retry_after_switch", keys: "AB", faults: []int{503}, wantSends: []string{"A", "B"}, wantStatus: 200, retryAfter: "31"},
		{name: "quota_exhaustion_switch", keys: "AB", faults: []int{429}, wantSends: []string{"A", "B"}, wantStatus: 200},
		{name: "all_terminal_quota", keys: "A", faults: []int{429}, wantSends: []string{"A"}, wantStatus: 429, wantTerminal: 429, wantStop: "no_recovery_route"},
		{name: "heartbeat_budget_exhaustion", keys: "A", faults: []int{503, 503}, wantSends: []string{"A", "A"}, wantStatus: 200, wantTerminal: 503, wantStop: "retry_limit", wantWait: 3 * time.Second, heartbeat: true},
		{name: "budget_exhaustion_before_heartbeat", keys: "A", faults: []int{503, 503}, wantSends: []string{"A", "A"}, wantStatus: 503, wantTerminal: 503, wantStop: "retry_limit", wantWait: 3 * time.Second},
		{name: "no_dispatchable_candidates", keys: "AB", disabled: true, wantStatus: 503, wantTerminal: 503, wantStop: "no_available_route"},
		{name: "cooldown_client_cancel", keys: "A", faults: []int{503}, wantSends: []string{"A"}, wantStatus: 200, wantTerminal: 499, wantStop: "canceled", wantWait: 250 * time.Millisecond, heartbeat: true, cancel: true},
		{name: "cooldown_request_deadline", keys: "A", faults: []int{503}, wantSends: []string{"A"}, wantStatus: 200, wantTerminal: 504, wantStop: "deadline_exceeded", wantWait: 250 * time.Millisecond, heartbeat: true, deadline: true},
		{name: "completed_tool_then_disconnect", keys: "AB", wantSends: []string{"A"}, wantStatus: 200, wantStop: "replay_unsafe", tool: true},
		{name: "same_credential_concurrent_slow", keys: "A", wantSends: []string{"A", "A"}, wantStatus: 200, heartbeat: true, concurrent: true},
	}
	for _, mode := range []string{"json", "sse"} {
		t.Run(mode, func(t *testing.T) {
			for _, tc := range cases {
				// The native SSE gate exhausts its sweep. JSON has no
				// recovery route. Both must return the original 429.
				if tc.name == "all_terminal_quota" && mode == "sse" {
					tc.wantStop = "retry_limit"
				}
				if tc.tool && mode != "sse" {
					continue
				}
				t.Run(tc.name, func(t *testing.T) { runIssue224Case(t, tc, mode == "sse") })
			}
		})
	}
}

func runIssue224Case(t *testing.T, tc issue224Case, stream bool) {
	t.Helper()
	ctx, done := context.WithTimeout(t.Context(), 8*time.Second)
	defer done()
	callerCtx, cancelCaller := context.WithCancel(ctx)
	defer cancelCaller()

	var mu sync.Mutex
	var sends []string
	var upstreamActive atomic.Int32
	var transportCalls atomic.Int32
	var transportTimeout atomic.Bool
	var observedDeadline atomic.Bool
	upstreamStarted := make(chan struct{})
	upstreamFirstDone := make(chan struct{})
	gate := make(chan struct{})
	lateRelease := make(chan struct{})
	companionStarted := make(chan struct{})
	companionRelease := make(chan struct{})
	completed := make(chan string, 1)
	clock := &issue224Clock{now: time.Now()}
	if tc.cancel || tc.deadline {
		clock.waiting = make(chan time.Duration, 1)
	}

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := upstreamActive.Add(1)
		if n > 1 && !tc.timeout && !tc.concurrent {
			t.Errorf("unexpected overlapping upstream sends (%d)", n)
		}
		key := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
		mu.Lock()
		sends = append(sends, key)
		index := len(sends) - 1
		mu.Unlock()
		defer func() {
			upstreamActive.Add(-1)
			if index == 0 {
				close(upstreamFirstDone)
			}
		}()
		raw, err := io.ReadAll(r.Body)
		model := ojson.GetBytes(raw, "model").String()
		isStream := ojson.GetBytes(raw, "stream").Bool()
		if err != nil || model != issue224Model || isStream != stream {
			t.Errorf("upstream model or protocol changed: model=%q stream=%t err=%v", model, isStream, err)
		}
		if index == 0 {
			close(upstreamStarted)
			if tc.timeout {
				<-r.Context().Done()
				// Even a canceled upstream can finish locally. Its stale answer
				// must never be delivered after the retry.
				select {
				case <-lateRelease:
				case <-ctx.Done():
					return
				}
				_, _ = io.WriteString(w, `{"choices":[{"message":{"content":"stale"}}]}`)
				return
			}
			if tc.heartbeat {
				select {
				case <-gate:
				case <-r.Context().Done():
					return
				}
			}
			if tc.reset {
				issue224Disconnect(t, w)
				return
			}
			if tc.tool {
				w.Header().Set("Content-Type", "text/event-stream")
				_, _ = io.WriteString(w, `data: {"id":"fixture","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_fixture","type":"function","function":{"name":"lookup","arguments":"{}"}}]},"finish_reason":"tool_calls"}]}`+"\n\n")
				w.(http.Flusher).Flush()
				select {
				case <-gate:
					issue224Disconnect(t, w)
				case <-r.Context().Done():
				}
				return
			}
		}
		if tc.concurrent && index == 1 {
			close(companionStarted)
			select {
			case <-companionRelease:
			case <-r.Context().Done():
				return
			}
		}
		if index < len(tc.faults) {
			status := tc.faults[index]
			w.Header().Set("Content-Type", "application/json")
			if index == 0 && tc.retryAfter != "" {
				w.Header().Set("Retry-After", tc.retryAfter)
			}
			w.WriteHeader(status)
			if status == http.StatusTooManyRequests {
				_, _ = io.WriteString(w, `{"error":{"code":"insufficient_quota","message":"quota exhausted"}}`)
			} else {
				_, _ = io.WriteString(w, `{"error":{"code":"mock_unavailable","message":"temporary upstream error"}}`)
			}
			return
		}
		if stream {
			w.Header().Set("Content-Type", "text/event-stream")
			_, _ = io.WriteString(w, `data: {"id":"fixture","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"fresh"},"finish_reason":"stop"}]}`+"\n\ndata: [DONE]\n\n")
			return
		}
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"id":"fixture","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"fresh"},"finish_reason":"stop"}]}`)
	}))
	defer upstream.Close()
	manager := coreauth.NewManager(nil, &coreauth.FillFirstSelector{}, nil)
	cfg := &config.Config{ProviderTransientRetries: 1, RetryAfterSwitchThreshold: 30}
	cfg.Routing.ProviderScheduling.Mode = "enforce"
	resourceIDs := []string{"fee222e4-6116-4cd5-9578-23265074d937", "cf056933-e88d-49c1-9df7-14569fe56e12"}
	cfg.Routing.ProviderScheduling.Resources = map[string]config.ProviderSchedulingResource{
		resourceIDs[0]: {MaxConcurrent: 1},
		resourceIDs[1]: {MaxConcurrent: 1},
	}
	if tc.concurrent {
		cfg.Routing.ProviderScheduling.Resources[resourceIDs[0]] = config.ProviderSchedulingResource{MaxConcurrent: 2}
	}
	cfg.SDKConfig.NonStreamChatKeepAliveInterval = 1
	cfg.SDKConfig.Streaming.KeepAliveSeconds = 1
	cfg.SDKConfig.Streaming.SendKeepAliveBeforeFT = true
	manager.SetConfig(cfg)
	manager.SetRetryConfig(0, time.Minute, 0)
	manager.SetMinRetryInterval(3 * time.Second)
	manager.SetUpstreamErrorRetryLimit(0)
	manager.SetContinuityClockForTest(clock)
	const provider = "openai-compatibility"
	manager.RegisterExecutor(runtimeexecutor.NewOpenAICompatExecutor(provider, cfg))
	for i, key := range tc.keys {
		id := fmt.Sprintf("%s-%c", t.Name(), key)
		credential := &coreauth.Auth{
			ID: id, Provider: provider, Status: coreauth.StatusActive, Disabled: tc.disabled,
			Attributes:       map[string]string{"api_key": string(key), "base_url": upstream.URL, "priority": fmt.Sprint(10 - i)},
			ResourceIdentity: &resource.Binding{Targets: []resource.Target{{ResourceID: resourceIDs[i]}}},
		}
		if _, err := manager.Register(ctx, credential); err != nil {
			t.Fatal(err)
		}
		registry.GetGlobalRegistry().RegisterClient(id, provider, []*registry.ModelInfo{{ID: issue224Model}})
		t.Cleanup(func() { registry.GetGlobalRegistry().UnregisterClient(id) })
	}
	assertFirstSlot := func(busy bool) {
		view := manager.SchedulingCandidateSnapshot(ctx, []string{provider}, issue224Model, executor.Request{Model: issue224Model}, executor.Options{Stream: stream})
		for _, candidate := range view.Candidates {
			if candidate.ResourceID == resourceIDs[0] {
				if full := slices.Contains(candidate.Reasons, "concurrency_full"); full != busy {
					t.Errorf("route A concurrency_full=%t want %t (%v)", full, busy, candidate.Reasons)
				}
				return
			}
		}
		t.Error("route A missing from capacity snapshot")
	}

	router := gin.New()
	router.Use(func(c *gin.Context) {
		requestCtx := coreauth.WithProviderSchedulingCaller(c.Request.Context(), "issue224-local", "caller")
		if tc.deadline {
			var cancel context.CancelFunc
			requestCtx, cancel = context.WithTimeout(requestCtx, 2*time.Second)
			defer cancel()
		}
		if tc.timeout {
			requestCtx = httptransport.WithDecorator(requestCtx, func(next http.RoundTripper) http.RoundTripper {
				return issue224Transport(func(r *http.Request) (*http.Response, error) {
					if transportCalls.Add(1) != 1 {
						if !transportTimeout.Load() {
							t.Error("retry sent before first transport returned its timeout")
						}
						return next.RoundTrip(r)
					}
					attempt, stop := context.WithCancelCause(r.Context())
					defer stop(nil)
					go func() {
						select {
						case <-gate:
							stop(context.DeadlineExceeded)
						case <-attempt.Done():
						}
					}()
					resp, err := next.RoundTrip(r.WithContext(attempt))
					transportTimeout.Store(errors.Is(err, context.DeadlineExceeded))
					return resp, err
				})
			})
		}
		c.Request = c.Request.WithContext(requestCtx)
		c.Next()
		observedDeadline.Store(errors.Is(requestCtx.Err(), context.DeadlineExceeded))
		if c.Request.Header.Get("X-Issue224-Companion") == "" {
			completed <- c.Writer.Header().Get("X-Request-ID")
		}
	})
	chat := openai.NewOpenAIAPIHandler(handlers.NewBaseAPIHandlers(&cfg.SDKConfig, manager))
	router.POST("/v1/chat/completions", chat.ChatCompletions)
	proxy := httptest.NewServer(router)
	defer proxy.Close()
	raw := fmt.Sprintf(`{"model":%q,"stream":%t,"messages":[{"role":"user","content":"synthetic"}]`, issue224Model, stream)
	if tc.tool {
		raw += `,"tools":[{"type":"function","function":{"name":"lookup","parameters":{"type":"object"}}}]`
	}
	req, err := http.NewRequestWithContext(callerCtx, http.MethodPost, proxy.URL+"/v1/chat/completions", strings.NewReader(raw+"}"))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := proxy.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()

	traceID := resp.Header.Get("X-Request-ID")
	if resp.StatusCode != tc.wantStatus {
		t.Errorf("HTTP status=%d want=%d", resp.StatusCode, tc.wantStatus)
	}
	reader := bufio.NewReader(resp.Body)
	if tc.heartbeat {
		line, readErr := reader.ReadString('\n')
		want := "\n"
		if stream {
			want = ": keep-alive\n"
		}
		if readErr != nil || line != want {
			t.Errorf("first body line=%q err=%v, want heartbeat %q", line, readErr, want)
		}
		select {
		case <-upstreamStarted:
		case <-ctx.Done():
			t.Fatal("mock upstream never received initial attempt")
		}
		assertFirstSlot(!tc.concurrent)
		if tc.concurrent {
			issue224Companion(t, ctx, proxy, raw+"}", stream, companionStarted, companionRelease, func() {
				assertFirstSlot(true)
				if n := upstreamActive.Load(); n != 2 {
					t.Errorf("concurrent upstream handlers=%d want 2", n)
				}
			}, manager)
			assertFirstSlot(false)
		}
		close(gate)
	}
	if tc.tool {
		line, readErr := reader.ReadString('\n')
		if readErr != nil || !strings.Contains(line, "call_fixture") {
			t.Errorf("tool call must reach the client before disconnect: %q, %v", line, readErr)
		}
		close(gate)
	}
	if tc.cancel || tc.deadline {
		select {
		case delay := <-clock.waiting:
			if delay != 3*time.Second {
				t.Errorf("same-credential delay=%s want 3s", delay)
			}
			assertFirstSlot(false)
			clock.advance(tc.wantWait)
			if tc.cancel {
				cancelCaller()
			}
		case <-ctx.Done():
			t.Fatal("request never entered same-credential cooldown")
		}
	}
	body, readErr := io.ReadAll(reader)
	if tc.timeout {
		close(lateRelease)
	}
	switch {
	case tc.cancel:
		if !errors.Is(readErr, context.Canceled) {
			t.Errorf("client cancellation read error=%v want context.Canceled", readErr)
		}
	case readErr != nil:
		t.Errorf("client read error=%v", readErr)
	case tc.deadline || tc.tool || tc.wantTerminal != 0:
		if !strings.Contains(string(body), `"error"`) || strings.Contains(string(body), "fresh") {
			t.Errorf("expected final error without success response, got %s", body)
		}
		if !stream && tc.heartbeat && ojson.GetBytes(body, "error.http_status").Int() != int64(tc.wantTerminal) {
			t.Errorf("invalid status in JSON error after HTTP 200: %s", body)
		}
	case stream:
		if strings.Count(string(body), `"content":"fresh"`) != 1 ||
			strings.Count(string(body), "data: [DONE]") != 1 || strings.Contains(string(body), `"error"`) || strings.Contains(string(body), "stale") {
			t.Errorf("expected one SSE success, got %s", body)
		}
	default:
		if !ojson.ValidBytes(body) || ojson.GetBytes(body, "choices.0.message.content").String() != "fresh" || ojson.GetBytes(body, "error").Exists() {
			t.Errorf("expected one complete successful JSON document, got %s", body)
		}
	}
	select {
	case handlerID := <-completed:
		if traceID == "" || handlerID != traceID {
			t.Errorf("correlation ID at first write=%q handler=%q", traceID, handlerID)
		}
	case <-ctx.Done():
		t.Fatal("handler did not return promptly")
	}
	if tc.deadline && !observedDeadline.Load() {
		t.Error("whole-request deadline did not fire")
	}
	if tc.timeout && !transportTimeout.Load() {
		t.Error("transport did not observe scoped deadline")
	}
	if len(tc.wantSends) > 0 {
		select {
		case <-upstreamFirstDone:
		case <-ctx.Done():
			t.Fatal("first upstream attempt did not release")
		}
	}
	mu.Lock()
	gotSends := slices.Clone(sends)
	mu.Unlock()
	if !slices.Equal(gotSends, tc.wantSends) {
		t.Errorf("actual upstream sends=%v want=%v", gotSends, tc.wantSends)
	}
	if n := upstreamActive.Load(); n != 0 {
		t.Errorf("mock handlers still active=%d", n)
	}
	if n := manager.InFlightSnapshot().InFlight; n != 0 {
		t.Errorf("Core execution tracker still active=%d", n)
	}
	assertFirstSlot(false)
	clock.mu.Lock()
	gotWaits := slices.Clone(clock.waits)
	clock.mu.Unlock()
	trace, ok := manager.RoutingTrace(traceID)
	if !ok {
		t.Errorf("routing trace missing")
	} else {
		wantTraceSends := len(gotSends)
		if tc.concurrent {
			wantTraceSends--
		}
		if trace.Mode != "enforce" || trace.SendCount != wantTraceSends {
			t.Errorf("routing trace mode=%q send_count=%d, want enforce and %d", trace.Mode, trace.SendCount, wantTraceSends)
		}
		if tc.wantTerminal != 0 && (trace.Terminal == nil || trace.Terminal.Status != tc.wantTerminal) {
			t.Errorf("logical terminal=%+v want status %d", trace.Terminal, tc.wantTerminal)
		}
		waitMin := tc.wantWait
		if tc.retryAfter != "" && tc.wantWait > 0 {
			// The HTTP adapter may deduct wall time spent interpreting the
			// upstream response before handing the remaining wait to the clock.
			waitMin -= 100 * time.Millisecond
		}
		if trace.RetryStopReason != tc.wantStop || trace.WaitMS < waitMin.Milliseconds() || trace.WaitMS > tc.wantWait.Milliseconds() {
			t.Errorf("routing stop=%q wait_ms=%d, want stop=%q wait_ms=%d", trace.RetryStopReason, trace.WaitMS, tc.wantStop, tc.wantWait.Milliseconds())
		}
	}
	t.Logf("mock_sends=%v cooldown_waits=%v send_count=%d wait_ms=%d retry_stop_reason=%q terminal=%+v http_status=%d upstream_active=%d core_active=%d",
		gotSends, gotWaits, trace.SendCount, trace.WaitMS, trace.RetryStopReason, trace.Terminal, resp.StatusCode, upstreamActive.Load(), manager.InFlightSnapshot().InFlight)
}

func issue224Companion(t *testing.T, ctx context.Context, proxy *httptest.Server, raw string, stream bool, started <-chan struct{}, release chan<- struct{}, overlap func(), manager *coreauth.Manager) {
	t.Helper()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, proxy.URL+"/v1/chat/completions", strings.NewReader(raw))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("X-Issue224-Companion", "1")
	type outcome struct {
		id     string
		status int
		body   []byte
		err    error
	}
	received := make(chan outcome, 1)
	go func() {
		resp, err := proxy.Client().Do(req)
		if err != nil {
			received <- outcome{err: err}
			return
		}
		defer resp.Body.Close()
		body, readErr := io.ReadAll(resp.Body)
		received <- outcome{id: resp.Header.Get("X-Request-ID"), status: resp.StatusCode, body: body, err: readErr}
	}()
	select {
	case <-started:
		overlap()
		close(release)
	case early := <-received:
		t.Fatalf("request on the same credential did not overlap: status=%d body=%s err=%v", early.status, early.body, early.err)
	case <-ctx.Done():
		t.Fatal("request on the same credential never reached upstream")
	}
	select {
	case result := <-received:
		want := `"content":"fresh"`
		if result.err != nil || result.status != http.StatusOK || strings.Count(string(result.body), want) != 1 ||
			stream && strings.Count(string(result.body), "data: [DONE]") != 1 {
			t.Errorf("concurrent request did not complete independently: status=%d body=%s err=%v", result.status, result.body, result.err)
		}
		trace, ok := manager.RoutingTrace(result.id)
		if !ok || trace.SendCount != 1 || trace.WaitMS != 0 || trace.RetryStopReason != "" || trace.Terminal == nil || trace.Terminal.Status != 200 {
			t.Errorf("companion trace: found=%t sends=%d wait_ms=%d stop=%q terminal=%+v", ok, trace.SendCount, trace.WaitMS, trace.RetryStopReason, trace.Terminal)
		}
		t.Logf("companion send_count=%d wait_ms=%d retry_stop_reason=%q terminal=%+v http_status=%d, first request still held",
			trace.SendCount, trace.WaitMS, trace.RetryStopReason, trace.Terminal, result.status)
	case <-ctx.Done():
		t.Fatal("concurrent request did not finish before primary response was released")
	}
}

func issue224Disconnect(t *testing.T, w http.ResponseWriter) {
	t.Helper()
	conn, _, err := http.NewResponseController(w).Hijack()
	if err != nil {
		t.Errorf("mock upstream disconnect: %v", err)
		return
	}
	_ = conn.Close()
}
