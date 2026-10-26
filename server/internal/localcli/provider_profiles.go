package localcli

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"unicode"

	"github.com/pelletier/go-toml/v2"
)

// Model provider profiles are Codex homes that Camp created for an
// OpenAI-compatible endpoint. camp-provider.json marks a home as Camp-managed;
// docs/model-providers.md is the contract.
const (
	providerRecordFile    = "camp-provider.json"
	providerModelsFile    = "camp-models.json"
	providerTokenEnv      = "CAMP_PROVIDER_TOKEN"
	providerRecordVersion = 1
)

type providerPreset struct {
	ID, Name, BaseURL string
	// EnvKey is only for resuming in Terminal with the user's own key. Camp's
	// launches always override it with the per-launch proxy bearer.
	EnvKey      string
	Headers     map[string]string
	ModelsQuery string
}

var providerPresets = map[string]providerPreset{
	"venice":      {ID: "venice", Name: "Venice AI", BaseURL: "https://api.venice.ai/api/v1", EnvKey: "VENICE_API_KEY", ModelsQuery: "type=text"},
	"openrouter":  {ID: "openrouter", Name: "OpenRouter", BaseURL: "https://openrouter.ai/api/v1", EnvKey: "OPENROUTER_API_KEY", Headers: map[string]string{"HTTP-Referer": "https://capybaracamp.com", "X-OpenRouter-Title": "Capybara Camp"}},
	"huggingface": {ID: "huggingface", Name: "Hugging Face", BaseURL: "https://router.huggingface.co/v1", EnvKey: "HF_TOKEN"},
	"custom":      {Name: "Custom endpoint", EnvKey: "CAMP_PROVIDER_API_KEY"},
}

// Ambient copies of these keys must never reach a provider profile's Codex
// process, where model-run commands could read them.
var providerEnvKeys = []string{providerTokenEnv, "VENICE_API_KEY", "OPENROUTER_API_KEY", "HF_TOKEN", "HUGGING_FACE_HUB_TOKEN", "CAMP_PROVIDER_API_KEY"}

type providerRecord struct {
	Version         int               `json:"version"`
	Preset          string            `json:"preset"`
	Name            string            `json:"name"`
	ProviderID      string            `json:"provider_id"`
	BaseURL         string            `json:"base_url"`
	Headers         map[string]string `json:"headers"`
	KeyAccount      string            `json:"key_account"`
	ModelsUpdatedAt string            `json:"models_updated_at"`
}

// SourceBackend names the model provider behind a Camp-managed Codex profile.
// The source provider stays "Codex": it names the harness, not the vendor.
// KeyAccount is the Keychain account the app reads the key from; the helper
// refuses a key read from any other account.
type SourceBackend struct {
	Preset     string `json:"preset"`
	ProviderID string `json:"providerID"`
	Name       string `json:"name"`
	KeyAccount string `json:"keyAccount"`
}

func (r providerRecord) backend() *SourceBackend {
	return &SourceBackend{Preset: r.Preset, ProviderID: r.ProviderID, Name: r.Name, KeyAccount: r.KeyAccount}
}

var providerIDPattern = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,47}$`)
var headerNamePattern = regexp.MustCompile("^[!#$%&'*+.^_`|~0-9A-Za-z-]{1,64}$")

// Credentials belong in the key, which only the proxy sees: header values are
// stored in plain text, where model-run commands and backups can read them.
// Any name with one of these words is treated as a credential.
var credentialHeaderWords = []string{"auth", "key", "token", "secret", "cookie", "session", "password", "credential", "signature"}

// Transport and Codex identity headers are Camp's to set or strip.
var reservedHeaders = []string{"host", "content-length", "content-type", "accept", "accept-encoding", "connection", "transfer-encoding", "te", "upgrade", "originator", "user-agent"}

func providerSlug(name string) string {
	var b strings.Builder
	dash := false
	for _, r := range strings.ToLower(name) {
		if r < 128 && (unicode.IsLetter(r) || unicode.IsDigit(r)) {
			if dash && b.Len() > 0 {
				b.WriteByte('-')
			}
			b.WriteRune(r)
			dash = false
			if b.Len() >= 32 {
				break
			}
		} else {
			dash = true
		}
	}
	if b.Len() == 0 {
		return "endpoint"
	}
	return b.String()
}

func validProviderName(name string) bool {
	return name != "" && len(name) <= 60 && !strings.ContainsFunc(name, unicode.IsControl)
}

