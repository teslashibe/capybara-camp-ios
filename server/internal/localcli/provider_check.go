package localcli

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"time"
)

// ProviderCheck reports whether an endpoint can serve Codex: it lists
// models, then streams one tiny Responses request with a function tool
// through the same loopback proxy a launch uses.
type ProviderCheck struct {
	OK         bool            `json:"ok"`
	Code       string          `json:"code"`
	Message    string          `json:"message"`
	Detail     string          `json:"detail,omitempty"`
	Step       string          `json:"step,omitempty"`
	Status     int             `json:"status,omitempty"`
	Model      string          `json:"model,omitempty"`
	Candidates []ProviderModel `json:"candidates"`
}

var providerCheckMessages = map[string]string{
	"ok":               "",
	"key_refused":      "The key was refused. Check it in the provider's dashboard",
	"inference_scope":  "This token can't call Inference Providers. Create a token with that permission",
	"no_credit":        "The provider account is out of credit or over its spend limit",
	"no_responses_api": "This endpoint doesn't support the Responses API, which Codex needs",
	"unreachable":      "Camp couldn't reach the endpoint",
	"no_models":        "The provider lists no models that can call tools",
	"model_required":   "Enter a model ID to check this endpoint",
	"invalid_response": "The endpoint answered, but not with a streaming reply Codex can read",
	"invalid_models":   "The endpoint answered, but Camp couldn't read its model list",
	"redirect":         "The endpoint redirected Camp's request. Enter the URL it redirects to",
	"timeout":          "The endpoint took too long to answer a short test request",
	"provider_error":   "The provider returned an error",
}

func checkFailure(code, step string, status int, detail string) ProviderCheck {
	if code == "invalid_response" && step == "models" {
		code = "invalid_models"
	}
	message := providerCheckMessages[code]
	if code == "provider_error" && status != 0 {
		message = fmt.Sprintf("The provider returned an error (HTTP %d)", status)
	}
	return ProviderCheck{Code: code, Message: message, Step: step, Status: status, Detail: detail, Candidates: []ProviderModel{}}
}

var leadingStatus = regexp.MustCompile(`^\s*(\d{3})\b`)

// classifyProviderFailure maps a provider failure to Camp's plain messages.
// Hugging Face reports auth failures on /responses as HTTP 200 plus
// response.failed, with the real status at the start of the message.
func classifyProviderFailure(preset, step string, status int, message string) string {
	if status == 0 || status == http.StatusOK {
		if match := leadingStatus.FindStringSubmatch(message); match != nil {
			status, _ = strconv.Atoi(match[1])
		}
	}
	lower := strings.ToLower(message)
	switch {
	case status == http.StatusUnauthorized || status == http.StatusForbidden:
		if preset == "huggingface" && strings.Contains(lower, "inference providers") {
			return "inference_scope"
		}
		return "key_refused"
	case status == http.StatusPaymentRequired:
		return "no_credit"
	case step == "responses" && (status == http.StatusNotFound || status == http.StatusMethodNotAllowed):
		return "no_responses_api"
	case strings.Contains(lower, "unauthorized") || strings.Contains(lower, "invalid api key") || strings.Contains(lower, "authentication"):
		return "key_refused"
	case strings.Contains(lower, "insufficient") && (strings.Contains(lower, "credit") || strings.Contains(lower, "balance") || strings.Contains(lower, "funds")):
		return "no_credit"
	}
	return "provider_error"
}

// providerDetail extracts the provider's own error text for display. Keys and
// the launch bearer are removed; very short keys suppress the detail.
func providerDetail(data []byte, secrets ...string) string {
	text := ""
	var body map[string]any
	if json.Unmarshal(data, &body) == nil {
		failure := body["error"]
		if message := str(object(failure)["message"]); message != "" {
			text = message
		} else if message := str(failure); message != "" {
			text = message
		} else {
			text = str(body["message"])
		}
	} else {
		text = string(data)
	}
	text = strings.Map(func(r rune) rune {
		if r < 0x20 || r == 0x7f {
			return ' '
		}
		return r
	}, text)
	for _, secret := range secrets {
		if secret == "" {
			continue
		}
		if len(secret) < 8 {
			return ""
		}
		text = strings.ReplaceAll(text, secret, "[key]")
	}
	return shortText(text, 200)
}

type providerSession struct {
	proxy  *providerProxy
	client *http.Client
	record providerRecord
	key    string
}

