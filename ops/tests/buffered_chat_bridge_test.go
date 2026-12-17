// Overlay this file into CPA-Core-ex/internal/pluginhost for access to the real bridge.
package pluginhost

import (
	"bytes"
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/router-for-me/CLIProxyAPI/v8/sdk/pluginapi"
)

func TestBufferedChatBridge(t *testing.T) {
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	ready := make(chan struct{}, 2)
	release := make(chan struct{})
	const data = `{"choices":[]}`
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/slow" {
			w.Header().Set("Content-Type", "application/json")
			io.WriteString(w, "\n")
			w.(http.Flusher).Flush()
			ready <- struct{}{}
			select {
			case <-release:
			case <-r.Context().Done():
				return
			}
		}
		io.WriteString(w, data)
	}))
	defer upstream.Close()
	defer cancel()
	bridge := New().newHTTPClientWithProxy(nil, "direct")
	req := pluginapi.HTTPRequest{Method: http.MethodPost, URL: upstream.URL + "/slow", Body: []byte(`{"stream":false}`)}
	type result struct {
		resp pluginapi.HTTPResponse
		err  error
	}
	done := make(chan result, 1)
	go func() {
		resp, err := bridge.Do(ctx, req)
		done <- result{resp, err}
	}()
	directReq, err := http.NewRequestWithContext(ctx, http.MethodPost, req.URL, bytes.NewReader(req.Body))
	if err != nil {
		t.Fatal(err)
	}
	direct, err := upstream.Client().Do(directReq)
	if err != nil {
		t.Fatal(err)
	}
	defer direct.Body.Close()
	for range 2 {
		select {
		case <-ready:
		case <-ctx.Done():
			t.Fatal("requests did not overlap")
		}
	}
	var b [1]byte
	if _, err := io.ReadFull(direct.Body, b[:]); err != nil || b[0] != '\n' {
		t.Fatal("direct read", err)
	}
	fast, err := bridge.Do(ctx, pluginapi.HTTPRequest{Method: http.MethodPost, URL: upstream.URL + "/fast"})
	if err != nil || string(fast.Body) != data {
		t.Fatal("concurrent request blocked", err)
	}
	select {
	case <-done:
		t.Fatal("bridge returned before body completion")
	default:
	}
	t.Log("direct received whitespace and concurrent request completed while buffered Do was pending")
	close(release)
	rest, err := io.ReadAll(direct.Body)
	if err != nil || string(rest) != data {
		t.Fatal("direct response", err)
	}
	select {
	case got := <-done:
		if got.err != nil || string(got.resp.Body) != "\n"+data {
			t.Fatal("bridge response", got.err)
		}
	case <-ctx.Done():
		t.Fatal("bridge stalled after upstream completion")
	}
}
