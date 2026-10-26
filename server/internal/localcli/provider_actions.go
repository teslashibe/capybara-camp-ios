package localcli

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"maps"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

// providerRequest is the stdin JSON of every provider-* action. Keys arrive
// only here, are used for the duration of the action and are never stored.
// KeyAccount names the Keychain account a key for an existing profile came
// from; it must still be the profile's account.
type providerRequest struct {
	Profile    string            `json:"profile"`
	KeyAccount string            `json:"key_account"`
	Draft      *providerDraft    `json:"draft"`
	Preset     string            `json:"preset"`
	Name       string            `json:"name"`
	BaseURL    string            `json:"base_url"`
	Headers    map[string]string `json:"headers"`
	Key        string            `json:"key"`
	Model      string            `json:"model"`
	Models     []string          `json:"models"`
}

type providerDraft struct {
	Preset  string            `json:"preset"`
	Name    string            `json:"name"`
	BaseURL string            `json:"base_url"`
	Headers map[string]string `json:"headers"`
}

// New profiles start with the first few tool-capable models, coding models
// first, until the user picks their own.
const defaultProviderSelection = 8

func (a *App) providerAction(ctx context.Context, action string, input io.Reader) (any, error) {
	var r providerRequest
	decoder := json.NewDecoder(io.LimitReader(input, 1<<20+1))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&r); err != nil && !(action == "provider-profiles" && errors.Is(err, io.EOF)) {
		return nil, errors.New("Invalid model provider request")
	}
	if err := decoder.Decode(new(any)); err != io.EOF {
		return nil, errors.New("Unexpected data after model provider request")
	}
	r.Key = strings.TrimSpace(r.Key)
	if !validProviderKey(r.Key) {
		return nil, errors.New("The API key contains spaces or unsupported characters")
	}
	switch action {
	case "provider-profiles":
		profiles, err := a.providerHomes()
		return map[string]any{"profiles": profiles}, err
	case "provider-save":
		return a.saveProvider(ctx, r)
	case "provider-check":
		return a.checkProviderRequest(ctx, r)
	case "provider-models":
		return a.providerModels(ctx, r)
	case "provider-remove":
		// A damaged record still marks the home as Camp's, so it can be
		// removed too.
		root, err := a.providerHomePath(r.Profile)
		if err == nil && !isFile(filepath.Join(root, providerRecordFile)) {
			err = errors.New("Camp only changes provider profiles it created")
		}
		if err != nil {
			return nil, err
		}
		// Unregister only. Sessions and the home stay, and Codex can still
		// load the config Camp wrote there for a Terminal resume.
		for _, name := range []string{providerRecordFile, providerModelsFile} {
			if err := os.Remove(filepath.Join(root, name)); err != nil && !os.IsNotExist(err) {
				return nil, errors.New("Camp couldn't remove this provider profile")
			}
		}
		return map[string]bool{"ok": true}, nil
	}
	return nil, errors.New("Unsupported Go helper action: " + action)
}

// newProviderRecord validates what the user entered. Presets fix the
// endpoint and headers; only Custom takes a base URL and headers.
func newProviderRecord(presetID, name, baseURL string, headers map[string]string) (providerRecord, error) {
	preset, ok := providerPresets[presetID]
	if !ok {
		return providerRecord{}, errors.New("Choose Venice AI, OpenRouter, Hugging Face or a custom endpoint")
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = preset.Name
	}
	if !validProviderName(name) {
		return providerRecord{}, errors.New("Use a name of up to 60 characters")
	}
	record := providerRecord{Version: providerRecordVersion, Preset: presetID, Name: name, ProviderID: preset.ID, BaseURL: preset.BaseURL, Headers: map[string]string{}}
	if presetID != "custom" {
		if strings.TrimSpace(baseURL) != "" && strings.TrimRight(strings.TrimSpace(baseURL), "/") != preset.BaseURL || len(headers) > 0 {
			return providerRecord{}, errors.New(preset.Name + " uses a fixed endpoint. Choose Custom endpoint to change the URL or headers")
		}
		maps.Copy(record.Headers, preset.Headers)
		return record, nil
	}
	var err error
	if record.BaseURL, err = normalizeProviderURL(baseURL); err != nil {
		return providerRecord{}, err
	}
	if record.Headers, err = normalizeProviderHeaders(headers); err != nil {
		return providerRecord{}, err
	}
	record.ProviderID = "custom-" + providerSlug(name)
	return record, nil
}