func loopbackHost(host string) bool {
	if host == "localhost" {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}

// A key may only travel over HTTPS, or plain HTTP to a server on this Mac.
func normalizeProviderURL(raw string) (string, error) {
	value, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || value.Host == "" || value.User != nil || value.RawQuery != "" || value.Fragment != "" || len(raw) > 2048 {
		return "", errors.New("Enter the endpoint's base URL, for example https://example.com/v1")
	}
	if value.Scheme != "https" && !(value.Scheme == "http" && loopbackHost(value.Hostname())) {
		return "", errors.New("Use an https URL, or http only for a server on this Mac")
	}
	value.Path = strings.TrimRight(value.Path, "/")
	value.RawPath = ""
	return value.String(), nil
}

func normalizeProviderHeaders(headers map[string]string) (map[string]string, error) {
	if len(headers) > 16 {
		return nil, errors.New("Add up to 16 headers")
	}
	result := map[string]string{}
	for name, value := range headers {
		lower := strings.ToLower(name)
		if !headerNamePattern.MatchString(name) || len(value) > 1024 || strings.ContainsAny(value, "\r\n\x00") {
			return nil, errors.New("Header names must be plain words and values must fit on one line")
		}
		for _, word := range credentialHeaderWords {
			if strings.Contains(lower, word) {
				return nil, errors.New("Put the API key in the key field, not a header")
			}
		}
		if slices.Contains(reservedHeaders, lower) {
			return nil, errors.New("Camp sets the " + name + " header itself")
		}
		if strings.HasPrefix(lower, "x-codex-") {
			return nil, errors.New("Camp removes x-codex headers before requests leave this Mac")
		}
		result[name] = value
	}
	return result, nil
}

// providerKeyAccount names the Keychain item that holds a profile's key. A
// custom endpoint's account includes a digest of its base URL, so a record
// rewritten to point somewhere else names an account with no key in it.
// Preset endpoints come from the preset table and can't be redirected.
func providerKeyAccount(record providerRecord, root string) string {
	account := record.ProviderID + "@" + root
	if record.Preset == "custom" {
		digest := sha256.Sum256([]byte(record.BaseURL))
		account += "#" + hex.EncodeToString(digest[:6])
	}
	return account
}

func validProviderKey(key string) bool {
	return len(key) <= 8192 && !strings.ContainsFunc(key, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsControl(r) })
}

// validate rejects a record that Camp would not have written. Preset
// endpoints and headers come from the preset table, never from the file.
func (r *providerRecord) validate(root string) error {
	preset, ok := providerPresets[r.Preset]
	if !ok || r.Version != providerRecordVersion || !validProviderName(r.Name) || !providerIDPattern.MatchString(r.ProviderID) || r.KeyAccount != providerKeyAccount(*r, root) {
		return errors.New("This provider profile is damaged. Remove it in Model providers and add it again")
	}
	if r.Preset == "custom" {
		base, err := normalizeProviderURL(r.BaseURL)
		headers, headerErr := normalizeProviderHeaders(r.Headers)
		if err != nil || headerErr != nil || base != r.BaseURL || !strings.HasPrefix(r.ProviderID, "custom-") {
			return errors.New("This provider profile is damaged. Remove it in Model providers and add it again")
		}
		r.Headers = headers
		return nil
	}
	if r.ProviderID != preset.ID || r.BaseURL != preset.BaseURL {
		return errors.New("This provider profile is damaged. Remove it in Model providers and add it again")
	}
	r.Headers = map[string]string{}
	for name, value := range preset.Headers {
		r.Headers[name] = value
	}
	return nil
}

