package localcli

import (
	"bytes"
	_ "embed"
	"encoding/json"
	"errors"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"unicode"
)

// Codex's generic model prompt from openai/codex rust-v0.163.0
// (codex-rs/models-manager/prompt.md), Apache-2.0. See THIRD_PARTY_NOTICES.md.
// Every catalog entry needs instructions, and this is the prompt Codex itself
// uses for models it has no metadata for.
//
//go:embed codex_prompt.md
var codexGenericPrompt string

const (
	maxProviderModels    = 40
	defaultContextWindow = 131072
)

// ProviderModel is one tool-capable model a provider lists. Camp turns the
// selected ones into Codex ModelInfo entries in camp-models.json.
type ProviderModel struct {
	ID            string   `json:"id"`
	Label         string   `json:"label"`
	Description   string   `json:"description,omitempty"`
	Efforts       []string `json:"efforts"`
	DefaultEffort string   `json:"default_effort,omitempty"`
	ContextWindow int64    `json:"context_window"`
	Vision        bool     `json:"vision"`
	Coding        bool     `json:"coding"`
	// rank orders candidates, best first; see modelRank.
	rank int
}

// modelRank puts the provider's own coding pick first, then its tool-calling
// pick, then coding models that reason, other coding models, everything else,
// and last free variants and routers, which make poor defaults. Within a rank
// the provider's own order stands (newest first on OpenRouter).
func modelRank(model ProviderModel, codingPick, toolPick, lowValue bool) int {
	switch {
	case lowValue:
		return 5
	case codingPick:
		return 0
	case toolPick:
		return 1
	case model.Coding && len(model.Efforts) > 0:
		return 2
	case model.Coding:
		return 3
	}
	return 4
}

var effortOrder = []string{"none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"}
var effortLabels = map[string]string{"none": "None", "minimal": "Minimal", "low": "Low", "medium": "Medium", "high": "High", "xhigh": "Extra high", "max": "Max", "ultra": "Ultra"}
var codingModel = regexp.MustCompile(`(?i)cod(e|er|ex|estral)|devstral`)

// Hugging Face lists no reasoning metadata. These families accept low, medium
// and high through the router; everything else gets no effort levels.
var huggingFaceReasoning = regexp.MustCompile(`(?i)(^|/)(gpt-oss|deepseek-r1|deepseek-v3\.[12]|deepseek-v4|qwq|qwen3|glm-4\.[5-9]|glm-5|kimi-k2\.[5-9]|kimi-k2-thinking|kimi-k3|minimax-m)`)

func validModelID(id string) bool {
	return id != "" && len(id) <= 160 && !strings.HasPrefix(id, "-") && !strings.ContainsFunc(id, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) })
}

func orderedEfforts(values []string) []string {
	result := []string{}
	for _, effort := range effortOrder {
		if slices.Contains(values, effort) {
			result = append(result, effort)
		}
	}
	return result
}

// Prefer a moderate default; a provider's own default is often its most
// expensive level.
func defaultEffort(efforts []string) string {
	for _, effort := range []string{"medium", "high", "low"} {
		if slices.Contains(efforts, effort) {
			return effort
		}
	}
	if len(efforts) > 0 {
		return efforts[len(efforts)-1]
	}
	return ""
}

func positive(value any) int64 {
	if n := int64(number(value)); n > 0 {
		return n
	}
	return 0
}

func shortText(value string, limit int) string {
	value = strings.Join(strings.Fields(value), " ")
	if len(value) <= limit {
		return value
	}
	cut := limit
	for cut > 0 && !utf8Start(value[cut]) {
		cut--
	}
	return strings.TrimSpace(value[:cut]) + "…"
}

func utf8Start(b byte) bool { return b&0xC0 != 0x80 }

func stringsIn(value any) []string {
	result := []string{}
	for _, item := range array(value) {
		if text := str(item); text != "" {
			result = append(result, text)
		}
	}
	return result
}

