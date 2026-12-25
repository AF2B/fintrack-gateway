package legacy

import (
	"bytes"
	"encoding/json"
	"fmt"
	"strings"
	"unicode"

	"github.com/google/uuid"
)

// kind is the closed set of values an old file can hold.
type kind uint8

const (
	absent kind = iota // what is null, or missing
	scalar             // text, number, keyword or identifier, kept as text
	list
	object
)

// node is a value of an old file, the same for both formats.
type node struct {
	kind   kind
	text   string
	items  []node
	fields map[string]node
}

// get returns the field of an object, or an absent node.
func (n *node) get(name string) *node {
	field := n.fields[name]
	return &field
}

// identifier reads a UUID. False means that there is none.
func (n *node) identifier() (uuid.UUID, bool) {
	id, err := uuid.Parse(n.text)
	return id, err == nil && id != uuid.Nil
}

// readJSON reads any JSON value in a single pass.
func readJSON(content []byte) (*node, error) {
	decoder := json.NewDecoder(bytes.NewReader(content))
	decoder.UseNumber()
	root, err := nextJSON(decoder, 0)
	if err != nil {
		return nil, fmt.Errorf("byte %d: %w", decoder.InputOffset(), err)
	}
	return root, nil
}

func nextJSON(decoder *json.Decoder, depth int) (*node, error) {
	if depth > maxDepth {
		return nil, fmt.Errorf("%w: too deep", errSyntax)
	}
	token, err := decoder.Token()
	if err != nil {
		return nil, fmt.Errorf("read token: %w", err)
	}
	switch value := token.(type) {
	case json.Delim:
		if value == '[' {
			return jsonList(decoder, depth)
		}
		return jsonObject(decoder, depth)
	case string:
		return &node{kind: scalar, text: value}, nil
	case json.Number:
		return &node{kind: scalar, text: value.String()}, nil
	}
	return &node{}, nil // null, or a boolean, which no field uses
}

func jsonList(decoder *json.Decoder, depth int) (*node, error) {
	result := &node{kind: list}
	for decoder.More() {
		item, err := nextJSON(decoder, depth+1)
		if err != nil {
			return nil, err
		}
		result.items = append(result.items, *item)
	}
	return result, endJSON(decoder)
}

func jsonObject(decoder *json.Decoder, depth int) (*node, error) {
	result := &node{kind: object, fields: make(map[string]node)}
	for decoder.More() {
		name, err := nextJSON(decoder, depth+1)
		if err != nil {
			return nil, err
		}
		value, err := nextJSON(decoder, depth+1)
		if err != nil {
			return nil, err
		}
		result.fields[fromCamelCase(name.text)] = *value
	}
	return result, endJSON(decoder)
}

// endJSON reads the bracket that closes a list or an object.
func endJSON(decoder *json.Decoder) error {
	if _, err := decoder.Token(); err != nil {
		return fmt.Errorf("read end: %w", err)
	}
	return nil
}

// fromCamelCase turns "valorAlvo" into "valor-alvo", the older spelling.
func fromCamelCase(name string) string {
	var text strings.Builder
	text.Grow(len(name) + len("-"))
	for _, letter := range name {
		if unicode.IsUpper(letter) {
			text.WriteByte('-')
		}
		text.WriteRune(unicode.ToLower(letter))
	}
	return text.String()
}
