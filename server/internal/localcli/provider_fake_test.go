package localcli

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
)

// fakeProvider is a minimal OpenAI Responses endpoint. It answers text, asks
// for one exec_command call when the prompt mentions pwd, and quotes a tool
// result back. Every request is recorded for assertions.
type fakeProvider struct {
	*httptest.Server
	mu       sync.Mutex
	requests []fakeProviderRequest
	models   string
	failure  func(path string) (int, string, bool)
}

type fakeProviderRequest struct {
	Method, Path string
	Header       http.Header
	Body         map[string]any
}

const fakeModels = `{"object":"list","data":[{"id":"fake/coder-1","context_length":65536},{"id":"fake/chat-2"}]}`

func newFakeProvider(t *testing.T, models string) *fakeProvider {
	t.Helper()
	f := &fakeProvider{models: models}
	f.Server = httptest.NewServer(http.HandlerFunc(f.serve))
	t.Cleanup(f.Close)
	return f
}

func (f *fakeProvider) recorded() []fakeProviderRequest {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]fakeProviderRequest{}, f.requests...)
}

func (f *fakeProvider) responses() []fakeProviderRequest {
	result := []fakeProviderRequest{}
	for _, request := range f.recorded() {
		if strings.HasSuffix(request.Path, "/responses") {
			result = append(result, request)
		}
	}
	return result
}

func (f *fakeProvider) serve(w http.ResponseWriter, r *http.Request) {
	var body map[string]any
	if r.Method == http.MethodPost {
		data, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(data, &body)
	}
	f.mu.Lock()
	f.requests = append(f.requests, fakeProviderRequest{Method: r.Method, Path: r.URL.Path, Header: r.Header.Clone(), Body: body})
	failure := f.failure
	f.mu.Unlock()
	if failure != nil {
		if status, text, ok := failure(r.URL.Path); ok {
			if strings.HasPrefix(text, "data:") {
				w.Header().Set("Content-Type", "text/event-stream")
			} else {
				w.Header().Set("Content-Type", "application/json")
			}
			w.WriteHeader(status)
			_, _ = io.WriteString(w, text)
			return
		}
	}
	switch {
	case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/models") && f.models != "":
		w.Header().Set("Content-Type", "application/json")
		_, _ = io.WriteString(w, f.models)
	case r.Method == http.MethodPost && strings.HasSuffix(r.URL.Path, "/responses"):
		f.stream(w, body)
	default:
		http.NotFound(w, r)
	}
}

func (f *fakeProvider) stream(w http.ResponseWriter, body map[string]any) {
	input := array(body["input"])
	last := map[string]any{}
	if len(input) > 0 {
		last = object(input[len(input)-1])
	}
	prompt := ""
	for _, item := range input {
		if message := object(item); str(message["role"]) == "user" {
			prompt = textBlocks(message["content"])
		}
	}
	id := fmt.Sprintf("resp_%d", len(f.recorded()))
	events := []map[string]any{{"type": "response.created", "response": map[string]any{"id": id, "object": "response", "status": "in_progress"}}}
	if str(last["type"]) == "function_call_output" {
		output := str(last["output"])
		if output == "" {
			output = jsonValue(last["output"])
		}
		events = append(events, fakeMessage(id, "Tool said: "+output)...)
	} else if strings.Contains(prompt, "pwd") {
		call := map[string]any{"type": "function_call", "id": "fc_" + id, "call_id": "call_" + id, "name": "exec_command", "arguments": `{"cmd":"pwd"}`, "status": "completed"}
		events = append(events, map[string]any{"type": "response.output_item.added", "output_index": 0, "item": map[string]any{"type": "function_call", "id": "fc_" + id, "call_id": "call_" + id, "name": "exec_command", "arguments": "", "status": "in_progress"}},
			map[string]any{"type": "response.function_call_arguments.delta", "output_index": 0, "item_id": "fc_" + id, "delta": call["arguments"]},
			map[string]any{"type": "response.output_item.done", "output_index": 0, "item": call})
	} else {
		events = append(events, fakeMessage(id, "CAMP_OK")...)
	}
	events = append(events, map[string]any{"type": "response.completed", "response": map[string]any{"id": id, "object": "response", "status": "completed",
		"usage": map[string]any{"input_tokens": 10, "input_tokens_details": map[string]any{"cached_tokens": 0}, "output_tokens": 5, "output_tokens_details": map[string]any{"reasoning_tokens": 0}, "total_tokens": 15}}})
	w.Header().Set("Content-Type", "text/event-stream")
	w.WriteHeader(http.StatusOK)
	for _, event := range events {
		_, _ = fmt.Fprintf(w, "event: %s\ndata: %s\n\n", event["type"], jsonValue(event))
		w.(http.Flusher).Flush()
	}
}

func fakeMessage(id, text string) []map[string]any {
	message := map[string]any{"type": "message", "id": "msg_" + id, "role": "assistant", "status": "completed", "content": []any{map[string]any{"type": "output_text", "text": text, "annotations": []any{}}}}
	return []map[string]any{
		{"type": "response.output_item.added", "output_index": 0, "item": map[string]any{"type": "message", "id": "msg_" + id, "role": "assistant", "status": "in_progress", "content": []any{}}},
		{"type": "response.output_text.delta", "output_index": 0, "content_index": 0, "item_id": "msg_" + id, "delta": text},
		{"type": "response.output_item.done", "output_index": 0, "item": message},
	}
}