// readProviderRecord returns nil without error for an ordinary Codex home.
func readProviderRecord(root string) (*providerRecord, error) {
	file, err := os.Open(filepath.Join(root, providerRecordFile))
	if os.IsNotExist(err) {
		return nil, nil
	}
	if err != nil {
		return nil, errors.New("Could not read this provider profile")
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !info.Mode().IsRegular() || info.Size() > 64<<10 {
		return nil, errors.New("This provider profile is damaged. Remove it in Model providers and add it again")
	}
	var record providerRecord
	decoder := json.NewDecoder(io.LimitReader(file, 64<<10))
	decoder.DisallowUnknownFields()
	if decoder.Decode(&record) != nil || decoder.Decode(new(any)) != io.EOF {
		return nil, errors.New("This provider profile is damaged. Remove it in Model providers and add it again")
	}
	if err := record.validate(root); err != nil {
		return nil, err
	}
	return &record, nil
}

func providerDefaultModel(root string) string {
	if models := readProviderCatalog(root); len(models) > 0 {
		return models[0].ID
	}
	return ""
}

// launchProvider is one model-calling launch of a provider profile.
type launchProvider struct {
	record providerRecord
	root   string
	proxy  *providerProxy
}

func (p *launchProvider) flags() []string {
	return providerLaunchFlags(p.record, p.root, p.proxy.BaseURL())
}

// Features that would send OpenAI-only tools to the provider or contact
// OpenAI and GitHub from a provider session.
var providerDisabledFeatures = []string{"multi_agent", "multi_agent_v2", "plugins", "remote_plugin", "apps", "skill_search", "tool_suggest"}

// Codex's provider name is the provider id, never the user's label: Codex
// switches to OpenAI's remote compaction for a provider named "azure" or
// "OpenAI", which these endpoints can't serve.
func providerTable(record providerRecord, baseURL string) map[string]any {
	return map[string]any{"name": record.ProviderID, "base_url": baseURL, "env_key": providerTokenEnv, "request_max_retries": 4, "stream_max_retries": 5}
}

// providerLaunchFlags is the complete provider definition for one Codex
// launch. baseURL is the loopback proxy for model-calling launches and the
// upstream URL for the permissions probe and the execution fingerprint.
func providerLaunchFlags(record providerRecord, root, baseURL string) []string {
	fields := []string{"name=" + quoted(record.ProviderID), "base_url=" + quoted(baseURL), "env_key=" + quoted(providerTokenEnv), "request_max_retries=4", "stream_max_retries=5"}
	flags := []string{
		"-c", "model_providers." + record.ProviderID + "={" + strings.Join(fields, ",") + "}",
		"-c", "model_provider=" + quoted(record.ProviderID),
		"-c", "model_catalog_json=" + quoted(filepath.Join(root, providerModelsFile)),
		"-c", `model_reasoning_summary="none"`,
		"-c", `web_search="disabled"`,
	}
	for _, feature := range providerDisabledFeatures {
		flags = append(flags, "-c", "features."+feature+"=false")
	}
	flags = append(flags, "-c", "check_for_update_on_startup=false", "-c", "analytics.enabled=false", "-c", "shell_environment_policy.exclude="+jsonValue([]string{providerTokenEnv}))
	if record.Preset == "huggingface" {
		flags = append(flags, "-c", "features.view_image=false")
	}
	return flags
}

type providerConfigBlock struct {
	Name              string            `toml:"name"`
	BaseURL           string            `toml:"base_url"`
	EnvKey            string            `toml:"env_key"`
	HTTPHeaders       map[string]string `toml:"http_headers,omitempty"`
	RequestMaxRetries int               `toml:"request_max_retries"`
	StreamMaxRetries  int               `toml:"stream_max_retries"`
}

type providerConfigFile struct {
	Model                   string                         `toml:"model,omitempty"`
	ModelProvider           string                         `toml:"model_provider"`
	ModelReasoningSummary   string                         `toml:"model_reasoning_summary"`
	WebSearch               string                         `toml:"web_search"`
	CheckForUpdateOnStartup bool                           `toml:"check_for_update_on_startup"`
	Analytics               map[string]bool                `toml:"analytics"`
	Features                map[string]bool                `toml:"features"`
	ShellEnvironmentPolicy  map[string][]string            `toml:"shell_environment_policy"`
	ModelProviders          map[string]providerConfigBlock `toml:"model_providers"`
}

// providerConfig is written only into homes Camp created. It lets the user
// resume a session in Terminal with their own key in the environment. The
// catalog path stays a launch flag so an unregistered home keeps a config
// Codex can load.
func providerConfig(record providerRecord, model string) ([]byte, error) {
	preset := providerPresets[record.Preset]
	features := map[string]bool{}
	for _, feature := range providerDisabledFeatures {
		features[feature] = false
	}
	if record.Preset == "huggingface" {
		features["view_image"] = false
	}
	block := providerConfigBlock{Name: record.ProviderID, BaseURL: record.BaseURL, EnvKey: preset.EnvKey, HTTPHeaders: record.Headers, RequestMaxRetries: 4, StreamMaxRetries: 5}
	data, err := toml.Marshal(providerConfigFile{Model: model, ModelProvider: record.ProviderID, ModelReasoningSummary: "none", WebSearch: "disabled", Analytics: map[string]bool{"enabled": false},
		Features: features, ShellEnvironmentPolicy: map[string][]string{"exclude": {providerTokenEnv, preset.EnvKey}}, ModelProviders: map[string]providerConfigBlock{record.ProviderID: block}})
	if err != nil {
		return nil, err
	}
	header := providerConfigHeader + " for this provider profile. Camp rewrites this file\n# when the profile changes and never stores the API key here. To resume a\n# session in Terminal, set " + preset.EnvKey + " in your shell first.\n\n"
	return append([]byte(header), data...), nil
}

const providerConfigHeader = "# Written by Capybara Camp"

// campWrittenConfig reports whether config.toml is the one Camp writes for a
// provider profile. It outlives the record when a profile is removed, so it
// still marks a home whose Codex would read provider keys from the
// environment.
func campWrittenConfig(root string) bool {
	file, err := os.Open(filepath.Join(root, "config.toml"))
	if err != nil {
		return false
	}
	defer file.Close()
	head := make([]byte, len(providerConfigHeader))
	_, err = io.ReadFull(file, head)
	return err == nil && string(head) == providerConfigHeader
}

func writePrivateFile(path string, data []byte) error {
	file, err := os.CreateTemp(filepath.Dir(path), ".camp-state-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err = file.Chmod(0600); err == nil {
		_, err = io.Copy(file, bytes.NewReader(data))
	}
	if err == nil {
		err = file.Sync()
	}
	if closeErr := file.Close(); err == nil {
		err = closeErr
	}
	if err == nil {
		err = os.Rename(file.Name(), path)
	}
	return err
}

// ProviderProfile is the helper's view of one Camp-managed profile.
type ProviderProfile struct {
	Profile         string            `json:"profile"`
	SourceID        string            `json:"source_id"`
	Preset          string            `json:"preset"`
	Name            string            `json:"name"`
	ProviderID      string            `json:"provider_id"`
	BaseURL         string            `json:"base_url"`
	Headers         map[string]string `json:"headers"`
	KeyAccount      string            `json:"key_account"`
	KeyRequired     bool              `json:"key_required"`
	ModelsUpdatedAt string            `json:"models_updated_at"`
	DefaultModel    string            `json:"default_model"`
	Models          []ProviderModel   `json:"models"`
	// Problem is set, with only profile, source_id and name, for a home whose
	// record Camp can't use. Removing it is the only action it takes.
	Problem string `json:"problem,omitempty"`
}

func providerProfile(root string, record providerRecord) ProviderProfile {
	models := readProviderCatalog(root)
	profile := ProviderProfile{Profile: root, SourceID: "Codex:" + root, Preset: record.Preset, Name: record.Name, ProviderID: record.ProviderID, BaseURL: record.BaseURL,
		Headers: record.Headers, KeyAccount: record.KeyAccount, KeyRequired: record.Preset != "custom", ModelsUpdatedAt: record.ModelsUpdatedAt, Models: models}
	if profile.Headers == nil {
		profile.Headers = map[string]string{}
	}
	if len(models) > 0 {
		profile.DefaultModel = models[0].ID
	}
	return profile
}

// providerHomes lists Camp-managed profiles. Camp only creates them in the
// signed-in user's home, so that is the only place it manages them.
func (a *App) providerHomes() ([]ProviderProfile, error) {
	home, err := canonical(a.Config.Home, a.Config.Home)
	if err != nil {
		return nil, err
	}
	entries, err := os.ReadDir(home)
	if err != nil && !os.IsNotExist(err) {
		return nil, err
	}
	result := []ProviderProfile{}
	for _, entry := range entries {
		root := filepath.Join(home, entry.Name())
		if !strings.HasPrefix(entry.Name(), ".codex") || !entry.IsDir() || !a.withinFixture(root) {
			continue
		}
		record, err := readProviderRecord(root)
		if err != nil {
			result = append(result, ProviderProfile{Profile: root, SourceID: "Codex:" + root, Name: entry.Name(), Headers: map[string]string{}, Models: []ProviderModel{}, Problem: err.Error()})
		}
		if err != nil || record == nil {
			continue
		}
		result = append(result, providerProfile(root, *record))
	}
	sort.Slice(result, func(i, j int) bool { return result[i].Profile < result[j].Profile })
	return result, nil
}

// managedProviderHome resolves a profile path from a request. Only a home
// Camp created, directly inside the user's home, qualifies.
func (a *App) managedProviderHome(path string) (string, providerRecord, error) {
	root, err := a.providerHomePath(path)
	if err != nil {
		return "", providerRecord{}, err
	}
	record, err := readProviderRecord(root)
	if err != nil {
		return "", providerRecord{}, err
	}
	if record == nil {
		return "", providerRecord{}, errors.New("Camp only changes provider profiles it created")
	}
	return root, *record, nil
}

func (a *App) providerHomePath(path string) (string, error) {
	if !filepath.IsAbs(path) {
		return "", errors.New("Choose a model provider profile")
	}
	root, err := canonical(path, a.Config.Home)
	home, homeErr := canonical(a.Config.Home, a.Config.Home)
	if err != nil || homeErr != nil || filepath.Dir(root) != home || !strings.HasPrefix(filepath.Base(root), ".codex") || !isDir(root) || !a.withinFixture(root) {
		return "", errors.New("Choose a model provider profile")
	}
	return root, nil
}
