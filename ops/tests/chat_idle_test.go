// Run from CPA-Core-ex with go test -v ../ops/tests/chat_idle_test.go
package idle_test

import (
	"context"
	"github.com/gin-gonic/gin"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api/handlers"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/api/handlers/openai"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/auth"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/cliproxy/executor"
	"github.com/router-for-me/CLIProxyAPI/v8/sdk/config"
	"net/http/httptest"
	"os/exec"
	"testing"
	"time"
)

type slowExecutor struct {
	auth.ProviderExecutor
	canceled chan struct{}
	fail     bool
}

func (*slowExecutor) Identifier() string { return "localmock" }

type rejection struct{}

func (rejection) Error() string   { return "mock invalid request" }
func (rejection) StatusCode() int { return 400 }
func (e *slowExecutor) Execute(ctx context.Context, _ *auth.Auth, _ executor.Request, _ executor.Options) (executor.Response, error) {
	select {
	case <-ctx.Done():
		close(e.canceled)
		return executor.Response{}, ctx.Err()
	case <-time.After(3200 * time.Millisecond):
		if e.fail {
			return executor.Response{}, rejection{}
		}
		return executor.Response{Payload: []byte(`{"choices":[{"message":{"content":"ok"}}]}`)}, nil
	}
}

func (*slowExecutor) ExecuteStream(ctx context.Context, _ *auth.Auth, _ executor.Request, _ executor.Options) (*executor.StreamResult, error) {
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-time.After(3200 * time.Millisecond):
	}
	chunks := make(chan executor.StreamChunk, 1)
	chunks <- executor.StreamChunk{Payload: []byte(`{"choices":[{"index":0,"delta":{"content":"ok"},"finish_reason":"stop"}]}`)}
	close(chunks)
	return &executor.StreamResult{Chunks: chunks}, nil
}

const client = `
import http.client,json,sys,time
from urllib.parse import urlsplit
url=urlsplit(sys.argv[1])
assert url.hostname == "127.0.0.1"
conn=http.client.HTTPConnection(url.hostname,url.port,timeout=2)
start=time.monotonic()
try:
 stream=sys.argv[2]=="stream"
 conn.request("POST","/v1/chat/completions",json.dumps(dict(model="slow-local",stream=stream,messages=[dict(role="user",content="test")])),{"Content-Type":"application/json"})
 res=conn.getresponse()
 headers=time.monotonic()-start
 body=res.read()
 print(res.status,round(headers,2),round(time.monotonic()-start,2),repr(body[:120]))
 if stream:
  assert res.status==200 and body.startswith(b": keep-alive") and body.rstrip().endswith(b"data: [DONE]")
  events=[json.loads(line[6:]) for line in body.splitlines() if line.startswith(b"data: {")]
  assert events[0]["choices"][0]["delta"]["content"]=="ok"
  sys.exit(0)
 assert sys.argv[2]!="timeout" and res.status==200 and body.startswith(b"\n")
 data=json.loads(body)
 if sys.argv[2]=="error": assert "error" in data
 else: assert data["choices"][0]["message"]["content"]=="ok"
except TimeoutError:
 print("idle timeout",round(time.monotonic()-start,2))
 assert sys.argv[2]=="timeout"
finally:
 conn.close()
`

func TestChatIdle(t *testing.T) {
	gin.SetMode(gin.TestMode)
	for _, name := range []string{"timeout", "success", "error", "stream"} {
		t.Run(name, func(t *testing.T) {
			m := auth.NewManager(nil, nil, nil)
			e := &slowExecutor{canceled: make(chan struct{}), fail: name == "error"}
			m.RegisterExecutor(e)
			a := &auth.Auth{ID: "mock", Provider: e.Identifier(), Status: auth.StatusActive}
			if _, err := m.Register(t.Context(), a); err != nil {
				t.Fatal(err)
			}
			reg := cliproxy.GlobalModelRegistry()
			reg.RegisterClient(a.ID, a.Provider, []*cliproxy.ModelInfo{{ID: "slow-local"}})
			defer reg.UnregisterClient(a.ID)
			cfg := &config.SDKConfig{}
			if name == "stream" {
				cfg.Streaming.KeepAliveSeconds = 1
				cfg.Streaming.SendKeepAliveBeforeFT = true
			} else if name != "timeout" {
				cfg.NonStreamChatKeepAliveInterval = 1
			}
			h := openai.NewOpenAIAPIHandler(handlers.NewBaseAPIHandlers(cfg, m))
			r := gin.New()
			r.POST("/v1/chat/completions", h.ChatCompletions)
			s := httptest.NewServer(r)
			defer s.Close()
			ctx, cancel := context.WithTimeout(t.Context(), 8*time.Second)
			defer cancel()
			out, err := exec.CommandContext(ctx, "python", "-I", "-c", client, s.URL, name).CombinedOutput()
			t.Log(string(out))
			if err != nil {
				t.Fatal(err)
			}
			if name == "timeout" {
				select {
				case <-e.canceled:
				case <-time.After(time.Second):
					t.Fatal("caller cancellation did not reach executor")
				}
			}
		})
	}
}
