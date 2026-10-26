package localcli

import (
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

func providerFixtureModels(t *testing.T, preset, file string) []ProviderModel {
	t.Helper()
	data, err := os.ReadFile(filepath.Join("testdata", "providers", file))
	if err != nil {
		t.Fatal(err)
	}
	models, err := parseProviderModels(preset, data)
	if err != nil {
		t.Fatal(err)
	}
	return models
}

func modelByID(models []ProviderModel, id string) (ProviderModel, bool) {
	for _, model := range models {
		if model.ID == id {
			return model, true
		}
	}
	return ProviderModel{}, false
}

func TestProviderModelListsFromSavedDumps(t *testing.T) {
	venice := providerFixtureModels(t, "venice", "venice-models.json")
	if _, ok := modelByID(venice, "e2ee-glm-5-2-p"); ok {
		t.Fatal("E2EE models cannot use /responses", venice)
	}
	if _, ok := modelByID(venice, "grok-4-20-multi-agent"); ok {
		t.Fatal("A model without function calling was kept", venice)
	}
	// Venice's own coding pick, then its tool-calling pick, then coding
	// models that reason, other coding models and the rest.
	order := []string{}
	for _, model := range venice {
		order = append(order, model.ID)
	}
	if !reflect.DeepEqual(order, []string{"deepseek-v4-pro-0813", "zai-org-glm-5-2", "kimi-k2-7-code", "qwen3-coder-480b-a35b-instruct-turbo", "gemini-4-argon"}) {
		t.Fatal("Venice candidates must follow Venice's own picks", order)
	}
	deprecated, _ := parseProviderModels("venice", []byte(`{"data":[{"id":"old","model_spec":{"capabilities":{"supportsFunctionCalling":true},"deprecation":{"date":"2026-10-30T00:00:00.000Z"}}}]}`))
	if len(deprecated) != 0 {
		t.Fatal("A model Venice is removing was kept", deprecated)
	}
	glm, _ := modelByID(venice, "zai-org-glm-5-2")
	if !reflect.DeepEqual(glm.Efforts, []string{"none", "high", "max"}) || glm.DefaultEffort != "high" || glm.Label != "GLM 5.2" {
		t.Fatal("Venice reasoning levels changed", glm)
	}
	gemini, _ := modelByID(venice, "gemini-4-argon")
	if !gemini.Vision || gemini.ContextWindow != 1000000 || len(gemini.Efforts) != 0 {
		t.Fatal(gemini)
	}

	openRouter := providerFixtureModels(t, "openrouter", "openrouter-models.json")
	kimi, _ := modelByID(openRouter, "moonshotai/kimi-k3.1-pro")
	if !reflect.DeepEqual(kimi.Efforts, []string{"none", "low", "high", "max"}) || kimi.DefaultEffort != "high" || !kimi.Vision || kimi.ContextWindow != 1048576 {
		t.Fatal("OpenRouter reasoning or modalities changed", kimi)
	}
	flint, _ := modelByID(openRouter, "recursive/flint-v1.0:free")
	if !reflect.DeepEqual(flint.Efforts, []string{"low", "medium", "high"}) || flint.DefaultEffort != "medium" {
		t.Fatal("A reasoning model without listed efforts gets the documented three", flint)
	}
	withoutTools, _ := parseProviderModels("openrouter", []byte(`{"data":[{"id":"no/tools","supported_parameters":["temperature"]}]}`))
	if len(withoutTools) != 0 {
		t.Fatal("OpenRouter model without tools was kept", withoutTools)
	}
	ranked, _ := parseProviderModels("openrouter", []byte(`{"data":[
		{"id":"vendor/free-coder:free","name":"Free Coder","supported_parameters":["tools"]},
		{"id":"openrouter/pareto-code","name":"Pareto Code","supported_parameters":["tools"]},
		{"id":"typesafe/router","name":"Router","supported_parameters":["tools"],"pricing":{"prompt":"-1"}},
		{"id":"vendor/chat","name":"Chat","supported_parameters":["tools"]},
		{"id":"vendor/coder","name":"Coder","supported_parameters":["tools"]},
		{"id":"vendor/coder:batch","name":"Coder batch","supported_parameters":["tools"]},
		{"id":"~vendor/coder-latest","name":"Coder latest","supported_parameters":["tools"]},
		{"id":"vendor/codex","name":"Codex","supported_parameters":["tools","reasoning"]}]}`))
	order = []string{}
	for _, model := range ranked {
		order = append(order, model.ID)
	}
	if !reflect.DeepEqual(order, []string{"vendor/codex", "vendor/coder", "vendor/chat", "vendor/free-coder:free", "openrouter/pareto-code", "typesafe/router"}) {
		t.Fatal("OpenRouter must drop batch and alias entries and rank free variants and routers last", order)
	}

	huggingFace := providerFixtureModels(t, "huggingface", "huggingface-models.json")
	if _, ok := modelByID(huggingFace, "Qwen/Qwen2.5-Coder-32B-Instruct"); ok {
		t.Fatal("No live provider supports tools for this model", huggingFace)
	}
	oss, _ := modelByID(huggingFace, "openai/gpt-oss-120b")
	instruct, _ := modelByID(huggingFace, "Qwen/Qwen3-235B-A22B-Instruct-2507")
	llama, _ := modelByID(huggingFace, "meta-llama/Llama-3.3-70B-Instruct")
	vision, _ := modelByID(huggingFace, "deepseek-ai/DeepSeek-V4.1-Flash-1017")
	if !reflect.DeepEqual(oss.Efforts, []string{"low", "medium", "high"}) || oss.DefaultEffort != "medium" || len(instruct.Efforts) != 0 || len(llama.Efforts) != 0 {
		t.Fatal("Hugging Face reasoning families changed", oss, instruct, llama)
	}
	if vision.Vision || vision.ContextWindow != 1048576 {
		t.Fatal("Hugging Face rejects image tool output; vision must stay off", vision)
	}

	custom, err := parseProviderModels("custom", []byte(`{"object":"list","data":[{"id":"local-coder","max_model_len":32768},{"id":"chat-only"},{"id":"bad id"},{"id":"local-coder"}]}`))
	if err != nil || len(custom) != 2 || custom[0].ID != "local-coder" || custom[0].ContextWindow != 32768 || custom[1].ContextWindow != defaultContextWindow {
		t.Fatal("Custom lists keep every valid, unique model", custom, err)
	}
	if plain, _ := parseProviderModels("venice", []byte(`{"data":[{"id":"plain"}]}`)); len(plain) != 0 {
		t.Fatal("Plain entries carry no tool metadata outside Custom", plain)
	}
	if _, err := parseProviderModels("custom", []byte(`{"models":[]}`)); err == nil {
		t.Fatal("A list without data was accepted")
	}
}

func TestProviderCatalogEntriesAreCompleteCodexModelInfo(t *testing.T) {
	root := t.TempDir()
	venice := providerFixtureModels(t, "venice", "venice-models.json")
	glm, _ := modelByID(venice, "zai-org-glm-5-2")
	gemini, _ := modelByID(venice, "gemini-4-argon")
	if err := writeProviderCatalog(root, []ProviderModel{glm, gemini}); err != nil {
		t.Fatal(err)
	}
	var catalog struct {
		Models []map[string]any `json:"models"`
	}
	if err := readJSON(filepath.Join(root, providerModelsFile), &catalog); err != nil || len(catalog.Models) != 2 {
		t.Fatal(catalog, err)
	}
	entry := catalog.Models[0]
	// The fields Codex 0.163 requires, and the values that keep OpenAI-only
	// request shapes away from third-party providers.
	for _, key := range []string{"slug", "display_name", "description", "supported_reasoning_levels", "shell_type", "visibility", "supported_in_api", "priority", "availability_nux", "upgrade", "support_verbosity", "default_verbosity", "apply_patch_tool_type", "truncation_policy", "experimental_supported_tools"} {
		if _, ok := entry[key]; !ok {
			t.Fatal("Catalog entry is missing", key)
		}
	}
	if entry["apply_patch_tool_type"] != nil || entry["use_responses_lite"] != false || entry["supports_reasoning_summary_parameter"] != false || entry["default_reasoning_summary"] != "none" ||
		entry["shell_type"] != "unified_exec" || entry["web_search_tool_type"] != "text" || entry["include_apps_usage_instructions"] != false || entry["default_reasoning_level"] != "high" {
		t.Fatal("Catalog entry enables an OpenAI-only request shape", entry)
	}
	if entry["base_instructions"] != codexGenericPrompt || !strings.HasPrefix(codexGenericPrompt, "You are a coding agent running in the Codex CLI") || len(codexGenericPrompt) != 20903 {
		t.Fatal("Codex's generic prompt must ship unchanged")
	}
	if !reflect.DeepEqual(entry["truncation_policy"], map[string]any{"mode": "bytes", "limit": float64(10000)}) || entry["context_window"] != float64(glm.ContextWindow) || entry["max_context_window"] != entry["context_window"] {
		t.Fatal(entry)
	}
	if !reflect.DeepEqual(entry["input_modalities"], []any{"text"}) || !reflect.DeepEqual(catalog.Models[1]["input_modalities"], []any{"text", "image"}) || catalog.Models[1]["default_reasoning_level"] != nil {
		t.Fatal("Modalities or empty reasoning changed", catalog.Models[1])
	}
	saved := readProviderCatalog(root)
	if len(saved) != 2 || saved[0].ID != glm.ID || !reflect.DeepEqual(saved[0].Efforts, glm.Efforts) || providerDefaultModel(root) != glm.ID {
		t.Fatal("Catalog order is the default order", saved)
	}
}

func TestProviderModelSelectionAndPicker(t *testing.T) {
	venice := providerFixtureModels(t, "venice", "venice-models.json")
	if _, err := selectProviderModels("venice", venice, []string{"not-listed"}); err == nil {
		t.Fatal("A preset accepted a model it does not list")
	}
	if _, err := selectProviderModels("venice", venice, nil); err == nil {
		t.Fatal("An empty selection was accepted")
	}
	selected, err := selectProviderModels("custom", nil, []string{"typed/model", "typed/model", "second"})
	if err != nil || len(selected) != 2 || selected[0].ContextWindow != defaultContextWindow {
		t.Fatal("Custom endpoints take typed model IDs", selected, err)
	}
	many := make([]string, 41)
	for index := range many {
		many[index] = "model-" + string(rune('a'+index%26)) + string(rune('a'+index/26))
	}
	if _, err := selectProviderModels("custom", nil, many); err == nil {
		t.Fatal("More than 40 models were accepted")
	}
	if _, err := selectProviderModels("custom", nil, []string{"-flag"}); err == nil {
		t.Fatal("An option-like model ID was accepted")
	}

	root := t.TempDir()
	write(t, filepath.Join(root, "models_cache.json"), `{"models":[{"slug":"cached","visibility":"list"}]}`)
	glm, _ := modelByID(venice, "zai-org-glm-5-2")
	if err := writeProviderCatalog(root, []ProviderModel{glm}); err != nil {
		t.Fatal(err)
	}
	if models := modelsFor(Source{Provider: "Codex", Root: root}); len(models) != 1 || models[0].ID != "cached" {
		t.Fatal("Ordinary Codex profiles read Codex's own cache", models)
	}
	write(t, filepath.Join(root, providerRecordFile), "{}")
	models := modelsFor(Source{Provider: "Codex", Root: root})
	if len(models) != 1 || models[0].ID != glm.ID || models[0].Label != "GLM 5.2" || !reflect.DeepEqual(models[0].Efforts, glm.Efforts) || models[0].DefaultEffort != "high" || !reflect.DeepEqual(models[0].Speeds, []string{"standard"}) {
		t.Fatal("Provider profiles read camp-models.json", models)
	}
	if _, err := runtimeCommand(Session{Provider: "Codex", Root: root, SessionID: "one"}, glm.ID, "max", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := runtimeCommand(Session{Provider: "Codex", Root: root, SessionID: "one"}, glm.ID, "low", ""); err == nil {
		t.Fatal("An effort the catalog does not list was accepted")
	}
	data, _ := json.Marshal(models)
	if strings.Contains(string(data), "base_instructions") {
		t.Fatal("The picker must not carry the prompt")
	}
}