// parseProviderModels reads an OpenAI-style /models list. Venice, OpenRouter
// and Hugging Face entries are recognised by their extra fields, whatever the
// preset, so a custom endpoint in front of one of them is filtered the same
// way. Plain entries carry no tool metadata and are kept only for Custom.
func parseProviderModels(preset string, data []byte) ([]ProviderModel, error) {
	var list struct {
		Data []map[string]any `json:"data"`
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.UseNumber()
	if decoder.Decode(&list) != nil || list.Data == nil {
		return nil, errors.New("The provider's model list could not be read")
	}
	result := []ProviderModel{}
	seen := map[string]bool{}
	for _, entry := range list.Data {
		id := str(entry["id"])
		if !validModelID(id) || seen[id] {
			continue
		}
		var model ProviderModel
		var ok bool
		switch {
		case entry["model_spec"] != nil:
			model, ok = veniceModel(id, entry)
		case entry["supported_parameters"] != nil:
			model, ok = openRouterModel(id, entry)
		case entry["providers"] != nil:
			model, ok = huggingFaceModel(id, entry)
		case preset == "custom":
			model, ok = ProviderModel{ID: id, Label: id, Efforts: []string{}, Coding: codingModel.MatchString(id)}, true
			for _, key := range []string{"context_length", "context_window", "max_model_len", "max_context_length"} {
				if n := positive(entry[key]); n > 0 {
					model.ContextWindow = n
					break
				}
			}
			model.rank = modelRank(model, false, false, false)
		}
		if !ok {
			continue
		}
		if model.ContextWindow == 0 {
			model.ContextWindow = defaultContextWindow
		}
		if preset == "huggingface" {
			// Hugging Face rejects the array tool outputs that image input uses.
			model.Vision = false
		}
		model.DefaultEffort = defaultEffort(model.Efforts)
		seen[id] = true
		result = append(result, model)
	}
	sort.SliceStable(result, func(i, j int) bool { return result[i].rank < result[j].rank })
	return result, nil
}

func veniceModel(id string, entry map[string]any) (ProviderModel, bool) {
	spec := object(entry["model_spec"])
	capabilities := object(spec["capabilities"])
	// A deprecation entry means Venice removes the model on a set date.
	if strings.HasPrefix(id, "e2ee-") || !boolean(capabilities["supportsFunctionCalling"]) || boolean(spec["offline"]) || spec["deprecation"] != nil || entry["type"] != nil && str(entry["type"]) != "text" {
		return ProviderModel{}, false
	}
	traits := stringsIn(spec["traits"])
	model := ProviderModel{ID: id, Label: shortText(str(spec["name"]), 80), Description: shortText(str(spec["description"]), 200), Vision: boolean(capabilities["supportsVision"]), Coding: boolean(capabilities["optimizedForCode"]) || slices.Contains(traits, "default_code")}
	model.ContextWindow = positive(spec["availableContextTokens"])
	if model.ContextWindow == 0 {
		model.ContextWindow = positive(entry["context_length"])
	}
	model.Efforts = orderedEfforts(stringsIn(capabilities["reasoningEffortOptions"]))
	if len(model.Efforts) == 0 && boolean(capabilities["supportsReasoningEffort"]) {
		model.Efforts = []string{"low", "medium", "high"}
	}
	if model.Label == "" {
		model.Label = id
	}
	model.rank = modelRank(model, slices.Contains(traits, "default_code"), slices.Contains(traits, "function_calling_default"), false)
	return model, true
}

func openRouterModel(id string, entry map[string]any) (ProviderModel, bool) {
	parameters := stringsIn(entry["supported_parameters"])
	// :batch variants answer asynchronously, and ~ entries alias a model that
	// is listed under its own ID too.
	if !slices.Contains(parameters, "tools") || strings.HasSuffix(id, ":batch") || strings.HasPrefix(id, "~") {
		return ProviderModel{}, false
	}
	model := ProviderModel{ID: id, Label: shortText(str(entry["name"]), 80), Description: shortText(str(entry["description"]), 200), Efforts: []string{}}
	model.Vision = slices.Contains(stringsIn(object(entry["architecture"])["input_modalities"]), "image")
	model.Coding = codingModel.MatchString(id) || codingModel.MatchString(model.Label)
	model.ContextWindow = positive(entry["context_length"])
	if model.ContextWindow == 0 {
		model.ContextWindow = positive(object(entry["top_provider"])["context_length"])
	}
	model.Efforts = orderedEfforts(stringsIn(object(entry["reasoning"])["supported_efforts"]))
	if len(model.Efforts) == 0 && slices.Contains(parameters, "reasoning") {
		model.Efforts = []string{"low", "medium", "high"}
	}
	if model.Label == "" {
		model.Label = id
	}
	// Free variants are rate limited, and routers pick a different model per
	// request; a negative price marks a router too.
	router := strings.HasPrefix(id, "openrouter/") || strings.HasPrefix(str(object(entry["pricing"])["prompt"]), "-")
	model.rank = modelRank(model, false, false, strings.HasSuffix(id, ":free") || router)
	return model, true
}

func huggingFaceModel(id string, entry map[string]any) (ProviderModel, bool) {
	model := ProviderModel{ID: id, Label: id, Efforts: []string{}, Coding: codingModel.MatchString(id)}
	usable := false
	for _, value := range array(entry["providers"]) {
		provider := object(value)
		if str(provider["status"]) != "live" || !boolean(provider["supports_tools"]) {
			continue
		}
		usable = true
		model.ContextWindow = max(model.ContextWindow, positive(provider["context_length"]))
	}
	if !usable {
		return ProviderModel{}, false
	}
	lower := strings.ToLower(id)
	if huggingFaceReasoning.MatchString(id) && !(strings.Contains(lower, "qwen3") && strings.Contains(lower, "instruct")) {
		model.Efforts = []string{"low", "medium", "high"}
	}
	model.rank = modelRank(model, false, false, false)
	return model, true
}

// typedProviderModel describes a model the user typed for a Custom endpoint
// that lists no models, or lists them without this one.
func typedProviderModel(id string) ProviderModel {
	return ProviderModel{ID: id, Label: id, Efforts: []string{}, ContextWindow: defaultContextWindow, Coding: codingModel.MatchString(id)}
}

type codexEffortPreset struct {
	Effort      string `json:"effort"`
	Description string `json:"description"`
}

type codexTruncation struct {
	Mode  string `json:"mode"`
	Limit int    `json:"limit"`
}

// codexModelInfo is the subset of Codex 0.163 ModelInfo a third-party
// provider needs. Responses lite and the freeform apply_patch tool are
// OpenAI-only request shapes, and reasoning summaries are not forwarded by
// these providers, so all three stay off.
type codexModelInfo struct {
	Slug                              string              `json:"slug"`
	DisplayName                       string              `json:"display_name"`
	Description                       string              `json:"description"`
	DefaultReasoningLevel             string              `json:"default_reasoning_level,omitempty"`
	SupportedReasoningLevels          []codexEffortPreset `json:"supported_reasoning_levels"`
	ShellType                         string              `json:"shell_type"`
	Visibility                        string              `json:"visibility"`
	SupportedInAPI                    bool                `json:"supported_in_api"`
	Priority                          int                 `json:"priority"`
	AvailabilityNux                   any                 `json:"availability_nux"`
	Upgrade                           any                 `json:"upgrade"`
	SupportsReasoningSummaryParameter bool                `json:"supports_reasoning_summary_parameter"`
	DefaultReasoningSummary           string              `json:"default_reasoning_summary"`
	SupportVerbosity                  bool                `json:"support_verbosity"`
	DefaultVerbosity                  any                 `json:"default_verbosity"`
	ApplyPatchToolType                any                 `json:"apply_patch_tool_type"`
	WebSearchToolType                 string              `json:"web_search_tool_type"`
	TruncationPolicy                  codexTruncation     `json:"truncation_policy"`
	ContextWindow                     int64               `json:"context_window"`
	MaxContextWindow                  int64               `json:"max_context_window"`
	ExperimentalSupportedTools        []string            `json:"experimental_supported_tools"`
	InputModalities                   []string            `json:"input_modalities"`
	IncludeAppsUsageInstructions      bool                `json:"include_apps_usage_instructions"`
	UseResponsesLite                  bool                `json:"use_responses_lite"`
	BaseInstructions                  string              `json:"base_instructions"`
}

func codexCatalogEntry(model ProviderModel, priority int) codexModelInfo {
	description := model.Description
	if description == "" {
		description = model.Label
	}
	efforts := make([]codexEffortPreset, 0, len(model.Efforts))
	for _, effort := range model.Efforts {
		efforts = append(efforts, codexEffortPreset{Effort: effort, Description: effortLabels[effort]})
	}
	modalities := []string{"text"}
	if model.Vision {
		modalities = append(modalities, "image")
	}
	return codexModelInfo{Slug: model.ID, DisplayName: model.Label, Description: description, DefaultReasoningLevel: model.DefaultEffort, SupportedReasoningLevels: efforts,
		ShellType: "unified_exec", Visibility: "list", SupportedInAPI: true, Priority: priority, DefaultReasoningSummary: "none", WebSearchToolType: "text",
		TruncationPolicy: codexTruncation{Mode: "bytes", Limit: 10000}, ContextWindow: model.ContextWindow, MaxContextWindow: model.ContextWindow,
		ExperimentalSupportedTools: []string{}, InputModalities: modalities, BaseInstructions: codexGenericPrompt}
}

// selectProviderModels resolves the user's chosen IDs against the provider's
// list, in the user's order. Custom endpoints may name models the list lacks.
func selectProviderModels(preset string, candidates []ProviderModel, ids []string) ([]ProviderModel, error) {
	if len(ids) == 0 {
		return nil, errors.New("Choose at least one model")
	}
	if len(ids) > maxProviderModels {
		return nil, errors.New("Choose up to 40 models")
	}
	byID := map[string]ProviderModel{}
	for _, candidate := range candidates {
		byID[candidate.ID] = candidate
	}
	selected := make([]ProviderModel, 0, len(ids))
	seen := map[string]bool{}
	for _, id := range ids {
		if !validModelID(id) {
			return nil, errors.New("Choose a valid model ID")
		}
		if seen[id] {
			continue
		}
		seen[id] = true
		model, ok := byID[id]
		if !ok && preset != "custom" {
			return nil, errors.New("This provider doesn't list " + id + " as a model that can call tools")
		}
		if !ok {
			model = typedProviderModel(id)
		}
		selected = append(selected, model)
	}
	return selected, nil
}

func writeProviderCatalog(root string, models []ProviderModel) error {
	entries := make([]codexModelInfo, 0, len(models))
	for index, model := range models {
		entries = append(entries, codexCatalogEntry(model, index+1))
	}
	return saveJSON(filepath.Join(root, providerModelsFile), map[string]any{"models": entries})
}

// readProviderCatalog returns the saved selection in catalog order, which is
// also Codex's default order: the first entry is the profile default.
func readProviderCatalog(root string) []ProviderModel {
	var catalog struct {
		Models []map[string]any `json:"models"`
	}
	result := []ProviderModel{}
	if readJSON(filepath.Join(root, providerModelsFile), &catalog) != nil {
		return result
	}
	for _, entry := range catalog.Models {
		id := str(entry["slug"])
		if !validModelID(id) {
			continue
		}
		model := ProviderModel{ID: id, Label: str(entry["display_name"]), Description: str(entry["description"]), Efforts: []string{}, DefaultEffort: str(entry["default_reasoning_level"]), ContextWindow: positive(entry["context_window"])}
		for _, level := range array(entry["supported_reasoning_levels"]) {
			if effort := str(object(level)["effort"]); effort != "" {
				model.Efforts = append(model.Efforts, effort)
			}
		}
		// Coding is a ranking hint for candidates only; a saved selection is
		// already in the user's order.
		model.Vision = slices.Contains(stringsIn(entry["input_modalities"]), "image")
		if model.Label == "" {
			model.Label = id
		}
		result = append(result, model)
	}
	return result
}
