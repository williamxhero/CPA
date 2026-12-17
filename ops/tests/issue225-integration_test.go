//go:build windows

// From CPA-Core-ex, with new DLLs in ../.runtime/issue225:
// go test '-overlay=../ops/tests/issue225-integration.json' ./internal/pluginhost -run '^TestIssue225DLL$' -count=1 -v
package pluginhost

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/MoeForge/moego/ojson"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/logging"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/registry"
	coreauth "github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/executor"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/internalstream"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/translator"
	"gopkg.in/yaml.v3"
)

func TestIssue225DLL(t *testing.T) {
	root, err := filepath.Abs("../../../.runtime/issue225")
	if err != nil {
		t.Fatal(err)
	}
	work := filepath.Join(root, "integration")
	if err := os.MkdirAll(work, 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("TEMP", work)
	t.Setenv("TMP", work)
	t.Setenv("HTTP_PROXY", "http://127.0.0.1:1")
	t.Setenv("HTTPS_PROXY", "http://127.0.0.1:1")
	t.Setenv("NO_PROXY", "127.0.0.1")
	state, err := os.MkdirTemp(work, "run-")
	if err != nil {
		t.Fatal(err)
	}
	t.Chdir(state)
	type wire struct {
		model, path string
		stream      bool
	}
	var mu sync.Mutex
	var sends []wire
	var fault string
	up := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/v1/models" {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"data":[{"id":"glm-fixture225"},{"id":"grok-fixture225"},{"id":"qwen-fixture225"},{"id":"minimax-fixture225","api":{"messages":{}}}]}`)
			return
		}
		raw, _ := io.ReadAll(r.Body)
		model := ojson.GetBytes(raw, "model").String()
		stream := ojson.GetBytes(raw, "stream").Bool()
		mu.Lock()
		sends = append(sends, wire{model, r.URL.Path, stream})
		reject := fault
		mu.Unlock()
		if reject != "" && (stream || reject == "stream_options.include_usage") {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusBadRequest)
			io.WriteString(w, `{"error":{"type":"invalid_request_error","code":"unsupported_parameter",`)
			w.(http.Flusher).Flush()
			fmt.Fprintf(w, `"param":%q,"message":"unavailable"}}`, reject)
			return
		}
		const chat = `{"id":"chat-local","object":"chat.completion","choices":[{"index":0,"message":{"role":"assistant","content":"ok"},"finish_reason":"stop"}],"usage":{"prompt_tokens":2,"completion_tokens":3,"total_tokens":5}}`
		const response = `{"id":"resp-local","object":"response","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"ok"}]}],"usage":{"input_tokens":2,"output_tokens":3,"total_tokens":5}}`
		const message = `{"id":"msg-local","role":"assistant","type":"message","content":[{"type":"text","text":"ok"}],"stop_reason":"end_turn","usage":{"input_tokens":2,"output_tokens":3}}`
		if !stream {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, map[string]string{"/v1/chat/completions": chat, "/v1/responses": response, "/v1/messages": message}[r.URL.Path])
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		emit := func(data string) { fmt.Fprintf(w, "data: %s\n\n", data) }
		switch r.URL.Path {
		case "/v1/chat/completions":
			if !ojson.GetBytes(raw, "stream_options.include_usage").Bool() {
				t.Error("missing include_usage")
			}
			emit(`{"id":"chat-local","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}`)
			emit(`{"choices":[],"usage":{"prompt_tokens":2,"completion_tokens":3,"total_tokens":5}}`)
			emit("[DONE]")
		case "/v1/responses":
			emit(`{"type":"response.completed","response":` + response + "}")
		case "/v1/messages":
			emit(`{"type":"message_start","message":{"id":"msg-local","type":"message","role":"assistant","content":[],"usage":{"input_tokens":2}}}`)
			emit(`{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}`)
			emit(`{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}`)
			emit(`{"type":"content_block_stop","index":0}`)
			emit(`{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":3}}`)
			emit(`{"type":"message_stop"}`)
		default:
			t.Errorf("unexpected path %s", r.URL.Path)
		}
	}))
	defer up.Close()
	base := up.URL + "/v1"
	cfg := &config.Config{AuthDir: filepath.Join(state, "auth"), ProviderTransientRetries: 1}
	cfg.Plugins = config.PluginsConfig{Enabled: true, Dir: filepath.Join(state, "plugins"), Configs: map[string]config.PluginInstanceConfig{}}
	for _, dir := range []string{cfg.AuthDir, cfg.Plugins.Dir} {
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	for id, src := range map[string]string{"opencode-go": "CPA-OpenCode-ex.dll", "qwen": "CPA-Qwen.dll"} {
		body, err := os.ReadFile(filepath.Join(root, src))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(cfg.Plugins.Dir, id+".dll"), body, 0600); err != nil {
			t.Fatal(err)
		}
		var item config.PluginInstanceConfig
		if err := yaml.Unmarshal([]byte(fmt.Sprintf(`enabled: true
base-url: %s
allow-http: true
model-prefix: {enabled: false}
api-keys: [{value: local-fixture-225}]
request-timeout: 2s
`, base)), &item); err != nil {
			t.Fatal(err)
		}
		cfg.Plugins.Configs[id] = item
	}
	h := New()
	defer h.ShutdownAll()
	manager := coreauth.NewManager(nil, &coreauth.FillFirstSelector{}, nil)
	manager.SetConfig(cfg)
	manager.SetRetryConfig(0, 0, 0)
	manager.SetMinRetryInterval(0)
	h.SetAuthManager(manager)
	h.ApplyConfig(t.Context(), cfg)
	h.RegisterExecutors(manager, nil)
	for _, route := range []struct{ provider, model, path string }{
		{"opencode-go", "grok-fixture225", "/v1/responses"},
		{"opencode-go", "glm-fixture225", "/v1/chat/completions"},
		{"opencode-go", "minimax-fixture225", "/v1/messages"},
		{"qwen", "qwen-fixture225", "/v1/chat/completions"},
	} {
		t.Run(route.model, func(t *testing.T) {
			auth := &coreauth.Auth{ID: route.model, Provider: route.provider, Status: coreauth.StatusActive, Attributes: map[string]string{"base_url": base, "api_key": "local-fixture-225"}}
			available := h.ModelsForAuthEnsure(t.Context(), auth)
			if available.Err != nil || len(available.Models) == 0 {
				t.Fatalf("local discovery: %v", available.Err)
			}
			if _, err := manager.Register(t.Context(), auth); err != nil {
				t.Fatal(err)
			}
			registry.GetGlobalRegistry().RegisterClient(auth.ID, route.provider, []*registry.ModelInfo{{ID: route.model}})
			defer registry.GetGlobalRegistry().UnregisterClient(auth.ID)
			for _, tc := range []struct {
				name, reject string
				want         []bool
			}{
				{"auto", "", []bool{true}}, {"off", "", []bool{false}}, {"model_exclusion", "", []bool{false}},
				{"caller_stream_options", "", []bool{false}},
				{"caller_options_rejected", "stream_options.include_usage", []bool{false}},
				{"ambiguous", "other", []bool{true}},
				{"verified", "stream", []bool{true, false}}, {"cached", "", []bool{false}}, {"cleared", "", []bool{true}},
			} {
				t.Run(tc.name, func(t *testing.T) {
					mu.Lock()
					sends, fault = nil, tc.reject
					mu.Unlock()
					next := *cfg
					switch tc.name {
					case "off":
						next.InternalStreaming.Mode = "off"
					case "model_exclusion":
						next.InternalStreaming.Providers = map[string]internalstream.Provider{route.provider: {ExcludeModels: []string{route.model}}}
					case "cleared":
						if err := internalstream.Clear(cfg.AuthDir, ""); err != nil {
							t.Fatal(err)
						}
					}
					manager.SetConfig(&next)
					ctx, cancel := context.WithTimeout(coreauth.WithRequestBudget(t.Context()), 5*time.Second)
					defer cancel()
					ctx = logging.WithChatStart(ctx, time.Now())
					doc := ojson.NewDocString(`{"messages":[{"role":"user","content":"local"}]}`)
					_ = doc.Set("model", route.model)
					if tc.name == "caller_stream_options" {
						_ = doc.Set("stream_options.include_usage", true)
					} else if tc.name == "caller_options_rejected" {
						_ = doc.Set("stream_options.include_usage", false)
					}
					body := doc.Bytes()
					resp, err := manager.Execute(ctx, []string{route.provider}, executor.Request{Model: route.model, Payload: body, Format: translator.FormatOpenAI}, executor.Options{SourceFormat: translator.FormatOpenAI, OriginalRequest: body, Metadata: map[string]any{executor.PinnedAuthMetadataKey: auth.ID}})
					mu.Lock()
					got := slices.Clone(sends)
					mu.Unlock()
					budget, _ := coreauth.RequestBudgetSnapshotFromContext(ctx)
					t.Logf("wire=%v send_count=%d wait_ms=%d stop=%q err=%v", got, budget.Attempts, (budget.SameCredentialWait + budget.ActiveWait).Milliseconds(), budget.RetryStopReason, err)
					if len(got) != len(tc.want) || budget.Attempts != len(tc.want) {
						t.Fatalf("send count mismatch, want %v", tc.want)
					}
					for i, v := range tc.want {
						if got[i] != (wire{route.model, route.path, v}) {
							t.Fatalf("unexpected send %v, expected stream=%t", got[i], v)
						}
					}
					if tc.name == "ambiguous" || tc.name == "caller_options_rejected" {
						if err == nil {
							t.Fatal("swallowed rejection")
						}
						if entries, _, _ := internalstream.Snapshot(cfg.AuthDir); len(entries) != 0 {
							t.Fatalf("unrelated rejection contaminated compatibility cache: %+v", entries)
						}
					} else if err != nil || !json.Valid(resp.Payload) || ojson.GetBytes(resp.Payload, "choices.0.message.content").String() != "ok" || ojson.GetBytes(resp.Payload, "usage.total_tokens").Int() != 5 || ojson.GetBytes(resp.Payload, "choices.0.finish_reason").String() != "stop" {
						t.Errorf("unexpected response: %s %v", resp.Payload, err)
					}
					h.httpStreams.mu.Lock()
					open := len(h.httpStreams.streams)
					h.httpStreams.mu.Unlock()
					h.httpOperations.mu.Lock()
					open += len(h.httpOperations.operations)
					h.httpOperations.mu.Unlock()
					if open != 0 || manager.InFlightSnapshot().InFlight != 0 {
						t.Error("attempt resources retained")
					}
				})
			}
		})
	}
}
