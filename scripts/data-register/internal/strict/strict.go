// Package strict decodes the repository's own YAML and JSON files whole: a
// file with anything after its first document or value is an error, never a
// file whose second half nothing reads.
package strict

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"

	"gopkg.in/yaml.v3"
)

// YAML decodes the one document in b into v; knownFields rejects keys v does not have.
func YAML(b []byte, v any, knownFields bool) error {
	dec := yaml.NewDecoder(bytes.NewReader(b))
	dec.KnownFields(knownFields)
	if err := dec.Decode(v); err != nil {
		return err
	}
	var extra yaml.Node
	if err := dec.Decode(&extra); !errors.Is(err, io.EOF) {
		return errors.New("more than one YAML document (or malformed text after the first): one document per file")
	}
	return nil
}

// JSON decodes the one value in b into v; disallowUnknown rejects keys v does not have.
func JSON(b []byte, v any, disallowUnknown bool) error {
	dec := json.NewDecoder(bytes.NewReader(b))
	if disallowUnknown {
		dec.DisallowUnknownFields()
	}
	if err := dec.Decode(v); err != nil {
		return err
	}
	if _, err := dec.Token(); !errors.Is(err, io.EOF) {
		return errors.New("more than one JSON value (or malformed text after the first): one value per file")
	}
	return nil
}
