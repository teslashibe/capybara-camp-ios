package localcli

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"strings"
	"time"
)

// providerProxy holds a provider key for one Codex launch. Codex gets only a
// loopback URL and a random bearer that dies with the launch, so the key never
// enters an environment that model-run commands can read through
// KERN_PROCARGS2. The proxy also keeps Codex's installation and session
// identifiers away from the provider.
type providerProxy struct {
	server   *http.Server
	listener net.Listener
	client   *http.Client
	token    string
	upstream string
	key      string
	headers  map[string]string
}

const maxProviderRequest = 64 << 20

// The only request headers that leave this Mac besides Camp's own. Codex adds
// x-codex-* installation, window and turn metadata, session-id, thread-id and
// request ids, and its User-Agent names the macOS version; none of them are
// forwarded.
var providerRequestHeaders = []string{"Accept", "Content-Type", "Originator"}

const providerUserAgent = "capybara_camp"

// Content-Length goes too: redacting an echoed key changes the body length.
var hopHeaders = map[string]bool{"Connection": true, "Keep-Alive": true, "Proxy-Authenticate": true, "Proxy-Authorization": true, "Te": true, "Trailer": true, "Transfer-Encoding": true, "Upgrade": true, "Set-Cookie": true, "Content-Length": true}

func startProviderProxy(baseURL, key string, headers map[string]string) (*providerProxy, error) {
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, errors.New("Camp couldn't open its local provider connection")
	}
	secret := make([]byte, 32)
	if _, err := rand.Read(secret); err != nil {
		_ = listener.Close()
		return nil, errors.New("Camp couldn't open its local provider connection")
	}
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.ResponseHeaderTimeout = 10 * time.Minute
	transport.DisableCompression = true
	p := &providerProxy{listener: listener, token: hex.EncodeToString(secret), upstream: strings.TrimRight(baseURL, "/"), key: key, headers: headers,
		// Never follow a redirect with the key attached.
		client: &http.Client{Transport: transport, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}
	p.server = &http.Server{Handler: p, ReadHeaderTimeout: 10 * time.Second, ErrorLog: log.New(io.Discard, "", 0)}
	go func() { _ = p.server.Serve(listener) }()
	return p, nil
}

func (p *providerProxy) BaseURL() string { return "http://" + p.listener.Addr().String() + "/v1" }

// Close ends every stream and makes the launch's bearer worthless.
func (p *providerProxy) Close() {
	if p == nil {
		return
	}
	_ = p.server.Close()
	p.client.CloseIdleConnections()
}

func proxyFailure(w http.ResponseWriter, status int, code, message string) {
	w.Header().Set("Content-Type", "application/json")
	w.Header().Set("X-Camp-Proxy-Error", code)
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]any{"error": map[string]string{"type": "camp_proxy", "code": code, "message": message}})
}