// errProviderChanged refuses a key read for a profile whose record changed
// since the app listed it, so the key never follows a rewritten endpoint.
var errProviderChanged = errors.New("This provider profile changed. Open Model providers to check it")

func keyMatchesRecord(r providerRequest, record providerRecord) error {
	if r.Key != "" && r.KeyAccount != record.KeyAccount {
		return errProviderChanged
	}
	return nil
}

func (a *App) checkProviderRequest(ctx context.Context, r providerRequest) (ProviderCheck, error) {
	var record providerRecord
	root := a.Config.Home
	switch {
	case r.Profile != "" && r.Draft == nil:
		var err error
		if root, record, err = a.managedProviderHome(r.Profile); err != nil {
			return ProviderCheck{}, err
		}
		if err = keyMatchesRecord(r, record); err != nil {
			return ProviderCheck{}, err
		}
		if r.Model == "" {
			r.Model = providerDefaultModel(root)
		}
	case r.Draft != nil && r.Profile == "":
		var err error
		if record, err = newProviderRecord(r.Draft.Preset, r.Draft.Name, r.Draft.BaseURL, r.Draft.Headers); err != nil {
			return ProviderCheck{}, err
		}
	default:
		return ProviderCheck{}, errors.New("Choose a provider profile or enter a new one to check")
	}
	if r.Model != "" && !validModelID(r.Model) {
		return ProviderCheck{}, errors.New("Choose a valid model ID")
	}
	if record.Preset != "custom" && r.Key == "" {
		return ProviderCheck{}, errors.New("Enter the provider's API key")
	}
	if err := a.requireProviderCodex(ctx, root); err != nil {
		return ProviderCheck{}, err
	}
	check, _ := a.checkProvider(ctx, record, r.Key, r.Model)
	return check, ctx.Err()
}

func (a *App) createProviderHome(providerID string) (string, error) {
	home, err := canonical(a.Config.Home, a.Config.Home)
	if err != nil || !isDir(home) || !a.withinFixture(home) {
		return "", errors.New("Camp couldn't find your home folder")
	}
	// Never reuse an existing folder: an unmarked .codex-* home is the user's.
	for index := 1; index <= 99; index++ {
		name := ".codex-" + providerID
		if index > 1 {
			name += "-" + strconv.Itoa(index)
		}
		path := filepath.Join(home, name)
		err := os.Mkdir(path, 0700)
		if err == nil {
			return path, nil
		}
		if !os.IsExist(err) {
			return "", errors.New("Camp couldn't create the profile folder")
		}
	}
	return "", errors.New("There are too many profiles for this provider")
}

// writeProviderProfile saves the catalog (when models change), config.toml
// and the record. The record goes first in a new home so the folder is never
// mistaken for an imported profile, and a failed create removes the folder.
func writeProviderProfile(root string, record *providerRecord, models []ProviderModel, created bool) error {
	if created {
		if err := saveJSON(filepath.Join(root, providerRecordFile), record); err != nil {
			return err
		}
		if err := os.Mkdir(filepath.Join(root, "sessions"), 0700); err != nil && !os.IsExist(err) {
			return err
		}
	}
	if models != nil {
		if err := writeProviderCatalog(root, models); err != nil {
			return err
		}
		record.ModelsUpdatedAt = time.Now().UTC().Format(time.RFC3339)
	}
	config, err := providerConfig(*record, providerDefaultModel(root))
	if err == nil {
		err = writePrivateFile(filepath.Join(root, "config.toml"), config)
	}
	if err == nil {
		err = saveJSON(filepath.Join(root, providerRecordFile), record)
	}
	return err
}

