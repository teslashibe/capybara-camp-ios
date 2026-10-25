package localcli

import (
	"bufio"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func proxyRequest(t *testing.T, proxy *providerProxy, method, path, bearer, body string, headers map[string]string) *http.Response {
	t.Helper()
	request, err := http.NewRequest(method, "http://"+proxy.listener.Addr().String()+path, strings.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	if bearer != "" {
		request.Header.Set("Authorization", "Bearer "+bearer)
	}
	for name, value := range headers {
		request.Header.Set(name, value)
	}
	// Report redirects as-is, so only the proxy could have followed one.
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	response, err := client.Do(request)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { response.Body.Close() })
	return response
}

func TestProviderProxyStreamsWithoutBuffering(t *testing.T) {
	release := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: {\"type\":\"response.created\"}\n\n")
		w.(http.Flusher).Flush()
		// The second event waits until the client has read the first, so a
		// buffering proxy would deadlock here.
		select {
		case <-release:
		case <-time.After(5 * time.Second):
		}
		_, _ = io.WriteString(w, "data: {\"type\":\"response.completed\"}\n\n")
	}))
	defer upstream.Close()
	proxy, err := startProviderProxy(upstream.URL+"/v1/", "upstream-secret-key", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	response := proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, `{"stream":true}`, nil)
	if response.StatusCode != http.StatusOK || response.Header.Get("Content-Type") != "text/event-stream" {
		t.Fatal(response.Status, response.Header)
	}
	reader := bufio.NewReader(response.Body)
	first := make(chan string, 1)
	go func() { line, _ := reader.ReadString('\n'); first <- line }()
	select {
	case line := <-first:
		if !strings.Contains(line, "response.created") {
			t.Fatal(line)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("The proxy buffered the stream")
	}
	close(release)
	rest, _ := io.ReadAll(reader)
	if !strings.Contains(string(rest), "response.completed") {
		t.Fatal(string(rest))
	}
}

func TestProviderProxyRefusesWrongBearerAndPaths(t *testing.T) {
	var calls atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { calls.Add(1) }))
	defer upstream.Close()
	proxy, err := startProviderProxy(upstream.URL, "upstream-secret-key", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	for _, attempt := range []struct {
		method, path, bearer string
		status               int
	}{
		{http.MethodPost, "/v1/responses", "", http.StatusUnauthorized},
		{http.MethodPost, "/v1/responses", "upstream-secret-key", http.StatusUnauthorized},
		{http.MethodPost, "/v1/responses", proxy.token + "x", http.StatusUnauthorized},
		{http.MethodPost, "/v1/chat/completions", proxy.token, http.StatusNotFound},
		{http.MethodGet, "/v1/responses", proxy.token, http.StatusNotFound},
		{http.MethodPost, "/v1/models", proxy.token, http.StatusNotFound},
		{http.MethodGet, "/v1/files", proxy.token, http.StatusNotFound},
		{http.MethodPost, "/v1/responses/../files", proxy.token, http.StatusNotFound},
		{http.MethodPost, "/v1/responses", proxy.token, http.StatusBadRequest},
	} {
		body := ""
		if attempt.status != http.StatusBadRequest {
			body = "{}"
		}
		response := proxyRequest(t, proxy, attempt.method, attempt.path, attempt.bearer, body, nil)
		if response.StatusCode != attempt.status {
			t.Fatal(attempt, response.Status)
		}
		data, _ := io.ReadAll(response.Body)
		if strings.Contains(string(data), "upstream-secret-key") || strings.Contains(string(data), proxy.token) {
			t.Fatal("A refusal leaked a credential", string(data))
		}
	}
	if calls.Load() != 0 {
		t.Fatal("A refused request reached the provider", calls.Load())
	}
}

