//go:build windows

// Run from CPA-Core-ex with the locally built DLLs in ../.runtime/issue224:
// go test '-overlay=../ops/tests/issue224-integration.json' ./internal/pluginhost -run '^TestIssue224DLL$' -count=1 -v
// This exercises the real DLL ABI without starting the server or its update jobs.
package pluginhost

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/MoeForge/moego/json"
	"github.com/MoeForge/moego/ojson"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/config"
	"github.com/router-for-me/CLIProxyAPI/v8/internal/logging"
	coreauth "github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
	executor "github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/executor"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/translator"
	"gopkg.in/yaml.v3"
)

const issue224Idle = time.Second

type issue224Attempt struct {
	model, mode       string
	started, returned chan struct{}
	sends             atomic.Int32
}

func TestIssue224DLL(t *testing.T) {
	root, err := filepath.Abs("../../../.runtime/issue224")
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
	var active atomic.Pointer[issue224Attempt]
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet && r.URL.Path == "/v1/models" {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, `{"data":[{"id":"glm-5.4"},{"id":"grok-4.7"},{"id":"qwen-plus"},{"id":"minimax-m4","api":{"messages":{},"chat-completions":{}}}]}`)
			return
		}
		attempt := active.Load()
		if attempt == nil || attempt.sends.Add(1) != 1 {
			t.Error("unexpected extra upstream send")
			http.Error(w, "unexpected", 400)
			return
		}
		defer close(attempt.returned)
		defer r.Body.Close()
		body, _ := io.ReadAll(r.Body)
		isResponses := attempt.model == "grok-4.7"
		isMessages := attempt.model == "minimax-m4"
		path := "/v1/chat/completions"
		if isMessages {
			path = "/v1/messages"
		}
		if isResponses {
			path = "/v1/responses"
		}
		if r.URL.Path != path || r.Method != http.MethodPost || !ojson.GetBytes(body, "stream").Bool() || ojson.GetBytes(body, "model").String() != attempt.model {
			t.Errorf("unexpected wire request: path=%s stream=%v model=%q", r.URL.Path, ojson.GetBytes(body, "stream").Bool(), ojson.GetBytes(body, "model").String())
			http.Error(w, "unexpected", 400)
			return
		}
		if !isResponses && !isMessages && attempt.mode == "aggregate" && !ojson.GetBytes(body, "stream_options.include_usage").Bool() {
			t.Error("aggregate request omitted stream_options.include_usage")
		}
		w.Header().Set("Content-Type", "text/event-stream")
		emit := func(name, data string) {
			if name != "" {
				fmt.Fprintf(w, "event: %s\n", name)
			}
			fmt.Fprintf(w, "data: %s\n\n", data)
			w.(http.Flusher).Flush()
		}
		io.WriteString(w, ": initial\n\n")
		w.(http.Flusher).Flush()
		close(attempt.started)
		if strings.HasSuffix(attempt.mode, "cancel") {
			<-r.Context().Done()
			return
		}
		tick := time.NewTicker(issue224Idle / 4)
		defer tick.Stop()
		heartbeat := strings.HasSuffix(attempt.mode, "heartbeat")
		if isMessages && !heartbeat {
			emit("message_start", `{"type":"message_start","message":{"id":"m","type":"message","model":"minimax-m4","role":"assistant","content":[],"usage":{"input_tokens":3,"output_tokens":0}}}`)
			emit("content_block_start", `{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":""}}`)
		}
		for i := 0; i < 5 || heartbeat; i++ {
			select {
			case <-r.Context().Done():
				return
			case <-tick.C:
			}
			if heartbeat {
				io.WriteString(w, ": keepalive\n\n")
				w.(http.Flusher).Flush()
			} else if isMessages {
				emit("content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"x"}}`)
			} else if isResponses {
				emit("response.reasoning_summary_text.delta", `{"type":"response.reasoning_summary_text.delta","output_index":0,"item_id":"rs","summary_index":0,"delta":"x"}`)
			} else {
				emit("", `{"id":"chatcmpl-local","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"reasoning_content":"x"}}]}`)
			}
		}
		if isMessages {
			emit("content_block_delta", `{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"synthetic"}}`)
			emit("content_block_stop", `{"type":"content_block_stop","index":0}`)
			emit("content_block_start", `{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}`)
			emit("content_block_delta", `{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"local-ok"}}`)
			emit("content_block_stop", `{"type":"content_block_stop","index":1}`)
			emit("message_delta", `{"type":"message_delta","delta":{"stop_reason":"end_turn","stop_sequence":null},"usage":{"output_tokens":6}}`)
			emit("message_stop", `{"type":"message_stop"}`)
		} else if isResponses {
			emit("response.output_text.delta", `{"type":"response.output_text.delta","output_index":1,"item_id":"msg","content_index":0,"delta":"local-ok"}`)
			emit("response.completed", `{"type":"response.completed","response":{"id":"resp-local","model":"grok-4.7","object":"response","status":"completed","output":[{"id":"rs","type":"reasoning","summary":[{"type":"summary_text","text":"xxxxx"}]},{"id":"msg","type":"message","role":"assistant","content":[{"type":"output_text","text":"local-ok"}]}],"usage":{"input_tokens":3,"output_tokens":6,"total_tokens":9,"output_tokens_details":{"reasoning_tokens":5}}}}`)
		} else {
			emit("", `{"id":"chatcmpl-local","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"local-ok"},"finish_reason":"stop"}]}`)
			emit("", `{"id":"chatcmpl-local","object":"chat.completion.chunk","choices":[],"usage":{"prompt_tokens":3,"completion_tokens":6,"total_tokens":9,"completion_tokens_details":{"reasoning_tokens":5}}}`)
			emit("", "[DONE]")
		}
	}))
	defer upstream.Close()
	base := upstream.URL + "/v1"
	cfg := &config.Config{AuthDir: filepath.Join(state, "auth")}
	cfg.Plugins = config.PluginsConfig{Enabled: true, Dir: filepath.Join(state, "plugins"), Configs: map[string]config.PluginInstanceConfig{}}
	for _, dir := range []string{cfg.AuthDir, cfg.Plugins.Dir} {
		if err := os.Mkdir(dir, 0700); err != nil {
			t.Fatal(err)
		}
	}
	for id, src := range map[string]string{"opencode-go": "CPA-OpenCode-ex.dll", "qwen": "CPA-Qwen.dll"} {
		raw, err := os.ReadFile(filepath.Join(root, src))
		if err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(filepath.Join(cfg.Plugins.Dir, id+".dll"), raw, 0600); err != nil {
			t.Fatal(err)
		}
		var item config.PluginInstanceConfig
		text := fmt.Sprintf(`enabled: true
base-url: %s
allow-http: true
model-prefix: {enabled: false}
api-keys: [{value: synthetic-issue224}]
request-timeout: %s
aggregate-chat-models: [glm-5.4, grok-4.7, qwen-plus, minimax-m4]
`, base, issue224Idle)
		if err := yaml.Unmarshal([]byte(text), &item); err != nil {
			t.Fatal(err)
		}
		cfg.Plugins.Configs[id] = item
	}
	h := New()
	defer h.ShutdownAll()
	manager := coreauth.NewManager(nil, nil, nil)
	h.SetAuthManager(manager)
	h.ApplyConfig(t.Context(), cfg)
	h.RegisterExecutors(manager, nil)
	for _, route := range []struct{ provider, model string }{{"opencode-go", "grok-4.7"}, {"opencode-go", "glm-5.4"}, {"qwen", "qwen-plus"}, {"opencode-go", "minimax-m4"}} {
		t.Run(route.provider+"-"+route.model, func(t *testing.T) {
			exec, ok := manager.Executor(route.provider)
			if !ok {
				t.Fatal("missing registered executor")
			}
			auth := &coreauth.Auth{ID: "fixture-" + route.provider, Provider: route.provider, Attributes: map[string]string{"api_key": "synthetic-issue224", "base_url": base}}
			available := h.ModelsForAuthEnsure(t.Context(), auth)
			if available.Err != nil || len(available.Models) == 0 {
				t.Fatalf("local discovery: handled=%v, err=%v", available.Handled, available.Err)
			}
			for _, mode := range []string{"aggregate", "sse", "cancel", "heartbeat", "sse-cancel", "sse-heartbeat"} {
				t.Run(mode, func(t *testing.T) {
					ctx, cancel := context.WithTimeout(t.Context(), 5*issue224Idle)
					defer cancel()
					a := &issue224Attempt{model: route.model, mode: mode, started: make(chan struct{}), returned: make(chan struct{})}
					active.Store(a)
					defer active.Store(nil)
					stream := strings.HasPrefix(mode, "sse")
					if stream {
						ctx = logging.WithChatStreamStart(ctx, time.Now())
					} else {
						ctx = logging.WithChatStart(ctx, time.Now())
					}
					body := []byte(fmt.Sprintf(`{"model":%q,"stream":%t,"messages":[{"role":"user","content":"synthetic"}]}`, route.model, stream))
					req := executor.Request{Model: route.model, Payload: body, Format: translator.FormatOpenAI}
					opts := executor.Options{Stream: stream, SourceFormat: translator.FormatOpenAI, OriginalRequest: body}
					if strings.HasSuffix(mode, "cancel") {
						go func() {
							select {
							case <-ctx.Done():
							case <-a.started:
								cancel()
							}
						}()
					}
					start := time.Now()
					var result []byte
					var err error
					if stream {
						var s *executor.StreamResult
						s, err = exec.ExecuteStream(ctx, auth, req, opts)
						if err == nil {
							for chunk := range s.Chunks {
								if chunk.Err != nil {
									err = chunk.Err
									break
								}
								result = append(result, chunk.Payload...)
							}
						}
					} else {
						var response executor.Response
						response, err = exec.Execute(ctx, auth, req, opts)
						result = response.Payload
					}
					elapsed := time.Since(start)
					if a.sends.Load() != 1 {
						t.Fatalf("send_count=%d, err=%v", a.sends.Load(), err)
					}
					select {
					case <-a.returned:
					case <-time.After(2 * time.Second):
						t.Fatal("mock upstream request still active")
					}
					h.httpStreams.mu.Lock()
					streams := len(h.httpStreams.streams)
					h.httpStreams.mu.Unlock()
					h.httpOperations.mu.Lock()
					ops := len(h.httpOperations.operations)
					h.httpOperations.mu.Unlock()
					status := 0
					var coded interface{ StatusCode() int }
					if errors.As(err, &coded) {
						status = coded.StatusCode()
					}
					t.Logf("send_count=%d elapsed_ms=%d streams=%d operations=%d error_status=%d error=%v", a.sends.Load(), elapsed.Milliseconds(), streams, ops, status, err)
					if streams != 0 || ops != 0 {
						t.Error("HTTP resources retained")
					}
					switch mode {
					case "cancel", "sse-cancel":
						if (!stream && err == nil) || !errors.Is(ctx.Err(), context.Canceled) || elapsed >= issue224Idle {
							t.Error("caller cancellation did not stop promptly")
						}
					case "heartbeat", "sse-heartbeat":
						if err == nil || ctx.Err() != nil || elapsed > 3*issue224Idle {
							t.Error("heartbeat incorrectly extended attempt")
						}
						if status != http.StatusGatewayTimeout {
							t.Errorf("unexpected idle timeout status %d", status)
						}
					default:
						if err != nil || elapsed <= issue224Idle || !bytes.Contains(result, []byte("local-ok")) {
							t.Fatalf("missing successful result after sliding idle window, err=%v", err)
						}
						if stream {
							if !strings.Contains(string(result), "chat.completion.chunk") {
								t.Error("missing chat stream chunks")
							}
						} else if !json.Valid(result) || ojson.GetBytes(result, "choices.0.message.content").String() != "local-ok" || ojson.GetBytes(result, "usage.total_tokens").Int() != 9 || ojson.GetBytes(result, "choices.0.finish_reason").String() != "stop" {
							t.Errorf("aggregate output mismatch: %s", result)
						}
					}
				})
			}
		})
	}
}