func (p *providerProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	presented, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
	if !ok || subtle.ConstantTimeCompare([]byte(presented), []byte(p.token)) != 1 {
		proxyFailure(w, http.StatusUnauthorized, "bearer", "Camp's provider connection refused this request")
		return
	}
	var target string
	var body io.Reader
	switch {
	case r.Method == http.MethodPost && r.URL.Path == "/v1/responses":
		target = "/responses"
		data, err := io.ReadAll(io.LimitReader(r.Body, maxProviderRequest+1))
		if err != nil || len(data) > maxProviderRequest {
			proxyFailure(w, http.StatusRequestEntityTooLarge, "size", "The request is larger than Camp forwards")
			return
		}
		var fields map[string]json.RawMessage
		if json.Unmarshal(data, &fields) != nil || fields == nil {
			proxyFailure(w, http.StatusBadRequest, "body", "The request body is not a JSON object")
			return
		}
		// client_metadata repeats the installation, session and turn ids.
		delete(fields, "client_metadata")
		// Codex sends "reasoning":{} for models without effort levels, and
		// Hugging Face turns that into a default effort some models reject.
		if bytes.Equal(bytes.TrimSpace(fields["reasoning"]), []byte("{}")) {
			delete(fields, "reasoning")
		}
		data, _ = json.Marshal(fields)
		body = bytes.NewReader(data)
	case r.Method == http.MethodGet && r.URL.Path == "/v1/models":
		target = "/models"
	default:
		proxyFailure(w, http.StatusNotFound, "path", "Camp only forwards Responses and model list requests")
		return
	}
	address := p.upstream + target
	if r.URL.RawQuery != "" {
		address += "?" + r.URL.RawQuery
	}
	request, err := http.NewRequestWithContext(r.Context(), r.Method, address, body)
	if err != nil {
		proxyFailure(w, http.StatusBadGateway, "unreachable", "Camp couldn't reach the provider endpoint")
		return
	}
	for _, name := range providerRequestHeaders {
		if value := r.Header.Get(name); value != "" {
			request.Header.Set(name, value)
		}
	}
	for name, value := range p.headers {
		request.Header.Set(name, value)
	}
	request.Header.Set("User-Agent", providerUserAgent)
	if p.key != "" {
		request.Header.Set("Authorization", "Bearer "+p.key)
	}
	// Compressed SSE would be buffered by the decoder; ask for plain bytes.
	request.Header.Set("Accept-Encoding", "identity")
	response, err := p.client.Do(request)
	if err != nil {
		if r.Context().Err() == nil {
			proxyFailure(w, http.StatusBadGateway, "unreachable", "Camp couldn't reach the provider endpoint")
		}
		return
	}
	defer response.Body.Close()
	// Codex would replay the request to a redirect target itself, outside the
	// proxy, so a redirect ends the request here.
	if response.StatusCode >= 300 && response.StatusCode < 400 {
		proxyFailure(w, http.StatusBadGateway, "redirect", "The provider redirected the request, and Camp doesn't follow redirects")
		return
	}
	// A compressed body would hide an echoed key from the redactor.
	if encoding := response.Header.Get("Content-Encoding"); encoding != "" && !strings.EqualFold(encoding, "identity") {
		proxyFailure(w, http.StatusBadGateway, "encoding", "The provider sent a compressed reply after Camp asked for plain bytes")
		return
	}
	for name, values := range response.Header {
		if !hopHeaders[http.CanonicalHeaderKey(name)] {
			w.Header()[name] = values
		}
	}
	w.WriteHeader(response.StatusCode)
	flusher := http.NewResponseController(w)
	redact := keyRedactor{key: []byte(p.key)}
	buffer := make([]byte, 32<<10)
	for {
		n, err := response.Body.Read(buffer)
		if chunk := redact.push(buffer[:n], err != nil); len(chunk) > 0 {
			if _, writeErr := w.Write(chunk); writeErr != nil {
				return
			}
			// Stream each chunk as it arrives so Codex sees every SSE event.
			_ = flusher.Flush()
		}
		if err != nil {
			return
		}
	}
}

// keyRedactor replaces the key in a streamed reply with [key], so a provider
// that echoes the key in an error never puts it in Codex's logs, rollouts or
// Camp's messages. It holds back only a tail that could start the key; SSE
// events end in a blank line, so no complete event is ever delayed.
type keyRedactor struct{ key, pending []byte }

func (k *keyRedactor) push(chunk []byte, final bool) []byte {
	if len(k.key) == 0 {
		return chunk
	}
	data := bytes.ReplaceAll(append(k.pending, chunk...), k.key, []byte("[key]"))
	keep := 0
	for n := min(len(k.key)-1, len(data)); n > 0 && !final; n-- {
		if bytes.HasSuffix(data, k.key[:n]) {
			keep = n
			break
		}
	}
	k.pending = append([]byte(nil), data[len(data)-keep:]...)
	return data[:len(data)-keep]
}