func (a *App) saveProvider(ctx context.Context, r providerRequest) (map[string]any, error) {
	var existing *providerRecord
	root := ""
	if r.Profile != "" {
		var record providerRecord
		var err error
		if root, record, err = a.managedProviderHome(r.Profile); err != nil {
			return nil, err
		}
		if err = keyMatchesRecord(r, record); err != nil {
			return nil, err
		}
		if r.Preset != "" && r.Preset != record.Preset {
			return nil, errors.New("A profile's provider can't change. Add a new profile instead")
		}
		existing = &record
		r.Preset = record.Preset
		if r.Name == "" {
			r.Name = record.Name
		}
		if record.Preset == "custom" && r.BaseURL == "" {
			r.BaseURL = record.BaseURL
		}
		if record.Preset == "custom" && r.Headers == nil {
			r.Headers = record.Headers
		}
	}
	record, err := newProviderRecord(r.Preset, r.Name, r.BaseURL, r.Headers)
	if err != nil {
		return nil, err
	}
	changed := existing == nil || record.BaseURL != existing.BaseURL || !maps.Equal(record.Headers, existing.Headers)
	if existing != nil {
		// Codex stores the provider id in every thread; it never changes.
		record.ProviderID, record.ModelsUpdatedAt = existing.ProviderID, existing.ModelsUpdatedAt
	}
	if err := a.requireProviderCodex(ctx, a.Config.Home); err != nil {
		return nil, err
	}
	var check *ProviderCheck
	var selected []ProviderModel
	if changed || r.Key != "" || r.Models != nil {
		if record.Preset != "custom" && r.Key == "" {
			return nil, errors.New("Enter the provider's API key to check the connection")
		}
		model := ""
		if len(r.Models) > 0 {
			model = r.Models[0]
		} else if existing != nil {
			model = providerDefaultModel(root)
		}
		result, models := a.checkProvider(ctx, record, r.Key, model)
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if !result.OK {
			return nil, errors.New(result.Message)
		}
		check = &result
		switch {
		case r.Models != nil:
			if selected, err = selectProviderModels(record.Preset, models, r.Models); err != nil {
				return nil, err
			}
		case existing == nil && len(models) == 0:
			return nil, errors.New("Add at least one model ID for this endpoint")
		case existing == nil:
			selected = models[:min(defaultProviderSelection, len(models))]
		}
	}
	created := false
	if existing == nil {
		if root, err = a.createProviderHome(record.ProviderID); err != nil {
			return nil, err
		}
		created = true
	}
	record.KeyAccount = providerKeyAccount(record, root)
	if err := writeProviderProfile(root, &record, selected, created); err != nil {
		if created {
			_ = os.RemoveAll(root)
		}
		return nil, errors.New("Camp couldn't save this provider profile")
	}
	return map[string]any{"profile": providerProfile(root, record), "check": check}, nil
}

func (a *App) providerModels(ctx context.Context, r providerRequest) (map[string]any, error) {
	root, record, err := a.managedProviderHome(r.Profile)
	if err != nil {
		return nil, err
	}
	if err := keyMatchesRecord(r, record); err != nil {
		return nil, err
	}
	if record.Preset != "custom" && r.Key == "" {
		return nil, errors.New("Enter the provider's API key")
	}
	session, err := openProviderSession(record, r.Key)
	if err != nil {
		return nil, err
	}
	models, failure := session.models(ctx)
	session.Close()
	if failure != nil {
		return nil, errors.New(failure.Message)
	}
	if r.Models != nil {
		selected, err := selectProviderModels(record.Preset, models, r.Models)
		if err != nil {
			return nil, err
		}
		if err := writeProviderProfile(root, &record, selected, false); err != nil {
			return nil, errors.New("Camp couldn't save the model list")
		}
	}
	ids := []string{}
	for _, model := range readProviderCatalog(root) {
		ids = append(ids, model.ID)
	}
	return map[string]any{"profile": providerProfile(root, record), "candidates": candidateList(models), "selected": ids}, nil
}