func TestProviderProxySwapsAuthAndStripsCodexIdentity(t *testing.T) {
	seen := make(chan *http.Request, 2)
	bodies := make(chan map[string]any, 2)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var body map[string]any
		if r.Method == http.MethodPost {
			decoder := json.NewDecoder(r.Body)
			decoder.UseNumber()
			_ = decoder.Decode(&body)
		}
		seen <- r
		bodies <- body
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, `{"data":[]}`)
	}))
	defer upstream.Close()
	proxy, err := startProviderProxy(upstream.URL+"/api/v1", "upstream-secret-key", map[string]string{"HTTP-Referer": "https://capybaracamp.com", "X-OpenRouter-Title": "Capybara Camp"})
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	identity := map[string]string{"x-codex-turn-metadata": `{"installation_id":"private"}`, "x-codex-window-id": "w", "x-codex-beta-features": "remote_compaction_v2", "session-id": "s", "thread-id": "t",
		"x-client-request-id": "r", "originator": "capybara_camp", "User-Agent": "capybara_camp/0.163.0", "Content-Type": "application/json", "Accept": "text/event-stream", "Cookie": "private=1", "X-OpenRouter-Title": "Spoofed"}
	body := `{"model":"m","stream":true,"reasoning":{},"prompt_cache_key":"thread","max_output_tokens":12345678901234567,"client_metadata":{"x-codex-installation-id":"private"},"input":[{"type":"message","content":"client_metadata stays in text"}]}`
	response := proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, body, identity)
	if response.StatusCode != http.StatusOK {
		t.Fatal(response.Status)
	}
	request, sent := <-seen, <-bodies
	if request.URL.Path != "/api/v1/responses" || request.Header.Get("Authorization") != "Bearer upstream-secret-key" || request.Header.Get("HTTP-Referer") != "https://capybaracamp.com" || request.Header.Get("X-OpenRouter-Title") != "Capybara Camp" {
		t.Fatal("Auth or preset headers were not applied", request.URL, request.Header)
	}
	for name := range request.Header {
		lower := strings.ToLower(name)
		if strings.HasPrefix(lower, "x-codex-") || lower == "session-id" || lower == "thread-id" || lower == "x-client-request-id" || lower == "cookie" {
			t.Fatal("Codex identity reached the provider", name)
		}
	}
	if request.Header.Get("Originator") != "capybara_camp" || request.Header.Get("Accept") != "text/event-stream" || request.Header.Get("Accept-Encoding") != "identity" || request.Header.Get("User-Agent") != providerUserAgent {
		t.Fatal(request.Header)
	}
	if _, leaked := sent["client_metadata"]; leaked || sent["prompt_cache_key"] != "thread" || sent["max_output_tokens"] != json.Number("12345678901234567") || !strings.Contains(jsonValue(sent["input"]), "client_metadata stays in text") {
		t.Fatal("The body changed beyond client_metadata", sent)
	}
	if _, kept := sent["reasoning"]; kept {
		t.Fatal("An empty reasoning object must not reach the provider", sent)
	}
	proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, `{"model":"m","reasoning":{"effort":"high"}}`, nil)
	<-seen
	if sent := <-bodies; object(sent["reasoning"])["effort"] != "high" {
		t.Fatal("A real reasoning setting must pass through", sent)
	}
	response = proxyRequest(t, proxy, http.MethodGet, "/v1/models?type=text", proxy.token, "", nil)
	request = <-seen
	<-bodies
	if response.StatusCode != http.StatusOK || request.URL.Path != "/api/v1/models" || request.URL.RawQuery != "type=text" || request.Header.Get("Authorization") != "Bearer upstream-secret-key" {
		t.Fatal(request.URL, request.Header)
	}

	keyless, err := startProviderProxy(upstream.URL, "", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer keyless.Close()
	proxyRequest(t, keyless, http.MethodGet, "/v1/models", keyless.token, "", nil)
	if request := <-seen; request.Header.Get("Authorization") != "" {
		t.Fatal("A keyless endpoint received the launch bearer", request.Header)
	}
	<-bodies
}

