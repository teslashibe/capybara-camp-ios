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
// request ids; none of them are forwarded.
var providerRequestHeaders = []string{"Accept", "Content-Type", "User-Agent", "Originator"}

var hopHeaders = map[string]bool{"Connection": true, "Keep-Alive": true, "Proxy-Authenticate": true, "Proxy-Authorization": true, "Te": true, "Trailer": true, "Transfer-Encoding": true, "Upgrade": true, "Set-Cookie": true}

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
	for name, values := range response.Header {
		if !hopHeaders[http.CanonicalHeaderKey(name)] {
			w.Header()[name] = values
		}
	}
	w.WriteHeader(response.StatusCode)
	flusher := http.NewResponseController(w)
	buffer := make([]byte, 32<<10)
	for {
		n, err := response.Body.Read(buffer)
		if n > 0 {
			if _, writeErr := w.Write(buffer[:n]); writeErr != nil {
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