func openProviderSession(record providerRecord, key string) (*providerSession, error) {
	proxy, err := startProviderProxy(record.BaseURL, key, record.Headers)
	if err != nil {
		return nil, err
	}
	// The proxy answers a provider redirect itself; never chase one here.
	client := &http.Client{CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	return &providerSession{proxy: proxy, client: client, record: record, key: key}, nil
}

func (s *providerSession) Close() { s.proxy.Close() }

func (s *providerSession) do(ctx context.Context, method, path string, body []byte) (*http.Response, error) {
	address := s.proxy.BaseURL() + path
	var reader io.Reader
	if body != nil {
		reader = bytes.NewReader(body)
	}
	request, err := http.NewRequestWithContext(ctx, method, address, reader)
	if err != nil {
		return nil, err
	}
	request.Header.Set("Authorization", "Bearer "+s.proxy.token)
	if body != nil {
		request.Header.Set("Content-Type", "application/json")
		request.Header.Set("Accept", "text/event-stream")
	}
	return s.client.Do(request)
}

func (s *providerSession) failure(step string, response *http.Response) ProviderCheck {
	data, _ := io.ReadAll(io.LimitReader(response.Body, 64<<10))
	switch response.Header.Get("X-Camp-Proxy-Error") {
	case "unreachable":
		return checkFailure("unreachable", step, 0, "")
	case "redirect":
		return checkFailure("redirect", step, 0, "")
	case "encoding":
		return checkFailure("invalid_response", step, 0, "")
	}
	detail := providerDetail(data, s.key, s.proxy.token)
	code := classifyProviderFailure(s.record.Preset, step, response.StatusCode, detail)
	if code != "provider_error" {
		detail = ""
	}
	return checkFailure(code, step, response.StatusCode, detail)
}

// models lists the provider's tool-capable models. A Custom endpoint without
// a model list is not an error; the user types model IDs instead.
func (s *providerSession) models(ctx context.Context) ([]ProviderModel, *ProviderCheck) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	path := "/models"
	if query := providerPresets[s.record.Preset].ModelsQuery; query != "" {
		path += "?" + query
	}
	response, err := s.do(ctx, http.MethodGet, path, nil)
	if err != nil {
		failure := checkFailure("unreachable", "models", 0, "")
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			failure = checkFailure("timeout", "models", 0, "")
		}
		return nil, &failure
	}
	defer response.Body.Close()
	if s.record.Preset == "custom" && (response.StatusCode == http.StatusNotFound || response.StatusCode == http.StatusMethodNotAllowed) {
		return []ProviderModel{}, nil
	}
	if response.StatusCode != http.StatusOK {
		failure := s.failure("models", response)
		return nil, &failure
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, 32<<20+1))
	if err != nil || len(data) > 32<<20 {
		failure := checkFailure("invalid_response", "models", response.StatusCode, "")
		return nil, &failure
	}
	models, err := parseProviderModels(s.record.Preset, data)
	if err != nil && s.record.Preset == "custom" {
		return []ProviderModel{}, nil
	}
	if err != nil {
		failure := checkFailure("invalid_response", "models", response.StatusCode, "")
		return nil, &failure
	}
	if len(models) == 0 && s.record.Preset != "custom" {
		failure := checkFailure("no_models", "models", response.StatusCode, "")
		return nil, &failure
	}
	return models, nil
}

// respond sends the smallest request that proves Codex can work here: a
// streamed reply with a function tool in the request.
func (s *providerSession) respond(ctx context.Context, model string) *ProviderCheck {
	ctx, cancel := context.WithTimeout(ctx, 90*time.Second)
	defer cancel()
	body, _ := json.Marshal(map[string]any{"model": model, "stream": true, "store": false, "max_output_tokens": 64, "tool_choice": "auto",
		"input": []any{map[string]any{"type": "message", "role": "user", "content": []any{map[string]any{"type": "input_text", "text": "Reply with the single word OK."}}}},
		"tools": []any{map[string]any{"type": "function", "name": "camp_connection_check", "description": "Not needed for this reply.", "strict": false,
			"parameters": map[string]any{"type": "object", "properties": map[string]any{}, "additionalProperties": false}}}})
	response, err := s.do(ctx, http.MethodPost, "/responses", body)
	if err != nil {
		failure := checkFailure("unreachable", "responses", 0, "")
		if errors.Is(ctx.Err(), context.DeadlineExceeded) {
			failure = checkFailure("timeout", "responses", 0, "")
		}
		return &failure
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		failure := s.failure("responses", response)
		return &failure
	}
	if !strings.HasPrefix(strings.ToLower(response.Header.Get("Content-Type")), "text/event-stream") {
		failure := checkFailure("invalid_response", "responses", response.StatusCode, "")
		return &failure
	}
	progressed, message, err := readCheckStream(io.LimitReader(response.Body, 4<<20))
	if message != "" {
		detail := providerDetail([]byte(jsonValue(map[string]any{"message": message})), s.key, s.proxy.token)
		code := classifyProviderFailure(s.record.Preset, "responses", http.StatusOK, message)
		if code != "provider_error" {
			detail = ""
		}
		failure := checkFailure(code, "responses", http.StatusOK, detail)
		return &failure
	}
	if !progressed {
		code := "invalid_response"
		if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
			code = "timeout"
		}
		failure := checkFailure(code, "responses", http.StatusOK, "")
		return &failure
	}
	return nil
}

