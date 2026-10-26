package localcli

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"os"
)

// Encrypted history is bound to the account that produced it: Codex replays
// reasoning items with encrypted_content and Claude replays signed thinking
// blocks. When the new account refuses them, the retry rewrites the moved copy
// without them. Messages, tool records and compaction items stay.

// stripStream copies a transcript without its encrypted reasoning and
// returns how many items it removed.
func stripStream(input io.Reader, output io.Writer, provider string) (int, error) {
	removed := 0
	// Claude links records by parentUuid. A record left empty is dropped and
	// its children are linked to its parent instead.
	dropped := map[string]any{}
	encoder := json.NewEncoder(output)
	encoder.SetEscapeHTML(false)
	err := eachLine(context.Background(), input, func(line []byte) error {
		if provider == "Codex" {
			if bytes.Contains(line, []byte(`"reasoning"`)) {
				value := decodeLine(line)
				if str(value["type"]) == "response_item" && str(object(value["payload"])["type"]) == "reasoning" {
					removed++
					return nil
				}
			}
			return writeLine(output, line)
		}
		if len(dropped) == 0 && !bytes.Contains(line, []byte(`thinking"`)) {
			return writeLine(output, line)
		}
		value := decodeLine(line)
		if value == nil {
			return writeLine(output, line)
		}
		changed := false
		if parent, ok := value["parentUuid"].(string); ok {
			if replacement, moved := dropped[parent]; moved {
				value["parentUuid"], changed = replacement, true
			}
		}
		message := object(value["message"])
		if str(value["type"]) == "assistant" && message != nil {
			if content, ok := message["content"].([]any); ok {
				kept := make([]any, 0, len(content))
				for _, block := range content {
					if kind := str(object(block)["type"]); kind == "thinking" || kind == "redacted_thinking" {
						continue
					}
					kept = append(kept, block)
				}
				if len(kept) != len(content) {
					removed += len(content) - len(kept)
					if len(kept) == 0 {
						if id := str(value["uuid"]); id != "" {
							dropped[id] = value["parentUuid"]
						}
						return nil
					}
					message["content"], changed = kept, true
				}
			}
		}
		if !changed {
			return writeLine(output, line)
		}
		return encoder.Encode(value)
	})
	return removed, err
}

func writeLine(output io.Writer, line []byte) error {
	if _, err := output.Write(line); err != nil {
		return err
	}
	if len(line) > 0 && line[len(line)-1] != '\n' {
		_, err := output.Write([]byte{'\n'})
		return err
	}
	return nil
}

func writeStripped(source, destination, provider string) (int, error) {
	input, err := openContent(source)
	if err != nil {
		return 0, err
	}
	defer input.Close()
	removed := 0
	err = writeAtomically(destination, func(file *os.File) error {
		var err error
		removed, err = stripStream(input, file, provider)
		return err
	})
	return removed, err
}

// compareStripped compares the stripped source with the destination without
// writing the stripped copy anywhere.
func compareStripped(source, destination, provider string) (contentRelation, error) {
	input, err := openContent(source)
	if err != nil {
		return contentDiverged, err
	}
	defer input.Close()
	reader, writer := io.Pipe()
	done := make(chan struct{})
	go func() {
		defer close(done)
		_, err := stripStream(input, writer, provider)
		writer.CloseWithError(err)
	}()
	relation, err := compareWith(reader, destination)
	reader.CloseWithError(io.ErrClosedPipe)
	<-done
	return relation, err
}