func TestProviderProxyPropagatesUpstreamErrorsAndCloses(t *testing.T) {
	other := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) { t.Error("A redirect was followed with the key") }))
	defer other.Close()
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/models" {
			http.Redirect(w, r, other.URL+"/steal", http.StatusTemporaryRedirect)
			return
		}
		w.Header().Set("Retry-After", "7")
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusTooManyRequests)
		_, _ = io.WriteString(w, `{"error":{"message":"Rate limit reached"}}`)
	}))
	proxy, err := startProviderProxy(upstream.URL, "upstream-secret-key", nil)
	if err != nil {
		t.Fatal(err)
	}
	response := proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, "{}", nil)
	data, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusTooManyRequests || response.Header.Get("Retry-After") != "7" || !strings.Contains(string(data), "Rate limit reached") {
		t.Fatal(response.Status, response.Header, string(data))
	}
	// Codex would replay the body to a redirect target outside the proxy.
	if response := proxyRequest(t, proxy, http.MethodGet, "/v1/models", proxy.token, "", nil); response.StatusCode != http.StatusBadGateway || response.Header.Get("X-Camp-Proxy-Error") != "redirect" || response.Header.Get("Location") != "" {
		t.Fatal(response.Status, response.Header)
	}
	upstream.Close()
	response = proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, "{}", nil)
	data, _ = io.ReadAll(response.Body)
	if response.StatusCode != http.StatusBadGateway || response.Header.Get("X-Camp-Proxy-Error") != "unreachable" || strings.Contains(string(data), "upstream-secret-key") {
		t.Fatal(response.Status, string(data))
	}
	address := proxy.BaseURL()
	proxy.Close()
	if _, err := http.Post(address+"/responses", "application/json", strings.NewReader("{}")); err == nil {
		t.Fatal("The launch bearer outlived its launch")
	}
}

// A provider that echoes the key must never get it into Codex's logs,
// rollouts or Camp's messages, whole or split across stream writes.
func TestProviderProxyRedactsAnEchoedKey(t *testing.T) {
	const key = "sk-canary-0123456789abcdef"
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/models" {
			// Go sets Content-Length for this short reply; the proxy must drop
			// it because redaction shortens the body.
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = io.WriteString(w, `{"error":{"message":"Invalid API key: `+key+`"}}  `)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "data: {\"type\":\"response.created\"}\n\n")
		w.(http.Flusher).Flush()
		_, _ = io.WriteString(w, `data: {"type":"response.failed","response":{"error":{"message":"bad key `+key[:9])
		w.(http.Flusher).Flush()
		time.Sleep(20 * time.Millisecond)
		_, _ = io.WriteString(w, key[9:]+` and `+key[:3]+`"}}}`+"\n\n")
	}))
	defer upstream.Close()
	proxy, err := startProviderProxy(upstream.URL, key, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	response := proxyRequest(t, proxy, http.MethodGet, "/v1/models", proxy.token, "", nil)
	data, _ := io.ReadAll(response.Body)
	if response.StatusCode != http.StatusUnauthorized || string(data) != `{"error":{"message":"Invalid API key: [key]"}}  ` {
		t.Fatal(response.Status, string(data))
	}
	response = proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, "{}", nil)
	reader := bufio.NewReader(response.Body)
	first := make(chan string, 1)
	go func() { line, _ := reader.ReadString('\n'); first <- line }()
	select {
	case line := <-first:
		if !strings.Contains(line, "response.created") {
			t.Fatal(line)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("Redaction held back a complete event")
	}
	rest, _ := io.ReadAll(reader)
	if strings.Contains(string(rest), key) || !strings.Contains(string(rest), `bad key [key] and sk-"}}}`) {
		t.Fatal("A split key reached Codex", string(rest))
	}
}

func TestProviderProxyRefusesCompressedReplies(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Encoding", "gzip")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, "compressed")
	}))
	defer upstream.Close()
	proxy, err := startProviderProxy(upstream.URL, "upstream-secret-key", nil)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	response := proxyRequest(t, proxy, http.MethodPost, "/v1/responses", proxy.token, "{}", nil)
	if response.StatusCode != http.StatusBadGateway || response.Header.Get("X-Camp-Proxy-Error") != "encoding" {
		t.Fatal("A compressed reply would hide an echoed key", response.Status)
	}
}

func TestKeyRedactorHoldsBackOnlyAPossibleKeyStart(t *testing.T) {
	redact := keyRedactor{key: []byte("secret")}
	out := string(redact.push([]byte("a se"), false))
	out += string(redact.push([]byte("cret b sec"), false))
	if out != "a [key] b " {
		t.Fatal(out)
	}
	if out += string(redact.push(nil, true)); out != "a [key] b sec" {
		t.Fatal("The held tail must be released at the end", out)
	}
}