// readCheckStream reports whether the stream produced output or finished,
// and the provider's message if it failed. response.created alone proves
// nothing: Hugging Face sends it before an auth failure.
func readCheckStream(input io.Reader) (bool, string, error) {
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 64<<10), 1<<20)
	progressed := false
	for scanner.Scan() {
		data, ok := strings.CutPrefix(scanner.Text(), "data:")
		if !ok {
			continue
		}
		var event map[string]any
		if json.Unmarshal([]byte(strings.TrimSpace(data)), &event) != nil {
			continue
		}
		kind := str(event["type"])
		switch {
		case kind == "response.failed":
			message := str(object(object(event["response"])["error"])["message"])
			if message == "" {
				message = "The response failed"
			}
			return progressed, message, nil
		case kind == "error":
			message := str(event["message"])
			if message == "" {
				message = str(object(event["error"])["message"])
			}
			if message == "" {
				message = "The response failed"
			}
			return progressed, message, nil
		case kind == "response.completed" || kind == "response.incomplete":
			return true, "", nil
		case strings.HasSuffix(kind, ".delta") || kind == "response.output_item.added" || kind == "response.output_item.done":
			progressed = true
		}
	}
	return progressed, "", scanner.Err()
}

// checkProvider runs both steps. model chooses the Responses test model;
// otherwise the first listed tool-capable model is used.
func (a *App) checkProvider(ctx context.Context, record providerRecord, key, model string) (ProviderCheck, []ProviderModel) {
	session, err := openProviderSession(record, key)
	if err != nil {
		return checkFailure("unreachable", "models", 0, ""), nil
	}
	defer session.Close()
	models, failure := session.models(ctx)
	if failure != nil {
		return *failure, nil
	}
	if model == "" && len(models) > 0 {
		model = models[0].ID
	}
	if model == "" {
		result := checkFailure("model_required", "responses", 0, "")
		result.Candidates = candidateList(models)
		return result, models
	}
	if failure := session.respond(ctx, model); failure != nil {
		failure.Model = model
		failure.Candidates = candidateList(models)
		return *failure, models
	}
	return ProviderCheck{OK: true, Code: "ok", Model: model, Candidates: candidateList(models)}, models
}

// candidateList is every tool-capable model, best first. Only the saved
// selection is capped; the user searches this list for the models they want.
func candidateList(models []ProviderModel) []ProviderModel {
	if models == nil {
		return []ProviderModel{}
	}
	return models
}

var codexVersionPattern = regexp.MustCompile(`\b(\d+)\.(\d+)\.(\d+)`)

// Provider profiles depend on 0.163 behaviour: Responses-only providers,
// required ModelInfo fields and model_catalog_json.
func (a *App) requireProviderCodex(ctx context.Context, root string) error {
	out, err := a.probe(ctx, Session{Provider: "Codex", Root: root}, []string{"codex", "--version"}, 10*time.Second)
	if err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if err.Error() == "Install the selected provider CLI before using this profile" {
			return errors.New("Install Codex 0.163 or later to use model providers")
		}
		return errors.New("Camp couldn't check the installed Codex version")
	}
	match := codexVersionPattern.FindStringSubmatch(string(out))
	if match == nil {
		return errors.New("Camp couldn't read the installed Codex version")
	}
	parts := [3]int{}
	for index := range parts {
		parts[index], _ = strconv.Atoi(match[index+1])
	}
	if parts[0] == 0 && parts[1] < 163 {
		return fmt.Errorf("Model provider profiles need Codex 0.163 or later. This Mac has Codex %s.%s.%s", match[1], match[2], match[3])
	}
	return nil
}
